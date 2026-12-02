"""Test native-runner source selection without starting services or the BEAM."""

import hashlib
import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path


SCRIPT = Path(__file__).with_name("qc_native.sh")


class NativeSourceSelectionTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="fabric-native-selection-")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        (self.root / "ops").mkdir()
        shutil.copy(SCRIPT, self.root / "ops/qc_native.sh")
        for app in ("exam", "handheld", "preview"):
            (self.root / "apps" / app).mkdir(parents=True)

        # Browser dependencies are already prepared in this synthetic fixture.
        ops = self.root / "ops"
        lock = ops / "package-lock.json"
        lock.write_text("{}")
        (ops / "node_modules").mkdir()
        (ops / "node_modules/.fabric-lock-sha256").write_text(hashlib.sha256(lock.read_bytes()).hexdigest())
        (ops / "qc_preflight.sh").write_text('#!/bin/sh\ntest "$1" = browser\n')
        support = self.root / "build_support"
        support.mkdir()
        (support / "prepare_srtp_input.sh").write_text('''#!/bin/sh
set -eu
test "$1" = "$PWD"
test "${QC_TEST_SRTP_FAIL:-0}" != 1 || exit 97
printf 'native-input:%s\n' "$MIX_ENV" >> "$QC_TEST_LOG"
printf '{"fixture_dispatch_only":true}\n' > "$2"
''')

        state = self.root / "sdk/.weld/v2"
        identity = "a" * 64
        self.candidate = state / "bundles/med_ex" / identity / "project"
        self.current = state / "current/med_ex"
        self.current.parent.mkdir(parents=True)
        self.candidate.mkdir(parents=True)
        (self.candidate / "mix.exs").write_text("# Candidate fixture\n")
        self.current.write_text(json.dumps({"schema": "weld.current/2", "artifact": "med_ex", "bundle_id": identity}))
        self.volume = self.root / "volume"
        self.volume.mkdir()
        tools = self.root / "tools"
        tools.mkdir()
        self.log = self.root / "calls.log"

        # Replace only external service/tool boundaries. The actual runner's
        # argument parsing, stale-pointer selection and environment are used.
        scripts = {
            "pg_config": '#!/bin/sh\nprintf "%s\\n" "$QC_TEST_TOOLS"\n',
            "findmnt": '#!/bin/sh\nprintf "%s\\n" "${QC_TEST_FS:-ext4}"\n',
            "mix": """#!/bin/sh
set -eu
if [ "$QC_TEST_MODE" = default ]; then
  test ! -e ../../.mix_sources.json || exit 91
  test "${MF_SOURCE_QC_EXPECT_DEFAULT:-}" = 1 || exit 92
else
  test -f ../../.mix_sources.json || exit 93
  python3 -c 'import json,os; assert json.load(open("../../.mix_sources.json"))["med_ex"]["path"] == os.environ["QC_TEST_PROJECT"]'
fi
# A no-start Mix run still evaluates runtime.exs. The ownership proof
# must not read a Preview deployment config before the lab exists.
case "$*" in
  'run --no-start ../../ops/prove_fabric_sources.exs')
    test "${MIX_ENV:-}" = test || exit 94
    printf 'proof:%s\n' "$MF_SOURCE_QC_PROFILE" >> "$QC_TEST_LOG"
    ;;
  'compile --warnings-as-errors')
    if [ "$MF_SOURCE_QC_PROFILE" = preview ]; then
      grep -Fxq "native-input:${MIX_ENV:-dev}" "$QC_TEST_LOG" || exit 96
    fi
    if [ -z "${MIX_ENV:-}" ]; then
      printf 'runtime-build:%s\n' "$MF_SOURCE_QC_PROFILE" >> "$QC_TEST_LOG"
    fi
    ;;
esac
printf '%s\n' "$MF_SOURCE_QC_PROFILE" >> "$QC_TEST_LOG"
""",
            "elixir": "#!/bin/sh\ntest -z \"${MIX_ENV:-}\" || exit 95\nprintf 'acceptance\\n' >> \"$QC_TEST_LOG\"\n",
        }
        for name, content in scripts.items():
            executable = tools / name
            executable.write_text(content)
            executable.chmod(0o755)

        self.env = dict(
            os.environ,
            PATH=f"{tools}:{os.environ['PATH']}",
            QC_TEST_TOOLS=str(tools),
            QC_TEST_LOG=str(self.log),
            QC_TEST_PROJECT=str(self.candidate),
        )

    def run_soak(self, mode, *options):
        result = subprocess.run(
            [
                "bash", "ops/qc_native.sh", "--suite", "soak", "--seconds", "3",
                "--volume", str(self.volume),
                "--evidence", str(self.root / "evidence"), *options,
            ],
            cwd=self.root,
            env=dict(self.env, QC_TEST_MODE=mode),
            text=True,
            capture_output=True,
            timeout=10,
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        calls = self.log.read_text().splitlines()
        self.assertIn("exam", calls)
        self.assertIn("handheld", calls)
        self.assertEqual(calls[-1], "acceptance")
        return calls

    def test_default_soak_does_not_select_a_stale_candidate_pointer(self):
        self.run_soak("default")

    def test_isolated_source_soak_proves_ownership_without_runtime_config(self):
        calls = self.run_soak("default", "--preview", "isolated")
        for app in ("exam", "handheld", "preview"):
            self.assertIn(f"runtime-build:{app}", calls)
            self.assertIn(f"proof:{app}", calls)
        self.assertLess(calls.index("native-input:dev"), calls.index("runtime-build:preview"))
        self.assertLess(calls.index("native-input:test"), calls.index("proof:preview"))

    def test_missing_native_proof_blocks_preview_before_compilation(self):
        result = subprocess.run([
            "bash", "ops/qc_native.sh", "--suite", "soak", "--seconds", "3",
            "--preview", "isolated", "--volume", str(self.volume),
            "--evidence", str(self.root / "evidence")], cwd=self.root,
            env=dict(self.env, QC_TEST_MODE="default", QC_TEST_SRTP_FAIL="1"),
            text=True, capture_output=True, timeout=10)
        self.assertEqual(result.returncode, 97, result.stdout + result.stderr)
        calls = self.log.read_text().splitlines()
        self.assertNotIn("runtime-build:preview", calls)
        self.assertNotIn("acceptance", calls)

    def test_explicit_candidate_is_still_selected(self):
        self.run_soak("candidate", "--med-ex-project", str(self.candidate))

    def test_explicit_v2_current_pointer_is_selected(self):
        self.run_soak("candidate", "--med-ex-project", str(self.current))

    def test_full_gate_requires_all_six_exact_archives_before_tools_run(self):
        result = subprocess.run(
            ["bash", "ops/qc_native.sh", "--suite", "all"],
            cwd=self.root, env=self.env, text=True, capture_output=True, timeout=10,
        )
        self.assertEqual(result.returncode, 2)
        self.assertIn("all six exact archive identities", result.stderr)
        self.assertFalse(self.log.exists())

    def test_full_soak_cannot_be_mistaken_for_source_qualification(self):
        result = subprocess.run(
            ["bash", "ops/qc_native.sh", "--suite", "soak", "--seconds", "1740"],
            cwd=self.root, env=self.env, text=True, capture_output=True, timeout=10,
        )
        self.assertEqual(result.returncode, 2)
        self.assertIn("all six exact archive identities", result.stderr)
        self.assertFalse(self.log.exists())

    def test_full_suite_does_not_silently_override_preview_off(self):
        result = subprocess.run(
            ["bash", "ops/qc_native.sh", "--suite", "all", "--preview", "off"],
            cwd=self.root, env=self.env, text=True, capture_output=True, timeout=10,
        )
        self.assertEqual(result.returncode, 2)
        self.assertIn("all suite requires isolated Preview", result.stderr)
        self.assertFalse(self.log.exists())

    def test_soak_refuses_non_ext4_before_starting_the_client(self):
        result = subprocess.run(
            ["bash", "ops/qc_native.sh", "--suite", "soak", "--seconds", "3",
             "--volume", str(self.volume), "--evidence", str(self.root / "evidence")],
            cwd=self.root, env=dict(self.env, QC_TEST_FS="overlay"),
            text=True, capture_output=True, timeout=10,
        )
        self.assertEqual(result.returncode, 2)
        self.assertIn("actual ext4 filesystem", result.stdout + result.stderr)
        self.assertFalse(self.log.exists())


class FreshSourceCopyNativeInputTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="fabric-source-native-")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        source = SCRIPT.parent.parent
        for relative in ("ops/qc_fabric_sources.sh", "ops/source_lane_cache.sh",
                         "config/sources.exs", "VERSION", "mix.lock"):
            target = self.root / relative
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(source / relative, target)
        for project in ("core/domain", "core/store", "core/interop",
                        "apps/exam", "apps/handheld", "apps/preview"):
            (self.root / project).mkdir(parents=True)
            for name in ("VERSION", "mix.exs", "mix.lock"):
                shutil.copy2(source / project / name, self.root / project / name)
        support = self.root / "build_support"
        support.mkdir()
        (support / "prepare_srtp_input.sh").write_text('''#!/bin/sh
set -eu
test "$1" = "$PWD"
test "${QC_TEST_SRTP_FAIL:-0}" != 1 || exit 97
printf 'native-input:%s\n' "$MF_SOURCE_QC_PROFILE" >> "$QC_TEST_LOG"
printf '{"fixture_dispatch_only":true}\n' > "$2"
touch .fixture-native-input
''')
        tools = self.root / "tools"
        tools.mkdir()
        for name, script in {
            "elixir": '#!/bin/sh\nprintf "source-probe-fixture\\n"\n',
            "mix": '''#!/bin/sh
set -eu
if [ "$*" = 'compile --warnings-as-errors' ] && [ "$MF_SOURCE_QC_PROFILE" = preview ]; then
  test -f .fixture-native-input || exit 96
fi
printf '%s:%s\n' "$MF_SOURCE_QC_PROFILE" "$*" >> "$QC_TEST_LOG"
''',
        }.items():
            path = tools / name
            path.write_text(script)
            path.chmod(0o700)
        self.log = self.root / "commands.log"
        self.env = dict(os.environ, PATH=f"{tools}:{os.environ['PATH']}",
            QC_TEST_LOG=str(self.log), MED_EX_SOURCE='{"fixture":"dispatch-only"}')
        self.env.pop("MF_SOURCE_QC_CACHE", None)

    def run_copy(self, fail=False):
        return subprocess.run(["bash", "ops/qc_fabric_sources.sh"], cwd=self.root,
            env=dict(self.env, QC_TEST_SRTP_FAIL="1" if fail else "0"),
            text=True, capture_output=True, timeout=15)

    def test_fresh_preview_copy_seeds_its_own_cache_before_compile(self):
        result = self.run_copy()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        calls = self.log.read_text().splitlines()
        self.assertLess(calls.index("native-input:preview"),
                        calls.index("preview:compile --warnings-as-errors"))
        self.assertFalse(any("native-input:exam" in call or "native-input:handheld" in call for call in calls))

    def test_refused_native_input_blocks_fresh_preview_compile(self):
        result = self.run_copy(fail=True)
        self.assertEqual(result.returncode, 97, result.stdout + result.stderr)
        self.assertNotIn("preview:compile --warnings-as-errors", self.log.read_text().splitlines())


class DetachedReuseTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="fabric-detached-reuse-")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.consumers = self.root / "consumers"
        self.previous = self.root / "installed"
        self.output = self.root / "new"
        self.manifest = self.root / "manifest.json"
        for directory in (self.consumers, self.previous, self.output):
            directory.mkdir()
        self.artifacts = {"selection": {"all": True, "package": None},"manifest_sha256": "a" * 64, "registry": "candidate"}
        self.registry = {"kind": "candidate", "url": "http://127.0.0.1:12345"}
        for directory in (self.previous, self.consumers):
            (directory / "artifacts.json").write_text(json.dumps(self.artifacts))
            (directory / "registry.json").write_text(json.dumps(self.registry))
        self.manifest.write_text(json.dumps(self.artifacts))
        for role in ("exam", "handheld", "preview"):
            directory = self.consumers / role
            directory.mkdir()
            (directory / "mix.lock").write_text(role + " original lock\n")
            shutil.copy(directory / "mix.lock", self.previous / f"{role}-mix.lock")
            (self.previous / f"{role}-dependencies.txt").write_text(role + " dependencies\n")
            installed = json.dumps({"role": role, "lock_sha256": "b" * 64})
            (self.previous / f"{role}-installed.json").write_text(installed)
            (directory / "actual-installed.json").write_text(installed)

    def run_reuse(self, *, success):
        # Stub external artifact verification and Hex configuration, not reuse
        # logic. The actual shell comparison and evidence paths are exercised.
        script = r'''
source "$1"
export MF_RELEASE_EXPECTATIONS="$3"
elixir() {
    case "$2" in
        inputs) cp -- "$4" "$6" ;;
        registry) jq -n --arg url "$4" '{kind:"candidate",url:$url}' > "$5" ;;
        installed) cp -- "$4/actual-installed.json" "$6" ;;
        *) exit 99 ;;
    esac
}
mix() {
    [[ "$*" == "hex.repo show hexpm --url" ]] || exit 98
    echo "http://127.0.0.1:12345"
}
reverify_detached_consumers "$2" "$3" "$4" "$5" "$6"
'''
        result = subprocess.run(
            ["bash", "-euo", "pipefail", "-c", script, "reuse-test",
             str(SCRIPT.with_name("detached_consumers.sh")), str(self.root),
             str(self.manifest), str(self.consumers), str(self.previous), str(self.output)],
            text=True, capture_output=True, timeout=10,
        )
        if success:
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            for role in ("exam", "handheld", "preview"):
                for suffix in ("installed.json", "mix.lock", "dependencies.txt"):
                    name = f"{role}-{suffix}"
                    self.assertEqual((self.output / name).read_bytes(), (self.previous / name).read_bytes())
        else:
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_reuses_verified_roles_without_resolving_or_compiling_again(self):
        self.run_reuse(success=True)

    def test_changed_manifest_is_rejected(self):
        self.manifest.write_text(json.dumps(dict(self.artifacts, manifest_sha256="c" * 64)))
        self.run_reuse(success=False)

    def test_changed_lock_is_rejected(self):
        (self.consumers / "preview/mix.lock").write_text("different lock")
        self.run_reuse(success=False)

    def test_changed_installed_identity_is_rejected(self):
        (self.consumers / "handheld/actual-installed.json").write_text("{}")
        self.run_reuse(success=False)

    def test_missing_prior_evidence_is_rejected(self):
        (self.previous / "exam-installed.json").unlink()
        self.run_reuse(success=False)

    def test_changed_registry_is_rejected(self):
        (self.consumers / "registry.json").write_text("{}")
        self.run_reuse(success=False)


if __name__ == "__main__":
    unittest.main()

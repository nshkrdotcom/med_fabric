"""Exercise the real shell parser/bootstrap; substitute host probes, not scope.

No service, package manager, BEAM, registry or mount is started by this suite.
"""
import json
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

SOURCE = Path(__file__).resolve().parents[1]


class SelectedReleaseTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="fabric-selected-")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.fabric = self.root / "med_fabric"
        for name in ("ops/qualify_release.sh", "build_support/host_inputs.py",
                     "build_support/release_matrix.json", ".tool-versions"):
            target = self.fabric / name
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(SOURCE / name, target)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.calls = self.root / "probe-calls.jsonl"
        interpreter = self.bin / "python3"
        interpreter.write_text(f"#!{sys.executable}\n" + '''import json,os,runpy,sys
from pathlib import Path
namespace=runpy.run_path(sys.argv[1],run_name="host_probe_fixture")
def probe(name,args,evidence):
 with open(os.environ["TEST_PROBE_CALLS"],"a") as f:f.write(json.dumps(name)+"\\n")
 if name in os.environ.get("TEST_MISSING_INPUTS","").split(","):
  raise namespace["InputError"]("Missing fixture prerequisite: "+name)
 return {"fixture":True,"paths":{key:getattr(args,key,None) for key in ("volume","enospc_root","turnserver")}}
namespace["preflight"].__globals__["probe_input"]=probe
raise SystemExit(namespace["main"](sys.argv[2:]))
''')
        interpreter.chmod(0o700)
        self.env = dict(os.environ, PATH=f"{self.bin}:{os.environ['PATH']}",
                        TEST_PROBE_CALLS=str(self.calls), PYTHONDONTWRITEBYTECODE="1")

    def invoke(self, *args, missing=""):
        return subprocess.run(["bash", str(self.fabric / "ops/qualify_release.sh"),
                               *args], env=dict(self.env, TEST_MISSING_INPUTS=missing),
                              cwd=self.root, text=True, capture_output=True, timeout=15)

    def test_invalid_selection_fails_before_probes_or_evidence(self):
        selections = [[], ["--all", "--package", "mf_preview"],
                      ["--package", "med_ex"], ["--package", "unknown"],
                      ["--all", "--all"], ["--package", "mf_exam", "--unknown"],
                      ["--package", "mf_exam", "--fix-format"]]
        for i, selector in enumerate(selections):
            with self.subTest(selector=selector):
                out = self.root / f"invalid-{i}"
                result = self.invoke(*selector, "--preflight", "--evidence", str(out))
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(out.exists())
                self.assertFalse(self.calls.exists())

    def test_each_fabric_preflight_is_independent_and_has_no_receipt(self):
        expected = {
            "mf_exam": ["med_ex", "mf_exam"],
            "mf_handheld": ["med_ex", "mf_handheld"],
            "mf_preview": ["med_ex", "med_ex_opus", "med_ex_rtc", "mf_preview"],
        }
        for package, keys in expected.items():
            with self.subTest(package=package):
                out = self.root / package
                result = self.invoke("--package", package, "--preflight", "--evidence", str(out))
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                report = json.loads((out / "host-preflight.json").read_text())
                self.assertEqual(report["expected_keys"], keys)
                self.assertIs(report["qualification_receipt"], False)
                self.assertFalse((out / "worktrees").exists())
                self.assertFalse((out / "outcome").exists())
                self.assertFalse((self.root / "med_ex").exists())
                ids = {item["id"] for item in report["checks"]}
                if package == "mf_preview":
                    self.assertFalse(ids & {"postgres", "docker-hapi", "loop", "soak"})
                if package == "mf_handheld":
                    self.assertFalse(ids & {"postgres", "docker-hapi", "turnserver", "browser", "srtp"})

    def test_all_reports_independent_failures_and_blocked_children(self):
        out = self.root / "all"
        result = self.invoke("--all", "--preflight", "--evidence", str(out),
                             missing="beam,postgres,turnserver")
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        report = json.loads((out / "host-preflight.json").read_text())
        states = {row["id"]: row["status"] for row in report["checks"]}
        self.assertEqual(len(report["expected_keys"]), 6)
        for name in ("beam", "postgres", "turnserver"):
            self.assertEqual(states[name], "missing")
        self.assertEqual(states["hex-rebar"], "blocked")
        self.assertEqual(states["weld"], "blocked")
        self.assertFalse(report["qualification_receipt"])
        self.assertFalse((out / "outcome").exists())

    def test_evidence_inside_explicit_sdk_is_rejected_before_probe(self):
        sdk = self.root / "elsewhere-sdk"
        sdk.mkdir()
        out = sdk / "evidence"
        result = self.invoke("--package", "mf_preview", "--sdk", str(sdk),
                             "--preflight", "--evidence", str(out))
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(out.exists())
        self.assertFalse(self.calls.exists())

    def test_existing_or_linked_evidence_is_rejected(self):
        existing = self.root / "existing"
        existing.mkdir()
        linked = self.root / "linked"
        linked.symlink_to(existing, target_is_directory=True)
        for out in (existing, linked, self.fabric / "evidence"):
            with self.subTest(path=str(out)):
                result = self.invoke("--package", "mf_handheld", "--preflight", "--evidence", str(out))
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse((out / "host-preflight.json").exists())
                self.assertFalse(self.calls.exists())

    def test_relative_host_paths_keep_the_callers_directory(self):
        result = self.invoke("--all", "--preflight", "--evidence", "relative-evidence",
                             "--volume", "owned-volume", "--enospc-root", "owned-loop",
                             "--turnserver", "tools/turnserver")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        report = json.loads((self.root / "relative-evidence/host-preflight.json").read_text())
        measured = report["checks"][0]["measured"]["paths"]
        self.assertEqual(measured, {"volume": str(self.root / "owned-volume"),
                                   "enospc_root": str(self.root / "owned-loop"),
                                   "turnserver": str(self.root / "tools/turnserver")})
        self.assertFalse((self.root / "relative-evidence/outcome").exists())


@unittest.skipUnless(shutil.which("jq") and shutil.which("timeout"),
                     "Selected stage dispatch needs jq and GNU timeout")
class SelectedStageDispatchTest(unittest.TestCase):
    def test_false_all_selection_reaches_the_signed_registry_callback(self):
        # Execute the actual owner guard, selection branch and registry command
        # assembly. The Elixir stub records dispatch only; no archive, lock,
        # source proof or qualification receipt is declared verified here.
        with tempfile.TemporaryDirectory(prefix="fabric-stage-") as directory:
            root = Path(directory)
            run = root / "evidence"
            fabric = run / "worktrees/med_fabric"
            for name in ("ops/qualify_release_stages.sh", "build_support/release_matrix.json"):
                target = fabric / name
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(SOURCE / name, target)
            plan = json.loads(subprocess.check_output([
                sys.executable, str(SOURCE / "build_support/host_inputs.py"), "plan",
                "--repo", "med_fabric", "--root", str(SOURCE), "--package", "mf_handheld"],
                text=True))
            matrix = json.loads((SOURCE / "build_support/release_matrix.json").read_text())
            projects = [".", "tools/maintainer"] + [project for stage in plan["stages"]
                for project in matrix["qualification_host"]["stages"][stage]["projects"]]
            for project in dict.fromkeys(projects):
                target = fabric / project / "mix.lock"
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(SOURCE / project / "mix.lock", target)
            (run / "release-plan.json").write_text(json.dumps(plan))
            (run / "approved-expectations.json").write_text(json.dumps({
                "expected_keys": plan["expected_keys"],
                "selection": dict(plan["selection"], repository="med_fabric"),
                "packages": {name: {"origin": "released"} for name in plan["expected_keys"]}}))
            (run / "source-repositories.json").write_text("{}")
            (run / "owner").write_text("fixture-owner-token\n")
            (run / "qualification.log").touch()
            manifest = root / "fixture-manifest.json"
            manifest.write_text("{}")
            commands = root / "commands.jsonl"
            binaries = root / "bin"
            binaries.mkdir()
            interpreter = binaries / "elixir"
            interpreter.write_text(f"#!{sys.executable}\nimport json,os,sys\n"
                "with open(os.environ['TEST_ELIXIR_COMMANDS'],'a') as out:out.write(json.dumps(sys.argv[1:])+'\\n')\n")
            interpreter.chmod(0o700)
            environment = dict(os.environ, PATH=f"{binaries}:{os.environ['PATH']}",
                MF_QUALIFICATION_OWNER_TOKEN="fixture-owner-token", MF_QUALIFICATION_SDK="",
                TEST_ELIXIR_COMMANDS=str(commands))
            command = ["bash", str(fabric / "ops/qualify_release_stages.sh"),
                "run", str(run), "--artifacts", str(manifest)]
            result = subprocess.run(command, env=environment, cwd=root,
                text=True, capture_output=True, timeout=15)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr +
                             (run / "qualification.log").read_text())
            dispatched = [json.loads(line) for line in commands.read_text().splitlines()]
            self.assertEqual(len(dispatched), 2)
            self.assertEqual(dispatched[0][1], "inputs")
            self.assertEqual(dispatched[1][1], "with_registry")
            self.assertEqual(dispatched[1][-2:], ["__selected_source", str(run)])
            self.assertFalse((run / "outcome").exists())

            commands.unlink()
            refused = subprocess.run(command, env=dict(environment,
                MF_QUALIFICATION_OWNER_TOKEN="another-owner"), cwd=root,
                text=True, capture_output=True, timeout=15)
            self.assertNotEqual(refused.returncode, 0)
            self.assertFalse(commands.exists())

            # Candidate SDK inputs cannot use a missing proof. A proof output
            # for different manifest bytes also fails before archive dispatch.
            expected_path = run / "approved-expectations.json"
            expected = json.loads(expected_path.read_text())
            expected["packages"]["med_ex"]["origin"] = "candidate"
            expected_path.write_text(json.dumps(expected))
            refused = subprocess.run(command, env=environment, cwd=root,
                text=True, capture_output=True, timeout=15)
            self.assertNotEqual(refused.returncode, 0)
            self.assertIn("Supply completed exact SDK source proof", (run / "qualification.log").read_text())
            self.assertFalse(commands.exists())

            if shutil.which("git"):
                sdk = root / "sdk-source-fixture"
                sdk.mkdir()
                subprocess.run(["git", "init", "--quiet", str(sdk)], check=True)
                subprocess.run(["git", "-C", str(sdk), "-c", "user.name=Fixture",
                    "-c", "user.email=fixture@example.invalid", "commit", "--quiet",
                    "--allow-empty", "-m", "Local test fixture"], check=True)
                revision = subprocess.check_output(["git", "-C", str(sdk), "rev-parse", "HEAD"], text=True).strip()
                (run / "source-repositories.json").write_text(json.dumps({"med_ex": str(sdk)}))
                (run / "sdk-proof.json").write_text(json.dumps({
                    "schema": "medex.sdk_source_proof.v1", "expected_keys": ["med_ex"],
                    "sdk_source_revision": revision, "gate_receipts": {"fixture": "not-release-proof"},
                    "manifest_sha256": "0" * 64,
                    "expectations_sha256": hashlib.sha256(expected_path.read_bytes()).hexdigest()}))
                refused = subprocess.run(command, env=environment, cwd=root,
                    text=True, capture_output=True, timeout=15)
                self.assertNotEqual(refused.returncode, 0)
                self.assertIn("Manifest changed after SDK source proof", (run / "qualification.log").read_text())
                self.assertFalse(commands.exists())


if __name__ == "__main__":
    unittest.main()

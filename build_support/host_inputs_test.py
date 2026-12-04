"""Offline orchestration, ownership and cache tests. Fake relay/build inputs do
not qualify Coturn, libSRTP, libopus, privileges, browser or actual artifacts.
Run this same tracked helper/test pair from either standalone checkout.
"""
import argparse
import contextlib
import copy
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import signal
import socket
import stat
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import unittest
from concurrent.futures import ThreadPoolExecutor
from unittest import mock

SPEC = importlib.util.spec_from_file_location("host_inputs", Path(__file__).with_name("host_inputs.py"))
H = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(H)


class HostInputsTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="host-input-unit-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.env = mock.patch.dict(os.environ, {"XDG_CACHE_HOME": str(self.root / "cache")})
        self.env.start(); self.addCleanup(self.env.stop)
        self.matrix = H.load_matrix()

    def test_all_six_independent_closures_and_input_masks(self):
        cases = {
            "med_ex": {"med_ex"}, "med_ex_opus": {"med_ex_opus"}, "med_ex_rtc": {"med_ex_rtc"},
            "mf_exam": {"mf_exam", "med_ex"}, "mf_handheld": {"mf_handheld", "med_ex"},
            "mf_preview": {"mf_preview", "med_ex", "med_ex_opus", "med_ex_rtc"},
        }
        for name, expected in cases.items():
            with self.subTest(package=name):
                repo = "med_ex" if name.startswith("med_ex") else "med_fabric"
                plan = H.selection(self.matrix, repo, name)
                self.assertEqual(set(plan["expected_keys"]), expected)
                self.assertEqual(plan["stages"], self.matrix["qualification_host"]["packages"][name])
                if name != "mf_exam": self.assertNotIn("postgres", plan["inputs"])
                if name != "mf_exam": self.assertNotIn("docker-hapi", plan["inputs"])
                if name not in ("med_ex_rtc", "mf_preview"): self.assertNotIn("turnserver", plan["inputs"])
                if name in ("med_ex_opus", "med_ex_rtc", "mf_preview"): self.assertNotIn("loop", plan["inputs"])
        sdk = H.selection(self.matrix, "med_ex", all_packages=True)
        all_packages = H.selection(self.matrix, "med_fabric", all_packages=True)
        self.assertEqual(set(sdk["expected_keys"]), set(cases) - {"mf_exam", "mf_handheld", "mf_preview"})
        self.assertEqual(set(all_packages["expected_keys"]), set(cases))
        self.assertIn("integrated", all_packages["stages"])
        self.assertTrue({"postgres", "turnserver", "docker-hapi", "browser", "loop", "soak"} <= set(all_packages["inputs"]))
        for repo, name in (("med_ex", "mf_preview"), ("med_fabric", "med_ex")):
            with self.assertRaises(H.InputError): H.selection(self.matrix, repo, name)

    def test_matrix_rejects_unknown_dependencies_stages_and_prerequisites(self):
        mutations = [
            lambda m: m["packages"][0]["dependencies"].append("seventh"),
            lambda m: m["qualification_host"]["packages"]["med_ex"].append("unknown"),
            lambda m: m["qualification_host"]["inputs"]["beam"].update(requires=["unknown"]),
            lambda m: m["qualification_host"]["runtime_inputs"].update(unknown=[]),
        ]
        directory = self.root / "repository"; (directory / "build_support").mkdir(parents=True)
        for mutation in mutations:
            matrix = copy.deepcopy(self.matrix); mutation(matrix)
            (directory / "build_support/release_matrix.json").write_text(json.dumps(matrix))
            with self.assertRaises(H.InputError): H.load_matrix(directory)
        matrix = copy.deepcopy(self.matrix)
        matrix["qualification_host"]["inputs"]["beam"]["requires"] = ["hex-rebar"]
        with self.assertRaisesRegex(H.InputError, "Cyclic"):
            H.selection(matrix, "med_ex", "med_ex")

    def test_preflight_aggregates_independent_missing_inputs_and_never_prepares(self):
        evidence = self.root / "evidence"
        args = argparse.Namespace(root=str(H.ROOT), repo="med_fabric", package=None, all=True,
                                  evidence=str(evidence), turnserver=None, volume=None, enospc_root=None)
        called = []
        def probe(name, *_):
            called.append(name)
            if name in ("beam", "postgres", "turnserver"): raise H.InputError("Missing fixture " + name)
            return {"fixture_only": True}
        with mock.patch.object(H, "probe_input", side_effect=probe), \
             mock.patch.object(H, "prepare") as prepare, \
             mock.patch.object(H.urllib.request, "urlopen") as download, \
             contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(H.preflight(args), 2)
        prepare.assert_not_called(); download.assert_not_called()
        report = json.loads((evidence / "host-preflight.json").read_text())
        states = {row["id"]: row["status"] for row in report["checks"]}
        for name in ("beam", "postgres", "turnserver"): self.assertEqual(states[name], "missing")
        self.assertEqual(states["hex-rebar"], "blocked"); self.assertEqual(states["weld"], "blocked")
        self.assertNotIn("hex-rebar", called); self.assertNotIn("weld", called)
        self.assertFalse(report["qualification_receipt"])
        self.assertEqual(stat.S_IMODE(evidence.stat().st_mode), 0o700)

    def test_evidence_refuses_existing_checkout_and_symlink_destinations(self):
        checkout = self.root / "repo"; checkout.mkdir()
        with self.assertRaises(H.InputError): H.private_directory(checkout, [checkout])
        with self.assertRaises(H.InputError): H.private_directory(checkout / "evidence", [checkout])
        link = self.root / "link"; link.symlink_to(checkout, target_is_directory=True)
        with self.assertRaises(H.InputError): H.private_directory(link / "evidence")
        self.assertFalse((checkout / "evidence").exists())

    def test_invalid_explicit_inputs_never_fall_back_or_download(self):
        for name, pin in H.PINS.items():
            for invalid in ("", "relative.tar.gz", str(self.root / "missing")):
                with self.subTest(name=name, override=invalid), \
                     mock.patch.dict(os.environ, {pin["override"]: invalid}), \
                     mock.patch.object(H.urllib.request, "urlopen") as download:
                    with self.assertRaises((H.InputError, OSError)): H.verified_archive(name, fetch=True)
                    download.assert_not_called()
        for value in ("", "turnserver", str(self.root / "missing")):
            with mock.patch.object(H.shutil, "which") as lookup:
                with self.assertRaises(H.InputError): H.turnserver_path(value)
                lookup.assert_not_called()
        with mock.patch.dict(os.environ, MED_EX_OPUS_DECODER=""), \
             mock.patch.object(H.ctypes.util, "find_library") as lookup:
            with self.assertRaises(H.InputError): H.decoder_identity()
            lookup.assert_not_called()

    def test_explicit_turnserver_wins_and_fallback_checks_sbin(self):
        binary = self.root / "turnserver"; binary.write_text("fixture"); binary.chmod(0o700)
        with mock.patch.object(H.shutil, "which", return_value="/elsewhere") as lookup:
            self.assertEqual(H.turnserver_path(str(binary)), str(binary)); lookup.assert_not_called()
        with mock.patch.object(H.shutil, "which", return_value=None), \
             mock.patch.object(H, "executable", return_value="/usr/sbin/turnserver") as resolve:
            self.assertEqual(H.turnserver_path(), "/usr/sbin/turnserver")
            resolve.assert_called_once_with("/usr/sbin/turnserver")
        with mock.patch.object(H, "run", return_value="14.19.20"):
            with self.assertRaises(H.InputError): H.turn_version(str(binary))

    def archive(self, name, entries):
        archive = self.root / (name + ".tar.gz")
        with tarfile.open(archive, "w:gz") as tar:
            for filename, kind, target in entries:
                item = tarfile.TarInfo(filename)
                if kind == "file": item.size = len(target); tar.addfile(item, io.BytesIO(target))
                else:
                    item.type = {"symlink": tarfile.SYMTYPE, "hardlink": tarfile.LNKTYPE, "fifo": tarfile.FIFOTYPE}[kind]
                    item.linkname = target; tar.addfile(item)
        pin = {**H.PINS[name], "sha256": H.sha(archive)}
        return archive, pin

    def test_archive_validation_preserves_pin_and_refuses_links_escape_and_duplicates(self):
        root = H.PINS["opus"]["root"]
        entries = [[("../outside", "file", b"x")], [("/absolute", "file", b"x")],
                   [(root + "/link", "symlink", "../../outside")], [(root + "/link", "hardlink", "x")],
                   [(root + "/pipe", "fifo", "")], [(root + "/x", "file", b"1"), (root + "/x", "file", b"2")]]
        for index, rows in enumerate(entries):
            archive, pin = self.archive("opus", rows); destination = self.root / str(index); destination.mkdir()
            with mock.patch.dict(H.PINS, opus=pin), self.assertRaises(H.InputError):
                H.extract_source(archive, destination, "opus")
        self.assertFalse((self.root / "outside").exists())
        archive, pin = self.archive("opus", [(root + "/configure", "file", b"checked")])
        destination = self.root / "valid"; destination.mkdir()
        with mock.patch.dict(H.PINS, opus=pin):
            output = H.extract_source(archive, destination, "opus")
            self.assertEqual((output / "configure").read_bytes(), b"checked")
            self.assertEqual((output / "configure").stat().st_mtime, 0)
            archive.write_bytes(b"changed")
            with self.assertRaisesRegex(H.InputError, "changed"):
                H.extract_source(archive, self.root, "opus")

    def test_coturn_unused_links_are_skipped_only_in_declared_trees(self):
        root = H.PINS["coturn"]["root"]
        archive, pin = self.archive("coturn", [(root + "/man/link", "symlink", "/outside"),
                                               (root + "/configure", "file", b"configure")])
        destination = self.root / "source"; destination.mkdir()
        with mock.patch.dict(H.PINS, coturn=pin):
            output = H.extract_source(archive, destination, "coturn")
        self.assertFalse((output / "man/link").exists())
        self.assertTrue((output / "configure").is_file())

    def test_native_output_inventory_detects_bytes_modes_links_and_extra_files(self):
        output = self.root / "native"; output.mkdir()
        binary = output / "binary"; binary.write_bytes(b"original"); binary.chmod(0o755)
        link = output / "library"; link.symlink_to("binary")
        before = H.native_output_files(output)
        binary.write_bytes(b"changed")
        self.assertNotEqual(H.native_output_files(output), before)
        binary.write_bytes(b"original"); binary.chmod(0o644)
        self.assertNotEqual(H.native_output_files(output), before)
        binary.chmod(0o755); (output / "extra").write_text("unexpected")
        self.assertNotEqual(H.native_output_files(output), before)
        link.unlink(); link.symlink_to(self.root / "outside")
        (self.root / "outside").write_text("outside")
        with self.assertRaisesRegex(H.InputError, "escapes"): H.native_output_files(output)

    def test_concurrent_verified_opus_preparation_is_private_and_never_fetches(self):
        root = H.PINS["opus"]["root"]
        archive, pin = self.archive("opus", [(root + "/configure", "file", b"fixture")])
        with mock.patch.dict(H.PINS, opus=pin), \
             mock.patch.dict(os.environ, MED_EX_OPUS_TARBALL=str(archive)), \
             mock.patch.object(H.urllib.request, "urlopen") as download:
            with ThreadPoolExecutor(max_workers=4) as pool:
                results = list(pool.map(lambda _: H.prepare("opus"), range(4)))
        self.assertEqual(results, [{"MED_EX_OPUS_TARBALL": str(archive)}] * 4)
        download.assert_not_called()
        self.assertEqual(stat.S_IMODE(H.cache_root().stat().st_mode), 0o700)

    def test_native_prepare_serializes_publication_verifies_reuse_and_survives_interrupt(self):
        root = H.PINS["opus"]["root"]
        archive, pin = self.archive("opus", [(root + "/configure", "file", b"fixture only")])
        installs = []
        interrupted = threading.Event()
        def command(argv, cwd=None, **_):
            if argv[0] == "./configure":
                if interrupted.is_set(): raise KeyboardInterrupt
                Path(cwd, "fixture-prefix").write_text(argv[1].split("=", 1)[1])
            elif "install" in argv:
                prefix = Path(cwd, "fixture-prefix").read_text()
                dest = Path(next(v.split("=", 1)[1] for v in argv if v.startswith("DESTDIR=")))
                library = dest / prefix.lstrip("/") / "lib/libopus.so.0"
                library.parent.mkdir(parents=True)
                library.write_bytes(b"OFFLINE CACHE FIXTURE; NOT A SHARED LIBRARY")
                library.with_name("libopus.so").symlink_to(library.name)
                installs.append(str(library))
            return "fixture toolchain identity"
        with mock.patch.dict(H.PINS, opus=pin), \
             mock.patch.dict(os.environ, MED_EX_OPUS_TARBALL=str(archive)), \
             mock.patch.object(H, "executable", return_value=sys.executable), \
             mock.patch.object(H, "run", side_effect=command), \
             mock.patch.object(H, "linked_identity", return_value=[]), \
             mock.patch.object(H, "development_libraries", return_value=[]):
            with ThreadPoolExecutor(max_workers=4) as pool:
                results = list(pool.map(lambda _: H.prepare("opus-decoder"), range(4)))
            self.assertEqual(len(installs), 1)
            self.assertEqual(results, [results[0]] * 4)
            library = Path(results[0]["MED_EX_OPUS_DECODER"])
            original = library.read_bytes()
            interrupted.set()
            with mock.patch.dict(os.environ, CFLAGS="new input recipe"), self.assertRaises(KeyboardInterrupt):
                H.prepare("opus-decoder")
            self.assertEqual(library.read_bytes(), original)
            self.assertFalse(list(H.cache_root().glob(".prepare-*")))
            self.assertEqual(H.prepare("opus-decoder"), results[0])
            library.write_bytes(b"tampered")
            with self.assertRaisesRegex(H.InputError, "output changed"):
                H.prepare("opus-decoder")

    def test_timed_out_command_retires_its_owned_child_group(self):
        pid_file = self.root / "processes.json"
        script = self.root / "owner.py"
        script.write_text('''import json, os, signal, subprocess, sys, time
from pathlib import Path
child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)"])
def retire(*_):
    child.wait(timeout=2)
    sys.exit(0)
signal.signal(signal.SIGTERM, retire)
Path(sys.argv[1]).write_text(json.dumps([os.getpid(), child.pid]))
time.sleep(60)
''')
        with self.assertRaises(subprocess.TimeoutExpired):
            H.run([sys.executable, str(script), str(pid_file)], timeout=0.5)
        pids = json.loads(pid_file.read_text())
        for pid in pids:
            self.assertFalse(Path(f"/proc/{pid}").exists(), f"owned PID {pid} survived timeout")

    def test_fabric_preflight_uses_its_helpers_with_stale_sdk_directories(self):
        for name in ("qualification", "extensions", "ops", "build_support"):
            (self.root / name).mkdir()
        helper = self.root / "ops/with_enospc_fixture.sh"
        helper.write_text("owned fixture")
        pin = self.root / "build_support/opus-SHA256SUMS"
        pin.write_text(H.PINS["opus"]["sha256"])
        archive = self.root / "opus.tar"
        archive.write_text("archive fixture")
        args = argparse.Namespace(root=str(self.root), repo="med_fabric")

        with mock.patch.object(H, "run") as run:
            self.assertTrue(H.probe_input("loop", args, self.root)["owned_mount_lifecycle"])
            run.assert_called_once_with(["bash", str(helper), str(self.root), "true"], timeout=60)

        with mock.patch.object(H, "verified_archive", return_value=archive), \
             mock.patch.object(H, "binary_identity") as identify:
            H.probe_input("opus-source", args, self.root)
            identify.assert_called_once_with(archive)

    def test_existing_enospc_fixture_needs_no_new_mount_authority(self):
        mount = self.root / "mount"; mount.mkdir(mode=0o700)
        marker = {"schema": "medex.enospc_fixture.v2", "mount": str(mount), "source": "/dev/loop777",
                  "max_fill_bytes": 134217728}
        (mount / ".med-ex-enospc-fixture.json").write_text(json.dumps(marker))
        (mount / ".med-ex-enospc-fixture.json").chmod(0o600)
        def command(argv, **_):
            if "--json" in argv: return json.dumps({"filesystems": [{"fstype": "ext4", "source": "/dev/loop777", "target": str(mount)}]})
            if "--format=%S" in argv: return "4096"
            raise AssertionError("unexpected command: " + repr(argv))
        args = argparse.Namespace(root=str(H.ROOT), enospc_root=str(mount))
        with mock.patch.object(H, "run", side_effect=command), mock.patch.object(H, "executable", side_effect=lambda name: name):
            result = H.probe_input("loop", args, self.root)
            self.assertTrue(result["existing_fixture_verified"])
            self.assertFalse(result["owned_mount_lifecycle"])
            (mount / "unrelated").write_text("must never be filled")
            with self.assertRaisesRegex(H.InputError, "unrelated"): H.probe_input("loop", args, self.root)

    def test_srtp_pkg_config_and_loaded_version_are_checked(self):
        for version, loaded in (("2.6.0", "libsrtp2 2.7.0"), ("2.7.0", "libsrtp2 2.6.0"),
                                ("2.7.0", "libsrtp2 2.7.00")):
            with self.subTest(version=version, loaded=loaded), \
                 mock.patch.object(H, "srtp_prebuilt_identity", return_value={"fixture": True}), \
                 mock.patch.object(H, "compile_probe", return_value={"version": version, "probe": loaded}):
                with self.assertRaisesRegex(H.InputError, "mismatch"):
                    H.probe_input("srtp", argparse.Namespace(root=str(H.ROOT)), self.root)
        expected = {"version": "2.7.0", "probe": "libsrtp2 2.7.0"}
        with mock.patch.object(H, "compile_probe", return_value=expected), \
             mock.patch.object(H, "srtp_prebuilt_identity", return_value={"fixture": True}):
            result = H.probe_input("srtp", argparse.Namespace(root=str(H.ROOT)), self.root)
            self.assertEqual(result["private_source_route"], expected)
            self.assertEqual(result["required_modes"], ["private-source", "default-installed"])

    def test_prebuilt_input_accepts_only_the_repository_pin_and_never_downloads_at_preflight(self):
        archive, _ = self.archive("libsrtp", [("payload/lib/libsrtp2.so.1", "file", b"OFFLINE FIXTURE"),
                                               ("payload/lib/libsrtp2.so", "symlink", "libsrtp2.so.1")])
        with mock.patch.dict(os.environ, MED_EX_SRTP_PREBUILT_TARBALL=str(archive)), \
             mock.patch.object(H.urllib.request, "urlopen") as download:
            with self.assertRaisesRegex(H.InputError, "checksum mismatch"):
                H.srtp_prebuilt_identity()
            pin = {**H.PINS["srtp-prebuilt"], "sha256": H.sha(archive)}
            with mock.patch.dict(H.PINS, {"srtp-prebuilt": pin}):
                result = H.srtp_prebuilt_identity()
                self.assertEqual(result["archive"]["sha256"], pin["sha256"])
                self.assertEqual(result["declared_target"], pin["target"])
                self.assertEqual(result["url"], pin["urls"][0])
                self.assertFalse(result["actual_bundlex_target_verified"])
                self.assertFalse(result["qualification_receipt"])
                self.assertEqual(result["archive_entries"], 2)
            bad, _ = self.archive("libsrtp", [("payload/lib/link", "symlink", "../../outside")])
            with mock.patch.dict(H.PINS, {"srtp-prebuilt": {**pin, "sha256": H.sha(bad)}}):
                with self.assertRaisesRegex(H.InputError, "Escaping"): H.srtp_prebuilt_identity()
            download.assert_not_called()

    def test_prepare_prebuilt_populates_verified_cache_for_offline_reuse(self):
        archive, _ = self.archive("libsrtp", [("payload/lib/libsrtp2.so", "file", b"OFFLINE FIXTURE")])
        with mock.patch.dict(os.environ):
            os.environ.pop("MED_EX_SRTP_PREBUILT_TARBALL", None)
            with mock.patch.object(H.urllib.request, "urlopen") as download:
                with self.assertRaisesRegex(H.InputError, "Missing verified"):
                    H.srtp_prebuilt_identity()
                download.assert_not_called()
                pin = {**H.PINS["srtp-prebuilt"], "sha256": H.sha(archive)}
                with mock.patch.dict(H.PINS, {"srtp-prebuilt": pin}):
                    download.return_value = io.BytesIO(archive.read_bytes())
                    settings = H.prepare("srtp-prebuilt")
                    cached = H.srtp_prebuilt_identity()["archive"]
                    self.assertEqual(settings, {pin["override"]: cached["path"]})
                    self.assertEqual(cached["sha256"], pin["sha256"])
                    download.assert_called_once_with(pin["urls"][0], timeout=30)


RELAY_SCRIPT = r'''#!/usr/bin/env python3
import json, os, signal, socket, sys, time
from pathlib import Path
if sys.argv[1:] == ["--version"]:
    print("4.19.2 OFFLINE TEST FIXTURE"); sys.exit(0)
assert len(sys.argv) == 3 and sys.argv[1] == "-c"
config = Path(sys.argv[2]); data = config.read_text(); values = {}
for line in data.splitlines():
    if "=" in line:
        key, value = line.split("=", 1); values[key] = value
assert "no-dtls" not in data and "dtls\n" not in data
assert config.stat().st_mode & 0o077 == 0
port = int(values["listening-port"])
Path(os.environ["MED_TEST_RELAY_PID_FILE"]).write_text(json.dumps({"pid": os.getpid(), "port": port, "config": str(config)}))
mode = os.environ.get("MED_TEST_RELAY_MODE", "normal")
if mode == "exit": sys.exit(7)
if mode == "ignore-term": signal.signal(signal.SIGTERM, signal.SIG_IGN)
sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); sock.bind(("127.0.0.1", port))
while True:
    packet, address = sock.recvfrom(1024)
    if mode == "stall": continue
    reply = b"\x01\x01\x00\x00" + packet[4:20]
    if mode == "wrong-transaction": reply = reply[:8] + b"x" * 12
    sock.sendto(reply, address)
'''


@unittest.skipUnless(sys.platform == "linux", "requires Linux owned socket/child inspection")
class RelayLifecycleTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="relay-unit-"); self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name); self.binary = self.root / "turnserver"
        self.binary.write_text(RELAY_SCRIPT); self.binary.chmod(0o700)
        self.pidfile = self.root / "child.json"
        patch = mock.patch.dict(os.environ, MED_TEST_RELAY_PID_FILE=str(self.pidfile))
        patch.start(); self.addCleanup(patch.stop)

    def child(self): return json.loads(self.pidfile.read_text())

    def assert_retired(self, child):
        self.assertFalse(Path(f"/proc/{child['pid']}").exists(), "owned test child survived")
        self.assertFalse(Path(child["config"]).exists(), "private test config survived")

    def test_real_owned_udp_readiness_and_private_static_and_rest_credentials(self):
        for mode in ("static", "rest"):
            with self.subTest(mode=mode), H.relay(str(self.binary), mode) as env:
                child = self.child()
                self.assertTrue(H.socket_owned(child["pid"], child["port"], "udp"))
                self.assertIn("turn:127.0.0.1", env["MED_EX_RTC_TURN_URL"])
                self.assertTrue(env["MED_EX_RTC_TURN_CREDENTIAL"])
                if mode == "rest": self.assertTrue(env["MF_QUALIFICATION_TURN_SECRET"])
                argv = Path(f"/proc/{child['pid']}/cmdline").read_bytes()
                self.assertNotIn(env["MED_EX_RTC_TURN_CREDENTIAL"].encode(), argv)
            self.assert_retired(child)

    def test_exception_after_readiness_still_retires_only_its_child(self):
        with self.assertRaisesRegex(RuntimeError, "scenario"):
            with H.relay(str(self.binary)):
                child = self.child(); raise RuntimeError("scenario")
        self.assert_retired(child)

    def test_wrong_transaction_and_pre_yield_interruption_are_cleaned(self):
        with mock.patch.dict(os.environ, MED_TEST_RELAY_MODE="wrong-transaction"), \
             mock.patch.object(H, "RELAY_STARTUP_SECONDS", 0.4):
            with self.assertRaisesRegex(H.InputError, "readiness"):
                with H.relay(str(self.binary)): self.fail("foreign transaction accepted")
        self.assert_retired(self.child())
        with mock.patch.object(H, "socket_owned", side_effect=KeyboardInterrupt):
            with self.assertRaises(KeyboardInterrupt):
                with H.relay(str(self.binary)): self.fail("barrier skipped")
        self.assert_retired(self.child())

    def test_forced_cleanup_is_not_a_graceful_probe_pass(self):
        with mock.patch.dict(os.environ, MED_TEST_RELAY_MODE="ignore-term"), \
             mock.patch.object(H, "RELAY_TERM_SECONDS", 0.1):
            with self.assertRaisesRegex(H.InputError, "forced termination"):
                with H.relay(str(self.binary)): child = self.child()
        self.assert_retired(child)

    def test_early_child_exit_is_not_readiness(self):
        with mock.patch.dict(os.environ, MED_TEST_RELAY_MODE="exit"):
            with self.assertRaisesRegex(H.InputError, "readiness"):
                with H.relay(str(self.binary)): self.fail("exited child accepted")
        self.assert_retired(self.child())

    def test_concurrent_fixtures_keep_distinct_owners_and_ports(self):
        with H.relay(str(self.binary)):
            first = self.child()
            with H.relay(str(self.binary)):
                second = self.child()
                self.assertNotEqual(first["pid"], second["pid"])
                self.assertNotEqual(first["port"], second["port"])
            self.assert_retired(second)
            self.assertTrue(Path(f"/proc/{first['pid']}").exists())
        self.assert_retired(first)

    def test_cli_sigterm_during_readiness_reaps_the_owned_child(self):
        env = {**os.environ, "MED_TEST_RELAY_MODE": "stall"}
        with subprocess.Popen([sys.executable, str(Path(H.__file__)), "relay", "--turnserver", str(self.binary)],
                              env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as process:
            deadline = time.monotonic() + 3
            while not self.pidfile.exists() and process.poll() is None and time.monotonic() < deadline: time.sleep(0.01)
            self.assertTrue(self.pidfile.exists(), "relay fixture did not start")
            child = self.child(); process.send_signal(signal.SIGTERM)
            output, error = process.communicate(timeout=5)
            self.assertEqual(process.returncode, 130, error.decode())
            self.assertNotIn(b"static-auth-secret", output + error)
        self.assert_retired(child)


if __name__ == "__main__":
    unittest.main()

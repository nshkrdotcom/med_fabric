"""Real cache receipt/extraction functions; external Java identity is a fixture.

These checks do not build Maven/HAPI or establish JDK runtime qualification.
"""
import io
import os
from pathlib import Path
import re
import subprocess
import tarfile
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]


class LocalServicesTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="med-hapi-cache-")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.cache = self.root / "cache"
        self.cache.mkdir()
        self.shell = self.root / "functions.sh"
        source = (ROOT / "ops/local_services.sh").read_text()
        self.assertEqual(source.count('[[ $# == 1 ]]'), 1)
        self.shell.write_text(source.split('[[ $# == 1 ]]')[0])
        self.revision = re.search(r"^hapi_revision=(\w+)$", source, re.M)[1]
        self.project = self.cache / ("hapi-fhir-jpaserver-starter-" + self.revision)
        (self.project / "target").mkdir(parents=True)
        (self.project / "pom.xml").write_text("source fixture")
        self.war = self.project / "target/ROOT.war"
        self.war.write_bytes(b"built fixture")
        (self.cache / ("hapi-" + self.revision + ".tar.gz")).write_bytes(b"source archive fixture")
        (self.cache / "apache-maven-3.9.11-bin.tar.gz").write_bytes(b"maven archive fixture")
        self.java = self.root / "jdk/bin"
        self.java.mkdir(parents=True)
        for name in ("java", "javac"):
            path = self.java / name
            path.write_text('#!/bin/sh\nprintf "%s\\n" "Temurin-21.0.9+10 fixture"\n')
            path.chmod(0o700)
        self.env = dict(os.environ, MF_SERVICE_CACHE=str(self.cache),
                        JAVA_HOME=str(self.java.parent))

    def run_function(self, function, *args):
        return subprocess.run(["bash", "-c", 'source "$1"; shift; "$@"',
                               "_", str(self.shell), function, *map(str, args)],
                              env=self.env, capture_output=True, text=True, timeout=10)

    def receipt(self, mode):
        return self.run_function("hapi_build_receipt", mode)

    def test_cold_cache_needs_real_receipt_and_then_revalidates(self):
        self.assertNotEqual(self.receipt("verify").returncode, 0)
        self.assertEqual(self.receipt("write").returncode, 0)
        self.assertEqual(self.receipt("verify").returncode, 0)

    def test_war_source_mode_archive_and_jdk_changes_invalidate(self):
        mutations = [
            (self.war, lambda p: p.write_bytes(b"different WAR")),
            (self.project / "pom.xml", lambda p: p.write_text("changed source")),
            (self.project / "pom.xml", lambda p: p.chmod(0o700)),
            (self.cache / "apache-maven-3.9.11-bin.tar.gz", lambda p: p.write_bytes(b"changed Maven")),
            (self.java / "java", lambda p: p.write_text('#!/bin/sh\necho different-jdk\n')),
        ]
        for path, mutate in mutations:
            with self.subTest(input=str(path)):
                self.assertEqual(self.receipt("write").returncode, 0)
                mutate(path)
                self.assertNotEqual(self.receipt("verify").returncode, 0)

    def test_added_and_linked_source_cannot_reuse_receipt(self):
        self.assertEqual(self.receipt("write").returncode, 0)
        extra = self.project / "extra.xml"
        extra.write_text("extra")
        self.assertNotEqual(self.receipt("verify").returncode, 0)
        extra.unlink()
        extra.symlink_to(self.project / "pom.xml")
        self.assertNotEqual(self.receipt("verify").returncode, 0)
        self.assertNotEqual(self.receipt("write").returncode, 0)

    def test_safe_extract_accepts_regular_tree_and_refuses_escape_or_link(self):
        for kind in ("regular", "escape", "link", "duplicate"):
            with self.subTest(kind=kind):
                archive = self.root / (kind + ".tar.gz")
                target = self.root / kind
                target.mkdir()
                with tarfile.open(archive, "w:gz") as out:
                    member = tarfile.TarInfo("expected/file" if kind != "escape" else "expected/../../escaped")
                    member.size = 1
                    if kind == "link":
                        member.type = tarfile.SYMTYPE
                        member.linkname = "../../foreign"
                    out.addfile(member, io.BytesIO(b"x"))
                    if kind == "duplicate":
                        out.addfile(member, io.BytesIO(b"x"))
                result = self.run_function("safe_extract", archive, target, "expected")
                self.assertEqual(result.returncode == 0, kind == "regular", result.stderr)
        self.assertFalse((self.root / "escaped").exists())

    def test_release_hapi_pin_has_one_identity_in_all_owners(self):
        files = ["ops/qc_services.sh", "ops/qc_preflight.sh",
                 "build_support/host_inputs.py", "build_support/release_matrix.json"]
        pins = [set(re.findall(r"hapiproject/hapi@sha256:[0-9a-f]{64}",
                              (ROOT / name).read_text())) for name in files]
        self.assertEqual(len(pins[0]), 1)
        self.assertTrue(all(pin == pins[0] for pin in pins))


if __name__ == "__main__":
    unittest.main()

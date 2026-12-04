"""Synthetic payload safety tests; these do not qualify an actual SRTP build."""
import hashlib
import importlib.util
import io
from pathlib import Path
import tarfile
import tempfile
import unittest

SPEC = importlib.util.spec_from_file_location("stage_srtp_payload", Path(__file__).with_name("stage_srtp_payload.py"))
P = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(P)


class PayloadTest(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory(prefix="srtp-payload-test-")
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        self.archive = self.root / "payload.tar.gz"
        self.destination = self.root / "cache/pinned"

    def pack(self, entries):
        with tarfile.open(self.archive, "w:gz") as output:
            for name, content, kind in entries:
                item = tarfile.TarInfo(name)
                if kind == "file":
                    item.size = len(content)
                    item.mode = 0o755
                    output.addfile(item, io.BytesIO(content))
                elif kind == "link":
                    item.type = tarfile.SYMTYPE
                    item.linkname = content
                    output.addfile(item)
                elif kind == "hardlink":
                    item.type = tarfile.LNKTYPE
                    item.linkname = content
                    output.addfile(item)
        return hashlib.sha256(self.archive.read_bytes()).hexdigest()

    def test_exact_payload_can_be_reused_and_stale_cache_is_rejected(self):
        sha = self.pack([("srtp/lib/libsrtp2.so.1", b"fixture library", "file"),
                         ("srtp/lib/libsrtp2.so", "libsrtp2.so.1", "link")])
        first = P.stage(self.archive, sha, self.destination)
        self.assertEqual(first, P.stage(self.archive, sha, self.destination))
        self.assertEqual(first["files"]["lib/libsrtp2.so"], {"link": "libsrtp2.so.1"})
        (self.destination / "lib/libsrtp2.so.1").write_bytes(b"changed")
        with self.assertRaisesRegex(ValueError, "differs"):
            P.stage(self.archive, sha, self.destination)

    def test_independent_digest_is_checked_before_any_cache_creation(self):
        self.pack([("srtp/lib/libsrtp2.so", b"fixture", "file")])
        with self.assertRaisesRegex(ValueError, "checksum"):
            P.stage(self.archive, "0" * 64, self.destination)
        self.assertFalse(self.destination.parent.exists())

    def test_unsafe_and_duplicate_entries_do_not_publish_a_cache(self):
        cases = [
            [("../outside", b"x", "file")],
            [("/absolute", b"x", "file")],
            [("srtp/lib/libsrtp2.so", "../../../outside", "link")],
            [("srtp/lib/libsrtp2.so", "/absolute", "link")],
            [("srtp/lib/libsrtp2.so", "other", "hardlink")],
            [("srtp/lib/libsrtp2.so", b"x", "file"), ("srtp/lib/libsrtp2.so", b"y", "file")],
            [("srtp/lib/libsrtp2.so", b"x", "file"), ("other/lib/a.so", b"y", "file")],
            [("srtp/link", ".", "link"), ("srtp/link/lib/x.so", b"x", "file")],
        ]
        for entries in cases:
            with self.subTest(entries=entries):
                sha = self.pack(entries)
                with self.assertRaises((ValueError, FileNotFoundError)):
                    P.stage(self.archive, sha, self.destination)
                self.assertFalse(self.destination.exists())

    def test_existing_symlink_destination_is_not_followed(self):
        sha = self.pack([("srtp/lib/libsrtp2.so", b"fixture", "file")])
        other = self.root / "other"
        other.mkdir()
        self.destination.parent.mkdir()
        self.destination.symlink_to(other, target_is_directory=True)
        with self.assertRaisesRegex(ValueError, "differs"):
            P.stage(self.archive, sha, self.destination)
        self.assertEqual(list(other.iterdir()), [])


if __name__ == "__main__":
    unittest.main()

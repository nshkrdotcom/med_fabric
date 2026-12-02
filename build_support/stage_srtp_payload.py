"""Stage an independently pinned SRTP payload before Bundlex can use it."""
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import posixpath
import shutil
import stat
import sys
import tarfile
import tempfile


def digest(path):
    with Path(path).open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def inventory(root):
    result = {}
    root = Path(root).resolve(strict=True)
    for path in sorted(root.rglob("*")):
        relative = str(path.relative_to(root))
        info = path.lstat()
        if stat.S_ISLNK(info.st_mode):
            target = path.resolve(strict=True)
            if not target.is_relative_to(root) or not target.is_file():
                raise ValueError("Payload link escapes or points to a directory")
            result[relative] = {"link": os.readlink(path)}
        elif stat.S_ISREG(info.st_mode):
            result[relative] = {"sha256": digest(path), "executable": info.st_mode & 0o111}
        elif not stat.S_ISDIR(info.st_mode):
            raise ValueError("Unexpected payload file type")
    return result


def stage(archive, expected, destination):
    archive = Path(archive)
    destination = Path(destination)
    if not stat.S_ISREG(archive.lstat().st_mode) or digest(archive) != expected:
        raise ValueError("Precompiled payload checksum mismatch")
    destination.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".verified-srtp-", dir=destination.parent) as work:
        work = Path(work)
        payload = work / "payload"
        payload.mkdir(mode=0o700)
        seen = set()
        prefix = None
        with tarfile.open(archive, "r:*") as source:
            for member in source:
                parts = PurePosixPath(member.name).parts
                if (not parts or parts[0] in ("/", "..") or ".." in parts or
                        "\\" in member.name or "\0" in member.name):
                    raise ValueError("Unsafe payload path")
                prefix = prefix or parts[0]
                if parts[0] != prefix:
                    raise ValueError("Payload requires one top-level directory")
                if len(parts) == 1:
                    if not member.isdir():
                        raise ValueError("Payload root is not a directory")
                    continue
                relative = Path(*parts[1:])
                if str(relative) in seen:
                    raise ValueError("Duplicate payload path")
                seen.add(str(relative))
                target = payload / relative
                for parent in target.parents:
                    if parent == payload:
                        break
                    if parent.is_symlink():
                        raise ValueError("Payload traverses a link")
                target.parent.mkdir(parents=True, exist_ok=True)
                if member.isdir():
                    target.mkdir(exist_ok=True)
                elif member.isfile():
                    with source.extractfile(member) as src, target.open("xb") as dst:
                        shutil.copyfileobj(src, dst)
                    target.chmod(0o644 | (member.mode & 0o111))
                elif member.issym():
                    normalized = posixpath.normpath(str(relative.parent / member.linkname))
                    if (Path(member.linkname).is_absolute() or normalized == ".." or
                            normalized.startswith("../") or "\\" in member.linkname):
                        raise ValueError("Escaping payload link")
                    target.symlink_to(member.linkname)
                else:
                    raise ValueError("Unsupported payload entry type")
        files = inventory(payload)
        if not files or not any(name.startswith("lib/") for name in files):
            raise ValueError("Payload has no native library")
        if destination.exists() or destination.is_symlink():
            if destination.is_symlink() or inventory(destination) != files:
                raise ValueError("Existing Bundlex payload differs from frozen input")
        else:
            payload.rename(destination)
        return {"archive": str(archive.resolve()), "sha256": expected,
                "directory": str(destination.resolve()), "files": files}


if __name__ == "__main__":
    if len(sys.argv) != 4:
        raise SystemExit("Use stage_srtp_payload.py ARCHIVE EXPECTED_SHA256 NEW_BUNDLEX_DIRECTORY")
    print(json.dumps(stage(*sys.argv[1:]), sort_keys=True))

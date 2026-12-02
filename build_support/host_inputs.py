#!/usr/bin/env python3
"""Private qualification inputs. No runtime dependency or implicit provisioning.

Stage/input ownership is declared only in release_matrix.json. The release
runners select stages; this helper validates that selection and probes its union.
"""
from __future__ import annotations

import argparse
import base64
import contextlib
import ctypes
import ctypes.util
import fcntl
import hashlib
import hmac
import json
import os
from pathlib import Path, PurePosixPath
import platform
import posixpath
import re
import secrets
import shlex
import shutil
import signal
import socket
import stat
import struct
import subprocess
import sys
import tarfile
import tempfile
import time
import urllib.request
import urllib.parse

ROOT = Path(__file__).resolve().parent.parent
FAMILY = ("med_ex", "med_ex_opus", "med_ex_rtc", "mf_exam", "mf_handheld", "mf_preview")
PINS = {
    "opus": {
        "root": "opus-1.5.2", "version": "1.5.2",
        "sha256": "65c1d2f78b9f2fb20082c38cbe47c951ad5839345876e46941612ee87f9a7ce1",
        "override": "MED_EX_OPUS_TARBALL",
        "urls": ["https://downloads.xiph.org/releases/opus/opus-1.5.2.tar.gz",
                 "https://github.com/xiph/opus/releases/download/v1.5.2/opus-1.5.2.tar.gz"],
    },
    "coturn": {
        "root": "coturn-32d62f3be6180bd9e870e5d5bb4c047075b4627c", "version": "4.19.2",
        "sha256": "a1c895fc6fbf1a50c533437f8745de1ec145125233036a7e4391edbdc7d87022",
        "override": "MED_EX_COTURN_TARBALL",
        "urls": ["https://codeload.github.com/coturn/coturn/tar.gz/32d62f3be6180bd9e870e5d5bb4c047075b4627c"],
    },
    "libsrtp": {
        "root": "libsrtp-ee1a77c9f9dc02c42bda9901038c500c5efe4cfa", "version": "2.7.0",
        "sha256": "635cf337ddb9a774b5c7fa453c175f3e666bf436bd3767352c0f46676b659dda",
        "override": "MED_EX_LIBSRTP_TARBALL",
        "urls": ["https://codeload.github.com/cisco/libsrtp/tar.gz/ee1a77c9f9dc02c42bda9901038c500c5efe4cfa"],
    },
}
RELAY_STARTUP_SECONDS = 10
RELAY_TERM_SECONDS = 3
RELAY_KILL_SECONDS = 2
HAPI = "hapiproject/hapi@sha256:4771a178e764896c83881c1b3a52bd487e53d06e1acc3653ea0db0c6f6b2b8a1"


class InputError(RuntimeError):
    pass


def require(ok, message):
    if not ok:
        raise InputError(message)


def sha(path):
    with Path(path).open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def run(argv, *, cwd=None, env=None, timeout=30):
    process = subprocess.Popen(argv, cwd=cwd, env=env, stdout=subprocess.PIPE,
                               stderr=subprocess.PIPE, text=True, start_new_session=True)
    try:
        stdout, stderr = process.communicate(timeout=timeout)
    except BaseException:
        # Configure/make may have children. Retire this command's private group
        # before its staging directory is removed, including on SIGINT/SIGTERM.
        retire_process_group(process)
        raise
    require(process.returncode == 0, f"{Path(argv[0]).name} failed (exit {process.returncode})")
    return (stdout + stderr).strip()


def retire_process_group(process):
    try:
        os.killpg(process.pid, signal.SIGTERM)
    except ProcessLookupError:
        pass
    try:
        process.communicate(timeout=3)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        process.communicate(timeout=2)


def regular(path):
    path = Path(path)
    require(stat.S_ISREG(path.lstat().st_mode), f"Expected a regular file: {path}")
    return path


def executable(name):
    value = shutil.which(name)
    require(value is not None, f"Missing executable: {name}")
    path = Path(value).resolve(strict=True)
    regular(path)
    require(os.access(path, os.X_OK), f"Not executable: {path}")
    return str(path)


def binary_identity(path):
    path = Path(path).resolve(strict=True)
    return {"path": str(path), "sha256": sha(regular(path))}


def linked_identity(path):
    output = run([executable("ldd"), str(path)])
    require("not found" not in output, "A native shared library is unavailable")
    paths = sorted(set(re.findall(r"(?:=>\s+)?(/[\w./+:-]+)", output)))
    return [binary_identity(p) for p in paths if Path(p).is_file()]


def load_matrix(root=ROOT):
    matrix = json.loads((root / "build_support/release_matrix.json").read_text())
    packages = {p["name"]: p for p in matrix["packages"]}
    require(set(packages) == set(FAMILY) and len(matrix["packages"]) == 6,
            "Release matrix must contain exactly the six public packages")
    host = matrix["qualification_host"]
    require(host["schema_revision"] == 1 and set(host["packages"]) == set(FAMILY),
            "Invalid qualification-host declarations")
    for name, package in packages.items():
        require(package["requirement"] == "~> " + package["version"],
                f"Unbounded package requirement: {name}")
        require(set(package["dependencies"]) <= set(FAMILY), "Unknown dependency")
        require(set(host["packages"][name]) <= set(host["stages"]), "Unknown stage")
    require(set(host.get("runtime_inputs", {})) <= set(FAMILY), "Unknown runtime-input package")
    require(set(host.get("integrated_stages", [])) <= set(host["stages"]), "Unknown integrated stage")
    for stage in host["stages"].values():
        require(set(stage["inputs"]) <= set(host["inputs"]), "Unknown host input")
    for inputs in host.get("runtime_inputs", {}).values():
        require(set(inputs) <= set(host["inputs"]), "Unknown runtime host input")
    for contract in host["inputs"].values():
        require(set(contract.get("requires", [])) <= set(host["inputs"]), "Unknown prerequisite input")
    return matrix


def selection(matrix, repository, package=None, all_packages=False):
    require((package is not None) != bool(all_packages), "Select exactly one of --package and --all")
    require(repository in ("med_ex", "med_fabric"), "Unknown owning repository")
    catalog = {p["name"]: p for p in matrix["packages"]}
    owned = [n for n in FAMILY if catalog[n]["repository"] == repository]
    require(package is None or package in owned, f"Select a package owned by {repository}: {owned}")
    selected = list(FAMILY) if all_packages and repository == "med_fabric" else (owned if all_packages else [package])
    closure = set(selected)
    pending = list(selected)
    while pending:
        for dependency in catalog[pending.pop()]["dependencies"]:
            if dependency not in closure:
                closure.add(dependency)
                pending.append(dependency)
    host = matrix["qualification_host"]
    stages = list(dict.fromkeys(s for name in selected for s in host["packages"][name]))
    if all_packages and repository == "med_fabric":
        stages += host["integrated_stages"]
    inputs = list(dict.fromkeys(i for s in stages for i in host["stages"][s]["inputs"]))
    for name in FAMILY:
        if name in closure and name not in selected:
            inputs += [i for i in host["runtime_inputs"].get(name, []) if i not in inputs]
    # Dependency checks precede dependent probes and remain in the same report.
    ordered = []
    def add_input(value, stack=()):
        require(value not in stack, "Cyclic host-input declarations")
        for parent in host["inputs"][value].get("requires", []):
            add_input(parent, stack + (value,))
        if value not in ordered:
            ordered.append(value)
    for value in inputs:
        add_input(value)
    return {"repository": repository, "selection": {"all": bool(all_packages), "package": package},
            "selected_packages": selected, "expected_keys": sorted(closure),
            "stages": stages, "inputs": ordered,
            "packages": {n: catalog[n] for n in FAMILY if n in closure}}


def private_directory(path, roots=()):
    path = Path(os.path.abspath(path))
    require(not path.exists() and not path.is_symlink(), "Evidence directory must be new")
    require(path.parent.is_dir(), "Create the evidence parent directory first")
    for ancestor in (path.parent, *path.parents):
        require(not ancestor.is_symlink(), "Evidence path must not traverse symlinks")
    for root in roots:
        require(not path.is_relative_to(Path(root).resolve()), "Evidence must be outside participating checkouts")
    path.mkdir(mode=0o700)
    require(path.stat().st_uid == os.geteuid(), "Evidence directory is not owned by this user")
    return path


def cache_root():
    value = Path(os.environ.get("XDG_CACHE_HOME", str(Path.home() / ".cache")))
    require(value.is_absolute(), "XDG_CACHE_HOME must be absolute")
    value = value / "med-host-inputs"
    value.mkdir(mode=0o700, parents=True, exist_ok=True)
    require(all(not p.is_symlink() for p in (value, *value.parents)),
            "Input cache must not traverse symlinks")
    require(not value.is_symlink() and value.stat().st_uid == os.geteuid(), "Untrusted input cache")
    require(value.stat().st_mode & 0o077 == 0, "Input cache must be private (0700)")
    return value


def archive_path(name):
    pin = PINS[name]
    if pin["override"] in os.environ:
        path = Path(os.environ[pin["override"]])
        require(path.is_absolute(), f"{pin['override']} must be absolute")
        return regular(path)
    if name == "opus":
        return Path(os.environ.get("XDG_CACHE_HOME", str(Path.home() / ".cache"))) / "med_ex_opus/opus-1.5.2.tar.gz"
    return cache_root() / (pin["root"] + ".tar.gz")


def verified_archive(name, fetch=False):
    pin = PINS[name]
    path = archive_path(name)
    if path.exists() or path.is_symlink():
        require(sha(regular(path)) == pin["sha256"], f"{name} source checksum mismatch")
        return path
    require(fetch and pin["override"] not in os.environ, f"Missing verified {name} source; run prepare {name}")
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    require(not path.parent.is_symlink() and path.parent.stat().st_uid == os.geteuid(), "Untrusted archive cache")
    errors = []
    for url in pin["urls"]:
        tmp = None
        try:
            with tempfile.NamedTemporaryFile(dir=path.parent, prefix=".fetch-", delete=False) as target:
                tmp = Path(target.name)
                with urllib.request.urlopen(url, timeout=30) as source:
                    count = 0
                    while block := source.read(1024 * 1024):
                        count += len(block)
                        require(count <= 256 * 1024 * 1024, "Source archive exceeds download bound")
                        target.write(block)
            require(sha(tmp) == pin["sha256"], f"{name} source checksum mismatch")
            os.replace(tmp, path)
            return path
        except (OSError, InputError) as error:
            errors.append(type(error).__name__)
        finally:
            if tmp is not None:
                tmp.unlink(missing_ok=True)
    raise InputError(f"Unable to fetch verified {name}; supply {pin['override']} (" + ", ".join(errors) + ")")


def extract_source(archive, destination, name):
    pin = PINS[name]
    # Validate a private byte snapshot, including duplicate paths and link types.
    snapshot = destination / "source.tar.gz"
    shutil.copyfile(regular(archive), snapshot)
    require(sha(snapshot) == pin["sha256"], "Source changed before extraction")
    seen = set()
    with tarfile.open(snapshot, "r:gz") as source:
        for member in source:
            relative = PurePosixPath(member.name)
            require(not relative.is_absolute() and ".." not in relative.parts and
                    "\\" not in member.name and relative.parts and relative.parts[0] == pin["root"],
                    "Unsafe source archive path")
            require(member.name not in seen, "Duplicate source archive path")
            seen.add(member.name)
            if member.issym() and name == "coturn" and len(relative.parts) > 1 and relative.parts[1] in ("examples", "man"):
                continue
            require(member.isdir() or member.isfile(), "Source archive links/special files refused")
            target = destination.joinpath(*relative.parts)
            if member.isdir():
                target.mkdir(parents=True, exist_ok=True)
            else:
                target.parent.mkdir(parents=True, exist_ok=True)
                with source.extractfile(member) as src, target.open("xb") as dst:
                    shutil.copyfileobj(src, dst)
                target.chmod(0o755 if member.mode & 0o111 else 0o644)
                os.utime(target, (member.mtime, member.mtime))
    return destination / pin["root"]


def decoder_identity():
    override = os.environ.get("MED_EX_OPUS_DECODER")
    if override is not None:
        require(Path(override).is_absolute(), "MED_EX_OPUS_DECODER must be absolute")
        regular(Path(override).resolve(strict=True))
    name = override if override is not None else ctypes.util.find_library("opus")
    require(name, "No libopus decoder; prepare opus-decoder or install a libopus runtime")
    library = ctypes.CDLL(name)
    require(all(hasattr(library, symbol) for symbol in
                ("opus_get_version_string", "opus_decoder_create", "opus_decode", "opus_decoder_destroy")),
            "Selected libopus decoder lacks the required ABI")
    library.opus_get_version_string.restype = ctypes.c_char_p
    library.opus_decoder_create.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.POINTER(ctypes.c_int)]
    library.opus_decoder_create.restype = ctypes.c_void_p
    library.opus_decode.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_int,
                                    ctypes.c_void_p, ctypes.c_int, ctypes.c_int]
    library.opus_decoder_destroy.argtypes = [ctypes.c_void_p]
    error = ctypes.c_int()
    decoder = library.opus_decoder_create(48000, 1, ctypes.byref(error))
    require(decoder and error.value == 0, "libopus decoder creation failed")
    try:
        packet = ctypes.create_string_buffer(b"\xf8\xff\xfe")
        pcm = (ctypes.c_int16 * 960)()
        require(library.opus_decode(decoder, packet, 3, pcm, 960, 0) == 960,
                "libopus known silence packet decode failed")
    finally:
        library.opus_decoder_destroy(decoder)
    paths = [line.split()[-1] for line in Path("/proc/self/maps").read_text().splitlines()
             if "/" in line and "libopus" in line]
    resolved = Path(override).resolve() if override is not None else (Path(paths[0]) if paths else None)
    require(resolved is not None, "Cannot identify the loaded decoder object")
    return {**binary_identity(resolved), "version": library.opus_get_version_string().decode(),
            "known_decode_samples": 960}


def native_output_files(directory):
    """Inventory bytes, modes and link targets without following escaping links."""
    directory = Path(directory).resolve(strict=True)
    files = {}
    for path in sorted(directory.rglob("*")):
        relative = str(path.relative_to(directory))
        if relative == "build.json":
            continue
        info = path.lstat()
        if stat.S_ISLNK(info.st_mode):
            target = os.readlink(path)
            require(not Path(target).is_absolute() and path.resolve(strict=True).is_relative_to(directory),
                    "Native output link escapes its private prefix")
            require(path.is_file(), "Native output directory links refused")
            files[relative] = {"sha256": sha(path), "mode": stat.S_IMODE(info.st_mode), "link": target}
        elif stat.S_ISREG(info.st_mode):
            files[relative] = {"sha256": sha(path), "mode": stat.S_IMODE(info.st_mode)}
        else:
            require(stat.S_ISDIR(info.st_mode), "Native output special file refused")
    require(files, "Native build produced no output")
    return files


def prepare(name):
    source_name = "opus" if name == "opus-decoder" else name
    cache = cache_root()
    with (cache / (source_name + ".lock")).open("a+b") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        archive = verified_archive(source_name, fetch=True)
        if name == "opus":
            return {"MED_EX_OPUS_TARBALL": str(archive)}
        cc = executable(os.environ.get("CC", "cc"))
        pkg = executable("pkg-config")
        modules = {"coturn": ["openssl", "libevent_core", "libevent_extra", "libevent_pthreads", "libevent_openssl"],
                   "libsrtp": ["openssl"], "opus-decoder": []}[name]
        libraries = {m: {"version": run([pkg, "--modversion", m]),
                         "flags": run([pkg, "--cflags", "--libs", m])} for m in modules}
        recipe = {"schema_revision": 1, "source": PINS[source_name]["sha256"],
                  "recipe_sha256": sha(Path(__file__)), "target": run([cc, "-dumpmachine"]),
                  "compiler": binary_identity(cc), "compiler_version": run([cc, "--version"]),
                  "build_tools": {tool: binary_identity(executable(os.environ.get(variable, tool)))
                                  for variable, tool in (("MAKE", "make"), ("AR", "ar"), ("RANLIB", "ranlib"))},
                  "pkg_config": binary_identity(pkg),
                  "libraries": libraries, "compiler_libraries": linked_identity(cc),
                  "options": {v: os.environ.get(v, "") for v in ("CFLAGS", "CPPFLAGS", "LDFLAGS", "AR", "PKG_CONFIG_PATH")}}
        # Hash linked development inputs, not merely their pkg-config labels.
        recipe["library_objects"] = development_libraries(modules)
        key = hashlib.sha256(json.dumps(recipe, sort_keys=True).encode()).hexdigest()
        final = cache / f"{name}-{key}"
        receipt = final / "build.json"
        require(not final.is_symlink(), "Cached native prefix must not be a symlink")
        if final.exists():
            require(final.is_dir() and final.stat().st_uid == os.geteuid(), "Untrusted cached native prefix")
            old = json.loads(regular(receipt).read_text())
            require(old["input"] == recipe, "Cached native input identity differs")
            require(old["files"] == native_output_files(final), "Cached native output changed")
        else:
            with tempfile.TemporaryDirectory(dir=cache, prefix=".prepare-") as tmp:
                staging = Path(tmp)
                src = extract_source(archive, staging, source_name)
                env = dict(os.environ, CC=cc,
                           AR=recipe["build_tools"]["ar"]["path"],
                           RANLIB=recipe["build_tools"]["ranlib"]["path"])
                make = recipe["build_tools"]["make"]["path"]
                destdir = staging / "dest"
                output = destdir / str(final).lstrip("/")
                if name == "coturn":
                    disabled = ["TURN_NO_MYSQL", "TURN_NO_PQ", "TURN_NO_SQLITE", "TURN_NO_HIREDIS",
                                "TURN_NO_MONGO", "TURN_NO_SYSTEMD", "TURN_NO_PROMETHEUS"]
                    configure = (src / "configure").read_text()
                    require(all(v in configure for v in disabled), "Pinned configure does not expose the required disable settings")
                    env.update({v: "1" for v in disabled})
                    run(["./configure", f"--prefix={final}"], cwd=src, env=env, timeout=180)
                    run([make, "bin/turnserver"], cwd=src, env=env, timeout=900)
                    (output / "bin").mkdir(parents=True)
                    shutil.copy2(src / "bin/turnserver", output / "bin/turnserver")
                    shutil.copy2(src / "Makefile", output / "compile-settings.txt")
                else:
                    flags = ["--enable-openssl"] if name == "libsrtp" else ["--enable-shared", "--disable-static", "--disable-doc", "--disable-extra-programs"]
                    env["CFLAGS"] = (env.get("CFLAGS", "") + " -fPIC").strip()
                    run(["./configure", f"--prefix={final}", *flags], cwd=src, env=env, timeout=180)
                    targets = ["shared_library"] if name == "libsrtp" else []
                    run([make, *targets], cwd=src, env=env, timeout=900)
                    run([make, f"DESTDIR={destdir}", "install"], cwd=src, env=env, timeout=180)
                files = native_output_files(output)
                if name == "coturn":
                    turn_version(str(output / "bin/turnserver"))
                    linked_identity(output / "bin/turnserver")
                if name == "libsrtp":
                    metadata = next(output.rglob("libsrtp2.pc"), None)
                    require(metadata is not None and re.search(r"(?m)^Version:\s*2\.7\.0\s*$", metadata.read_text()),
                            "Built libSRTP pkg-config version differs")
                (output / "build.json").write_text(json.dumps({"input": recipe, "files": files}, indent=2) + "\n")
                os.rename(output, final)
        if name == "coturn":
            path = final / "bin/turnserver"
            turn_version(str(path))
            linked_identity(path)
            return {"--turnserver": str(path)}
        if name == "libsrtp":
            pc = next(final.rglob("libsrtp2.pc"), None)
            require(pc is not None, "Missing libsrtp2.pc")
            return {"PKG_CONFIG_PATH": str(pc.parent), "LD_LIBRARY_PATH": str(pc.parent.parent),
                    "MED_EX_LIBSRTP_PREFIX": str(final)}
        library = next((final / "lib").glob("libopus.so.*"), None)
        require(library is not None, "Shared decoder output missing")
        return {"MED_EX_OPUS_DECODER": str(library.resolve())}


def development_libraries(modules):
    paths = []
    for module in modules:
        directory = run(["pkg-config", "--variable=libdir", module])
        names = shlex.split(run(["pkg-config", "--libs-only-l", module]))
        for flag in names:
            if flag.startswith("-l") and directory:
                paths += [p.resolve() for p in Path(directory).glob("lib" + flag[2:] + ".so*") if p.is_file()]
    return [binary_identity(p) for p in sorted(set(paths))]


def turnserver_path(override=None):
    if override is not None:
        require(Path(override).is_absolute(), "--turnserver must be absolute")
        require(Path(override).is_file() and os.access(override, os.X_OK), "Invalid explicit --turnserver")
        return str(Path(override).resolve())
    return executable("turnserver") if shutil.which("turnserver") else executable("/usr/sbin/turnserver")


def socket_owned(pid, port, protocol=None):
    inodes = set()
    tables = (protocol, protocol + "6") if protocol else ("udp", "udp6", "tcp", "tcp6")
    for table in tables:
        for line in Path(f"/proc/net/{table}").read_text().splitlines()[1:]:
            row = line.split()
            if int(row[1].split(":")[1], 16) == port:
                inodes.add(row[9])
    try:
        descriptors = list(Path(f"/proc/{pid}/fd").iterdir())
    except FileNotFoundError:
        return False
    for fd in descriptors:
        try:
            match = re.fullmatch(r"socket:\[(\d+)\]", os.readlink(fd))
            if match and match[1] in inodes:
                return True
        except FileNotFoundError:
            continue
    return False


def turn_version(path):
    text = run([path, "--version"])
    require(re.search(r"(?<![\d.])4\.19\.2(?![\d.])", text), "Coturn 4.19.2 is required")
    return text


@contextlib.contextmanager
def relay(path, mode="static"):
    turn_version(path)
    require(mode in ("static", "rest"), "Unknown relay authentication mode")
    with tempfile.TemporaryDirectory(prefix="med-relay-") as temp:
        directory = Path(temp)
        directory.chmod(0o700)
        child = None
        port = None
        ready = False
        with (directory / "relay.log").open("wb") as log:
            # The finally covers *all* setup, including readiness exceptions,
            # interruption before yield and a child that never binds a socket.
            try:
                startup_deadline = time.monotonic() + RELAY_STARTUP_SECONDS
                for _ in range(4):
                    if time.monotonic() >= startup_deadline:
                        break
                    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
                        sock.bind(("127.0.0.1", 0))
                        port = sock.getsockname()[1]
                    secret = secrets.token_hex(24)
                    username = "qualification"
                    credential = secret
                    config = ["no-tls", "no-cli", "listening-ip=127.0.0.1", "relay-ip=127.0.0.1",
                              f"listening-port={port}", "min-port=49152", "max-port=65535", "fingerprint",
                              "allow-loopback-peers", "realm=release-qualification", "no-stdout-log",
                              f"pidfile={directory / 'relay.pid'}", f"log-file={directory / 'private.log'}"]
                    if mode == "rest":
                        config += ["use-auth-secret", f"static-auth-secret={secret}"]
                        username = f"{int(time.time()) + 3600}:qualification"
                        credential = base64.b64encode(hmac.new(secret.encode(), username.encode(), hashlib.sha1).digest()).decode()
                    else:
                        config += ["lt-cred-mech", f"user={username}:{credential}"]
                    conf = directory / "turn.conf"
                    conf.write_text("\n".join(config) + "\n")
                    conf.chmod(0o600)
                    child = subprocess.Popen([path, "-c", str(conf)], stdout=log, stderr=log)
                    while time.monotonic() < startup_deadline and child.poll() is None:
                        transaction = secrets.token_bytes(12)
                        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as probe:
                            probe.settimeout(0.1)
                            probe.sendto(struct.pack("!HHI", 1, 0, 0x2112A442) + transaction, ("127.0.0.1", port))
                            try:
                                reply, address = probe.recvfrom(1024)
                                ready = (address == ("127.0.0.1", port) and len(reply) >= 20 and
                                         reply[:2] == b"\x01\x01" and
                                         int.from_bytes(reply[2:4], "big") == len(reply) - 20 and
                                         (len(reply) - 20) % 4 == 0 and
                                         reply[4:8] == b"\x21\x12\xa4\x42" and
                                         reply[8:20] == transaction and socket_owned(child.pid, port, "udp"))
                            except TimeoutError:
                                pass
                        if ready:
                            break
                    if ready:
                        break
                    graceful = stop_child(child)
                    child = None
                    require(graceful, "Coturn required forced termination during readiness")
                require(ready and child is not None, "Owned Coturn never passed STUN readiness")
                yield {"MED_EX_RTC_TURN_URL": f"turn:127.0.0.1:{port}?transport=udp",
                       "MED_EX_RTC_TURN_USERNAME": username, "MED_EX_RTC_TURN_CREDENTIAL": credential,
                       "MF_QUALIFICATION_TURN_SECRET": secret if mode == "rest" else ""}
            finally:
                if child is not None:
                    graceful = stop_child(child)
                    require(not socket_owned(child.pid, port), "Owned relay socket remains after child exit")
                    require(graceful, "Coturn required forced termination; graceful-stop probe failed")


def stop_child(child):
    if child.poll() is not None:
        child.wait()
        return True
    child.terminate()
    try:
        child.wait(timeout=RELAY_TERM_SECONDS)
        return True
    except subprocess.TimeoutExpired:
        child.kill()
        child.wait(timeout=RELAY_KILL_SECONDS)
        return False


def compile_probe(module, source):
    flags = shlex.split(run([executable("pkg-config"), "--cflags", "--libs", module]))
    with tempfile.TemporaryDirectory(prefix="med-link-") as directory:
        src = Path(directory) / "probe.c"
        out = Path(directory) / "probe"
        src.write_text(source)
        run([executable(os.environ.get("CC", "cc")), str(src), "-o", str(out), *flags])
        result = run([str(out)])
        return {"version": run(["pkg-config", "--modversion", module]), "loaded": linked_identity(out), "probe": result}


def srtp_prebuilt_identity():
    """Inspect a frozen input only. Bundlex checks its actual target in its lane."""
    value = os.environ.get("MED_EX_SRTP_PREBUILT_EXPECTATIONS")
    require(value is not None and Path(value).is_absolute(),
            "Missing absolute MED_EX_SRTP_PREBUILT_EXPECTATIONS for the default SRTP route")
    proof_path = regular(value)
    require(1 <= proof_path.stat().st_size <= 65_536, "Invalid SRTP proof size")
    proof = json.loads(proof_path.read_text())
    require(isinstance(proof, dict) and
            set(proof) == {"schema", "version", "target", "url", "archive", "sha256"} and
            proof["schema"] == "medex.srtp_payload.v1" and proof["version"] == "2.7.0",
            "SRTP frozen proof schema/version mismatch")
    target = proof["target"]
    require(isinstance(target, dict) and set(target) == {"architecture", "vendor", "os", "abi"} and
            all(isinstance(v, str) and re.fullmatch(r"[A-Za-z0-9_.-]{1,80}", v) for v in target.values()),
            "Invalid SRTP frozen target fields")
    require(isinstance(proof["url"], str) and len(proof["url"]) <= 4096, "Invalid SRTP URL")
    url = urllib.parse.urlsplit(proof["url"])
    require(url.scheme == "https" and url.hostname and url.username is None and
            url.password is None and not url.fragment and not url.query,
            "SRTP frozen URL must be public HTTPS without credentials")
    require(isinstance(proof["archive"], str) and proof["archive"] and
            isinstance(proof["sha256"], str) and re.fullmatch(r"[0-9a-f]{64}", proof["sha256"]),
            "Invalid SRTP archive identity")
    archive = regular(proof_path.parent / proof["archive"])
    require(sha(archive) == proof["sha256"], "SRTP frozen payload checksum mismatch")
    entries = {}
    prefix = None
    total = 0
    # Validate the same root-stripped input constraints as stage_srtp_payload.py
    # without extracting files or touching a Bundlex cache during preflight.
    with tarfile.open(archive, "r:*") as source:
        for member in source:
            name = PurePosixPath(member.name)
            require(name.parts and not name.is_absolute() and ".." not in name.parts and
                    "\\" not in member.name and "\0" not in member.name, "Unsafe SRTP payload path")
            prefix = prefix or name.parts[0]
            require(name.parts[0] == prefix, "SRTP payload requires one top-level directory")
            if len(name.parts) == 1:
                require(member.isdir(), "SRTP payload root must be a directory")
                continue
            relative = PurePosixPath(*name.parts[1:])
            require(str(relative) not in entries, "Duplicate SRTP payload path")
            if member.isdir():
                entries[str(relative)] = ("directory", None)
            elif member.isfile():
                entries[str(relative)] = ("file", None)
                total += member.size
            elif member.issym():
                resolved = posixpath.normpath(str(relative.parent / member.linkname))
                require(not PurePosixPath(member.linkname).is_absolute() and resolved != ".." and
                        not resolved.startswith("../") and "\\" not in member.linkname,
                        "Escaping SRTP payload link")
                entries[str(relative)] = ("link", resolved)
            else:
                raise InputError("Unsupported SRTP payload entry type")
            require(len(entries) <= 10_000 and total <= 256 * 1024**2, "SRTP payload exceeds input bound")
    for name, (kind, target_name) in entries.items():
        for parent in PurePosixPath(name).parents:
            require(entries.get(str(parent), ("directory", None))[0] == "directory",
                    "SRTP payload traverses a non-directory")
        seen = {name}
        while kind == "link":
            require(target_name in entries and target_name not in seen, "Dangling/cyclic SRTP payload link")
            seen.add(target_name)
            kind, target_name = entries[target_name]
        require(kind != "directory" or entries[name][0] != "link", "SRTP directory links refused")
    require(any(name.startswith("lib/") and kind in ("file", "link")
                for name, (kind, _) in entries.items()), "SRTP payload has no native library")
    return {"proof": binary_identity(proof_path), "archive": binary_identity(archive),
            "declared_target": proof["target"], "url": proof["url"], "version": "2.7.0",
            "archive_entries": len(entries), "uncompressed_bytes": total,
            "actual_bundlex_target_verified": False, "qualification_receipt": False}


def existing_enospc_fixture(value):
    """Verify the supplied dedicated fixture without obtaining mount authority."""
    path = Path(value)
    require(path.is_absolute() and path == path.resolve(), "ENOSPC root must be an absolute canonical path")
    for ancestor in (path, *path.parents):
        require(not ancestor.is_symlink(), "ENOSPC root must not traverse symlinks")
    root_stat = path.lstat()
    require(stat.S_ISDIR(root_stat.st_mode) and root_stat.st_uid == os.geteuid() and
            root_stat.st_mode & 0o022 == 0 and os.access(path, os.W_OK), "ENOSPC root must be an owned writable directory")
    marker_path = path / ".med-ex-enospc-fixture.json"
    marker_stat = regular(marker_path).stat()
    require(marker_stat.st_uid == os.geteuid() and marker_stat.st_mode & 0o022 == 0 and
            1 <= marker_stat.st_size <= 4096,
            "Untrusted ENOSPC marker")
    marker = json.loads(marker_path.read_text())
    require(isinstance(marker, dict) and set(marker) == {"schema", "mount", "source", "max_fill_bytes"},
            "Invalid ENOSPC marker fields")
    require(marker["schema"] == "medex.enospc_fixture.v2" and marker["mount"] == str(path) and
            isinstance(marker["source"], str) and re.fullmatch(r"/dev/loop[0-9]+", marker["source"]) and
            type(marker["max_fill_bytes"]) is int and 1_048_576 <= marker["max_fill_bytes"] <= 1_073_741_824,
            "Invalid ENOSPC fixture identity or fill bound")
    actual = json.loads(run([executable("findmnt"), "--json", "--target", str(path), "--output", "FSTYPE,SOURCE,TARGET"]))
    require(actual.get("filesystems") == [{"fstype": "ext4", "source": marker["source"], "target": str(path)}],
            "ENOSPC root is not the exact marked ext4 loop mount")
    require(run([executable("stat"), "--file-system", "--format=%S", str(path)]) == "4096",
            "ENOSPC fixture requires 4096-byte filesystem blocks")
    require(set(p.name for p in path.iterdir()) <= {marker_path.name, "lost+found"},
            "ENOSPC fixture is not empty; refuse to fill unrelated data")
    return {"path": str(path), "source": marker["source"], "marker_sha256": sha(marker_path),
            "existing_fixture_verified": True, "owned_mount_lifecycle": False}


def probe_input(name, args, evidence):
    root = Path(args.root).resolve()
    if name == "linux":
        require(sys.platform == "linux" and Path("/proc/self/status").is_file(), "Linux /proc required")
        require(os.geteuid() != 0, "Use an ordinary user for qualification (PostgreSQL refuses root)")
        return {"version": platform.release()}
    if name == "tools":
        names = ["git", "bash", "python3", "jq", "curl", "openssl", "flock", "setsid", "timeout", "findmnt", "sha256sum", "tar", "gzip", "realpath"]
        missing = [n for n in names if not shutil.which(n)]
        require(not missing, "Missing tools: " + ", ".join(missing))
        return {"executables": {n: {**binary_identity(executable(n)), "version": run([n, "--version"])[:240]} for n in names if n != "openssl"},
                "openssl": run(["openssl", "version"])}
    if name == "beam":
        pins = dict(line.split() for line in (root / ".tool-versions").read_text().splitlines() if line.strip())
        missing = [n for n in ("erl", "elixir", "mix") if not shutil.which(n)]
        require(not missing, "Missing BEAM tools: " + ", ".join(missing))
        text = run(["elixir", "--version"])
        version, otp = pins["elixir"].split("-otp-")
        require(f"Elixir {version} (compiled with Erlang/OTP {otp})" in text, "Elixir pin mismatch")
        actual = run(["erl", "-noshell", "-eval", '{ok,V}=file:read_file(filename:join([code:root_dir(),"releases",erlang:system_info(otp_release),"OTP_VERSION"])),io:put_chars(V),halt().'])
        require(actual == pins["erlang"], "OTP pin mismatch")
        return {"elixir": text, "otp": actual, "executables": {n: binary_identity(executable(n)) for n in ("erl", "elixir", "mix")}}
    if name == "hex-rebar":
        mix_home = Path(os.environ.get("MIX_HOME", str(Path.home() / ".mix")))
        archives = list((mix_home / "archives").glob("hex-*"))
        require(archives, "Missing installed Hex archive")
        candidates = ([Path(os.environ["MIX_REBAR3"])] if os.environ.get("MIX_REBAR3") else
                      [mix_home / "rebar3", *mix_home.glob("elixir/*/rebar3")])
        rebar = next((p for p in candidates if p.is_file() and os.access(p, os.X_OK)), None)
        require(rebar is not None, "Missing installed Rebar3")
        return {"hex": sorted(p.name for p in archives), "rebar": {**binary_identity(rebar),
                "version": run([str(rebar), "version"])}}
    if name == "node":
        pins = dict(line.split() for line in (root / ".tool-versions").read_text().splitlines() if line.strip())
        actual = run([executable("node"), "--version"])
        require(actual == "v" + pins["nodejs"], "Node pin mismatch")
        return {**binary_identity(executable("node")), "version": actual, "npm": run([executable("npm"), "--version"])}
    if name == "ca":
        path = os.environ.get("SSL_CERT_FILE") or "/etc/ssl/certs/ca-certificates.crt"
        require(Path(path).is_file() and Path(path).stat().st_size > 0, "Missing CA bundle")
        return binary_identity(path)
    if name == "build":
        names = [os.environ.get("CC", "cc"), "make", "ar", "pkg-config", "tar", "gzip"]
        for tool in names:
            executable(tool)
        with tempfile.TemporaryDirectory(prefix="med-cc-") as directory:
            src = Path(directory) / "a.c"; exe = Path(directory) / "a"
            src.write_text("int main(void) { return 0; }\n")
            run([names[0], str(src), "-o", str(exe)])
            run([str(exe)])
        return {"compiler": binary_identity(executable(names[0])), "version": run([names[0], "--version"]), "target": run([names[0], "-dumpmachine"])}
    if name == "openssl":
        result = compile_probe("openssl", '#include <openssl/crypto.h>\n#include <stdio.h>\nint main(void){puts(OpenSSL_version(0));return OPENSSL_VERSION_MAJOR == 3 ? 0 : 1;}\n')
        require(result["version"].startswith("3."), "OpenSSL 3 required")
        return result
    if name == "srtp":
        prebuilt = srtp_prebuilt_identity()
        result = compile_probe("libsrtp2", '#include <srtp2/srtp.h>\n#include <stdio.h>\nint main(void){puts(srtp_get_version_string());return srtp_init() == srtp_err_status_ok ? 0 : 1;}\n')
        require(result["version"] == "2.7.0" and
                re.search(r"(?<![\d.])2\.7\.0(?![\d.])", result["probe"]),
                "libSRTP version mismatch (expected pkg-config and loaded 2.7.0)")
        return {"private_source_route": result, "default_prebuilt_input": prebuilt,
                "required_modes": ["private-source", "default-installed"]}
    if name == "opus-source":
        path = verified_archive("opus")
        pin = root / ("extensions/med_ex_opus/c_src/vendor/SHA256SUMS" if (root / "extensions").exists() else "build_support/opus-SHA256SUMS")
        require(PINS["opus"]["sha256"] in pin.read_text(), "Opus vendor pin mismatch")
        return binary_identity(path)
    if name == "opus-decoder":
        return decoder_identity()
    if name == "turnserver":
        path = turnserver_path(args.turnserver)
        with relay(path):
            pass
        return {**binary_identity(path), "version": "4.19.2", "linked": linked_identity(path), "owned_stun_and_stop": True}
    if name == "postgres":
        value = os.environ.get("MED_FABRIC_PG_BINDIR")
        directory = Path(value or run([executable("pg_config"), "--bindir"]))
        require(directory.is_absolute(), "PostgreSQL bindir must be absolute")
        identities = {}
        for tool in ("initdb", "pg_ctl", "postgres", "createdb", "psql"):
            path = directory / tool
            text = run([str(path), "--version"])
            require(re.search(r"\(PostgreSQL\) 18\.", text), "PostgreSQL 18 required in one bindir")
            identities[tool] = {**binary_identity(path), "version": text}
        return {"bindir": str(directory), "executables": identities}
    if name == "docker-hapi":
        docker = executable("docker")
        endpoint = os.environ.get("DOCKER_HOST") or run([docker, "context", "inspect", "--format", "{{.Endpoints.docker.Host}}"])
        require(endpoint.startswith("unix://"), "Release Docker must use a local Unix socket")
        return {"version": run([docker, "version", "--format", "{{.Server.Version}}"]),
                "image": HAPI, "image_id": run([docker, "image", "inspect", HAPI, "--format", "{{.Id}}"])}
    if name == "browser":
        script = 'const {chromium}=require("playwright"); const fs=require("fs"); if(require("playwright/package.json").version!=="1.65.1")throw Error("Playwright pin mismatch"); (async()=>{let b=await chromium.launch();console.log(JSON.stringify({path:chromium.executablePath(),version:await b.version()}));await b.close()})().catch(()=>process.exit(2));'
        data = json.loads(run(["node", "-e", script], cwd=root / "ops"))
        return {**data, "sha256": sha(data["path"]), "lock_sha256": sha(root / "ops/package-lock.json")}
    if name == "storage":
        for tool in ("flock", "du", "stat"):
            text = run([executable(tool), "--version"])
            require("util-linux" in text if tool == "flock" else "GNU" in text, "Required GNU/util-linux capability missing")
        with tempfile.TemporaryDirectory(prefix="med-root-") as directory:
            run(["flock", "--no-fork", str(Path(directory) / "lock"), "sh", "-c", "true"])
            run(["du", "-sk", "--", directory]); run(["stat", "-f", "-c", "%a %S", directory])
        return {"flock_no_fork": True, "gnu_du_stat": True}
    if name == "loop":
        if getattr(args, "enospc_root", None) is not None:
            return existing_enospc_fixture(args.enospc_root)
        helper = root / ("qualification/with_enospc_fixture.sh" if (root / "qualification").exists() else "ops/with_enospc_fixture.sh")
        run(["bash", str(helper), str(evidence), "true"], timeout=60)
        return {"fixture_sha256": sha(helper), "owned_mount_lifecycle": True}
    if name == "soak":
        require(args.volume, "Pass --volume for integrated soak qualification")
        path = Path(args.volume)
        require(path.is_absolute() and path.is_dir() and not path.is_symlink() and path.stat().st_uid == os.geteuid() and os.access(path, os.W_OK), "Use an owned writable volume")
        require(run(["findmnt", "-T", str(path), "-no", "FSTYPE"]) == "ext4", "Soak requires ext4")
        space = os.statvfs(path)
        require(space.f_bavail * space.f_frsize >= 2 * 1024**3 and space.f_favail >= 10000, "Insufficient soak blocks/inodes")
        return {"path": str(path), "available_bytes": space.f_bavail * space.f_frsize, "available_inodes": space.f_favail}
    if name == "weld":
        lock = root / "tools/maintainer/mix.lock"
        require('"0.20.3"' in lock.read_text(), "Weld lock pin differs")
        maintainer = root / "tools/maintainer"
        run(["mix", "weld", "help", "prepare"], cwd=maintainer)
        version = run(["mix", "run", "--no-start", "-e",
                       'IO.write(Application.spec(:weld, :vsn))'], cwd=maintainer)
        require(version == "0.20.3", "Loaded Weld version differs")
        return {"lock_sha256": sha(lock), "version": version}
    raise InputError("Undeclared probe: " + name)


def preflight(args):
    root = Path(args.root).resolve()
    matrix = load_matrix(root)
    plan = selection(matrix, args.repo, args.package, args.all)
    roots = [root]
    if args.all and args.repo == "med_fabric":
        roots.append(root.parent / "med_ex")
    evidence = private_directory(args.evidence, roots)
    (evidence / "release-plan.json").write_text(json.dumps(plan, indent=2) + "\n")
    checks = []
    statuses = {}
    for name in plan["inputs"]:
        contract = matrix["qualification_host"]["inputs"][name]
        row = {"id": name, "stages": [s for s in plan["stages"] if name in matrix["qualification_host"]["stages"][s]["inputs"]],
               "expected": contract["expected"], "remediation": contract["remediation"]}
        failed = [p for p in contract.get("requires", []) if statuses[p] != "ready"]
        if failed:
            row.update(status="blocked", diagnostic="Required input not ready: " + ", ".join(failed))
        else:
            try:
                row.update(status="ready", measured=probe_input(name, args, evidence))
            except (InputError, OSError, ValueError, tarfile.TarError, subprocess.SubprocessError) as error:
                message = str(error)
                row.update(status="mismatch" if "mismatch" in message else "missing" if "Missing" in message or isinstance(error, FileNotFoundError) else "failed",
                           diagnostic=message[:600])
        checks.append(row)
        statuses[name] = row["status"]
        print(f"{name:16} {row['status']:9} {row.get('diagnostic', contract['expected'])}")
        if row["status"] != "ready":
            print("  Remedy: " + row["remediation"])
    ready = all(r["status"] == "ready" for r in checks)
    try:
        commit = run(["git", "-C", str(root), "rev-parse", "HEAD"])
    except (OSError, InputError):
        commit = None
    report = {"schema_revision": 1, "repository": args.repo, "commit": commit,
              "selection": plan["selection"], "expected_keys": plan["expected_keys"],
              "stages": plan["stages"], "host": {"os": platform.platform(), "arch": platform.machine()},
              "status": "ready" if ready else "unmet_prerequisites", "checks": checks,
              "matrix_sha256": sha(root / "build_support/release_matrix.json"),
              "qualification_receipt": False}
    (evidence / "host-preflight.json").write_text(json.dumps(report, indent=2) + "\n")
    return 0 if ready else 2


def main(argv=None):
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    prep = commands.add_parser("prepare"); prep.add_argument("input", choices=("coturn", "opus", "opus-decoder", "libsrtp"))
    for verb in ("preflight", "plan"):
        cmd = commands.add_parser(verb)
        cmd.add_argument("--root", default=str(ROOT)); cmd.add_argument("--repo", choices=("med_ex", "med_fabric"), required=True)
        choose = cmd.add_mutually_exclusive_group(required=True)
        choose.add_argument("--package"); choose.add_argument("--all", action="store_true")
        if verb == "preflight":
            cmd.add_argument("--evidence", required=True); cmd.add_argument("--turnserver")
            cmd.add_argument("--volume"); cmd.add_argument("--enospc-root")
    turn = commands.add_parser("relay"); turn.add_argument("--turnserver"); turn.add_argument("--mode", choices=("static", "rest"), default="static")
    turn.add_argument("argv", nargs=argparse.REMAINDER)
    args = parser.parse_args(argv)

    def interrupted(_number, _frame):
        raise KeyboardInterrupt

    prior = {number: signal.signal(number, interrupted) for number in (signal.SIGTERM, signal.SIGINT)}
    try:
        if args.command == "prepare":
            for key, value in prepare(args.input).items():
                print(f"{key} {shlex.quote(value)}" if key.startswith("--") else f"export {key}={shlex.quote(value)}")
            return 0
        if args.command == "plan":
            print(json.dumps(selection(load_matrix(Path(args.root)), args.repo, args.package, args.all), indent=2))
            return 0
        if args.command == "preflight":
            return preflight(args)
        command = args.argv[1:] if args.argv[:1] == ["--"] else args.argv
        with relay(turnserver_path(args.turnserver), args.mode) as env:
            if command:
                process = subprocess.Popen(command, env={**os.environ, **env}, start_new_session=True)
                try:
                    return process.wait()
                finally:
                    if process.poll() is None:
                        retire_process_group(process)
            return 0
    except KeyboardInterrupt:
        return 130
    except (InputError, OSError, ValueError, tarfile.TarError, subprocess.SubprocessError) as error:
        print("Host input error: " + str(error), file=sys.stderr)
        return 2
    finally:
        for number, handler in prior.items():
            signal.signal(number, handler)


if __name__ == "__main__":
    raise SystemExit(main())

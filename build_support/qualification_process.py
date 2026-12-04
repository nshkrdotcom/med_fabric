#!/usr/bin/env python3
"""One bounded command lifetime; owner EOF cancels all adopted descendants."""
import ctypes
import errno
import fcntl
import json
import stat
import os
from pathlib import Path
import selectors
import signal
import subprocess
import sys
import time


def descendants():
    # Linux containers may omit task/children while still exposing process
    # ancestry. Enumerate PPid metadata in that case; never treat an unreadable
    # child inventory as an empty, successfully cleaned process family.
    by_parent = {}
    info = {}
    for entry in Path("/proc").iterdir():
        if not entry.name.isdecimal():
            continue
        try:
            fields = dict(line.split(":", 1) for line in (entry / "status").read_text().splitlines()
                          if ":" in line)
            parent, pid = int(fields["PPid"]), int(fields["Pid"])
            state = fields.get("State", "").strip()[:1]
        except (FileNotFoundError, ProcessLookupError):
            continue
        by_parent.setdefault(parent, set()).add(pid)
        info[pid] = (parent, state)
    found, pending = {}, [os.getpid()]
    while pending:
        for pid in by_parent.get(pending.pop(), ()):
            if pid not in found:
                found[pid] = info[pid]
                pending.append(pid)
    return found


def children():
    return set(descendants())


def reap_adopted_zombies(budget=0.5):
    until = time.monotonic() + budget
    while True:
        reap()
        found = descendants()
        direct_zombies = {
            pid for pid, (ppid, state) in found.items()
            if ppid == os.getpid() and state == "Z"
        }
        if not direct_zombies or time.monotonic() >= until:
            return set(found)
        time.sleep(0.005)


def reap():
    while True:
        try:
            if os.waitpid(-1, os.WNOHANG)[0] == 0:
                return
        except ChildProcessError:
            return


def stop_tree(child, grace=3.0):
    # Adopted children remain observable even if the original session leader
    # exited. PID ownership comes from /proc ancestry, never guessed patterns.
    for sig, budget in ((signal.SIGTERM, grace), (signal.SIGKILL, 3.0)):
        try:
            os.killpg(child.pid, sig)
        except ProcessLookupError:
            pass
        for pid in children():
            try:
                os.kill(pid, sig)
            except ProcessLookupError:
                pass
        until = time.monotonic() + budget
        while children() and time.monotonic() < until:
            reap()
            time.sleep(0.02)
        reap()
        if not children():
            return True
    return not children()


def acquire_lock(path):
    if not path:
        return None
    descriptor = os.open(path, os.O_RDWR | os.O_CREAT | os.O_CLOEXEC | os.O_NOFOLLOW, 0o600)
    info = os.fstat(descriptor)
    if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid():
        os.close(descriptor)
        raise RuntimeError("Shared qualification lock is not an owned regular file")
    try:
        fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
        claim = Path(path + ".claim")
        if claim.exists() or claim.is_symlink():
            raise RuntimeError("Previous cleanup is unknown; retained host resource claim: " + str(claim))
        with claim.open("x") as record:
            json.dump({"schema":"medex.host_claim.v1","pid":os.getpid(),
                       "status":"incomplete","created_ns":time.time_ns()},record)
            record.flush(); os.fsync(record.fileno())
        return descriptor, claim
    except Exception:
        os.close(descriptor)
        raise


def run(seconds, argv, pidfile=None, logfile=None, lockfile=None):
    if sys.platform != "linux":
        raise RuntimeError("Qualification process custody requires Linux /proc")
    if ctypes.CDLL(None, use_errno=True).prctl(36, 1, 0, 0, 0) != 0:
        raise OSError(ctypes.get_errno(), "Cannot become child subreaper")
    resource = acquire_lock(lockfile)
    clean = False
    pipe = os.pipe2(os.O_NONBLOCK | os.O_CLOEXEC)
    old_wakeup = signal.set_wakeup_fd(pipe[1])
    interrupted = []
    old_handlers = {}
    for sig in (signal.SIGCHLD, signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        old_handlers[sig] = signal.signal(sig, lambda number, _frame:
            interrupted.append(number) if number != signal.SIGCHLD else None)
    selector = selectors.DefaultSelector()
    selector.register(pipe[0], selectors.EVENT_READ)
    try:
        selector.register(0, selectors.EVENT_READ)
    except PermissionError:
        # A regular input file is not a live owner channel. Fail closed.
        raise RuntimeError("Qualification command needs a live owner pipe")
    child = None
    output = open(logfile, "xb", buffering=0) if logfile else None
    try:
        child = subprocess.Popen(argv, stdin=subprocess.DEVNULL, start_new_session=True,
                                 close_fds=True, stdout=output,
                                 env={**os.environ, "MED_QUALIFICATION_HELD_LOCK":lockfile} if lockfile else None,
                                 stderr=subprocess.STDOUT if output else None)
        if pidfile:
            with open(pidfile, "x") as record:
                record.write(str(child.pid) + "\n")
                record.flush(); os.fsync(record.fileno())
        deadline = time.monotonic() + seconds
        reason = None
        while child.poll() is None:
            if interrupted:
                reason = 128 + interrupted[0]
                break
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                reason = 124
                break
            for key, _ in selector.select(remaining):
                if key.fd == 0:
                    if not os.read(0, 4096):
                        reason = 143
                        break
                else:
                    try:
                        os.read(pipe[0], 65536)
                    except BlockingIOError:
                        pass
            if reason is not None:
                break
        status = reason if reason is not None else child.wait()
        if status < 0:
            status = 128 - status
        # Exited adopted children need reaping, not forced retirement.
        leftovers = reap_adopted_zombies() if reason is None else children()
        clean = stop_tree(child)
        if not clean:
            print("Unknown cleanup: descendant resource claim retained", file=sys.stderr)
            return 125
        if status == 0 and leftovers:
            print("Command left descendants after success; proof refused", file=sys.stderr)
            return 125
        return status
    finally:
        if child is not None and child.poll() is None:
            clean = stop_tree(child)
        elif child is None:
            clean = True
        if resource is not None:
            descriptor, claim = resource
            if clean:
                claim.unlink()
            os.close(descriptor)
        if output is not None:
            output.close()
        selector.close()
        signal.set_wakeup_fd(old_wakeup)
        for sig, handler in old_handlers.items():
            signal.signal(sig, handler)
        for fd in pipe:
            os.close(fd)


def main(argv):
    options = {}
    while argv and argv[0] in ("--pidfile", "--log", "--lock"):
        if len(argv) < 2 or argv[0] in options:
            return 2
        options[argv[0]] = argv[1]
        argv = argv[2:]
    if len(argv) < 2 or not argv[0].isdigit() or not 1 <= int(argv[0]) <= 5400:
        print("Usage: qualification_process.py SECONDS COMMAND [ARGS...]", file=sys.stderr)
        return 2
    return run(int(argv[0]), argv[1:], options.get("--pidfile"), options.get("--log"), options.get("--lock"))


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except (OSError, RuntimeError) as error:
        print(f"Qualification launch failed: {error}", file=sys.stderr)
        sys.exit(125)

#!/usr/bin/env python3
"""Private persistent PG18 waiter observer; no SQL text or parameters retained."""
import argparse
import secrets
import sys
import json
import os
from pathlib import Path
import selectors
import signal
import subprocess
import time
from urllib.parse import parse_qs, unquote, urlparse

QUERY = """SELECT json_build_object(
 'sample_at_ms', (extract(epoch FROM clock_timestamp()) * 1000)::bigint,
 'observer_pid', pg_backend_pid(),
 'waiters', coalesce((SELECT json_agg(json_build_object(
   'pid', a.pid, 'transaction', a.backend_xid::text,
   'wait_event_type', a.wait_event_type, 'wait_event', a.wait_event,
   'blockers', pg_blocking_pids(a.pid),
   'locks', coalesce((SELECT json_agg(json_build_object(
     'class', l.locktype, 'mode', l.mode, 'relation', l.relation::regclass::text,
     'wait_start_ms', (extract(epoch FROM l.waitstart) * 1000)::bigint,
     'transaction_id', l.transactionid::text))
     FROM pg_locks l WHERE l.pid = a.pid AND NOT l.granted), '[]'::json)))
   FROM pg_stat_activity a WHERE a.datname = current_database()
     AND a.pid <> pg_backend_pid() AND a.wait_event_type = 'Lock'), '[]'::json));
"""


def validate(sample):
    if not isinstance(sample, dict) or set(sample) != {"sample_at_ms", "observer_pid", "waiters"}:
        raise ValueError("Unexpected observer query result")
    if not isinstance(sample["waiters"], list) or len(sample["waiters"]) > 128:
        raise ValueError("Observer waiter bound exceeded")
    for waiter in sample["waiters"]:
        if set(waiter) != {"pid", "transaction", "wait_event_type", "wait_event", "blockers", "locks"}:
            raise ValueError("Unexpected waiter fields")
        if len(waiter["blockers"]) > 128 or len(waiter["locks"]) > 256:
            raise ValueError("Observer lock bound exceeded")
        # pg_blocking_pids includes hard holders and soft queue blockers. Keep
        # those identities without pretending all are granted-lock holders.
        waiter["blocker_semantics"] = "postgres_hard_and_queue_blockers"
    return sample


def status(path, value):
    temporary = path.with_suffix(path.suffix + ".new")
    with temporary.open("w") as output:
        json.dump(value, output, sort_keys=True)
        output.write("\n")
        output.flush()
        os.fsync(output.fileno())
    temporary.replace(path)


def psql_command():
    return ["psql", "-XAtq", "-v", "ON_ERROR_STOP=1"]


def psql_env(base_env, app_name, options):
    env = {**base_env, "PGAPPNAME": app_name, "PGOPTIONS": options}
    url = base_env.get("DATABASE_URL")
    if url:
        parsed = urlparse(url)
        if parsed.scheme not in ("postgres", "postgresql") or not parsed.path or parsed.path == "/":
            raise ValueError("Expected a PostgreSQL DATABASE_URL")
        for key in ("PGHOST", "PGPORT", "PGUSER", "PGPASSWORD", "PGDATABASE", "PGSSLMODE"):
            env.pop(key, None)
        env["PGDATABASE"] = unquote(parsed.path.lstrip("/"))
        query = parse_qs(parsed.query, keep_blank_values=False)
        host = query.get("host", [None])[0] or parsed.hostname
        if host:
            env["PGHOST"] = host
        if parsed.port:
            env["PGPORT"] = str(parsed.port)
        if parsed.username:
            env["PGUSER"] = unquote(parsed.username)
        if parsed.password is not None:
            env["PGPASSWORD"] = unquote(parsed.password)
        sslmode = query.get("sslmode", [None])[0]
        if sslmode:
            env["PGSSLMODE"] = sslmode
    return env


def observe(output, stop, interval_ms=150, max_bytes=64 * 1024 * 1024):
    output = Path(output)
    if output.exists() or output.is_symlink():
        raise ValueError("Observer output must be new")
    status_path = Path(str(output) + ".status.json")
    summary = {"schema": "medfabric.pg_waits.v1", "status": "incomplete",
               "samples": 0, "dropped_samples": 0, "interval_ms": interval_ms,
               "wait_start_source": "pg_locks.waitstart"}
    status(status_path, summary)
    quitting = False
    def terminate(_signal, _frame):
        nonlocal quitting
        quitting = True
    for number in (signal.SIGINT, signal.SIGTERM):
        signal.signal(number, terminate)
    env = psql_env(os.environ, "med-qualification-lock-observer",
                   "-c statement_timeout=500 -c lock_timeout=150")
    error_path = Path(str(output) + ".stderr.log")
    with error_path.open("wb") as errors, output.open("xb") as evidence:
        process = subprocess.Popen(psql_command(), env=env,
                                   stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=errors)
        selector = selectors.DefaultSelector()
        selector.register(process.stdout, selectors.EVENT_READ)
        buffer = b""
        retained = 0
        try:
            while not quitting and not Path(stop).exists():
                started = time.monotonic()
                process.stdin.write(QUERY.encode())
                process.stdin.flush()
                deadline = started + 1.0
                while b"\n" not in buffer:
                    if process.poll() is not None:
                        raise RuntimeError(f"Lock observer psql exited {process.returncode}")
                    remaining = deadline - time.monotonic()
                    if remaining <= 0 or not selector.select(remaining):
                        raise TimeoutError("Lock observer query deadline")
                    buffer += os.read(process.stdout.fileno(), 65536)
                    if len(buffer) > 1024 * 1024:
                        raise ValueError("Lock observer response bound exceeded")
                line, buffer = buffer.split(b"\n", 1)
                sample = validate(json.loads(line))
                sample["monotonic_ns"] = time.monotonic_ns()
                encoded = json.dumps(sample, separators=(",", ":")).encode() + b"\n"
                if retained + len(encoded) <= max_bytes:
                    evidence.write(encoded)
                    retained += len(encoded)
                else:
                    summary["dropped_samples"] += 1
                summary["samples"] += 1
                evidence.flush()
                if summary["samples"] == 1:
                    print("PG18 lock observer ready", flush=True)
                # One persistent backend; a bounded observation interval is
                # independent of capture requests and SQL parameter values.
                delay = interval_ms / 1000 - (time.monotonic() - started)
                if delay > 0:
                    time.sleep(delay)
            process.stdin.write(b"\\q\n")
            process.stdin.flush()
            process.stdin.close()
            if process.wait(timeout=2) != 0:
                raise RuntimeError("Lock observer did not close cleanly")
            evidence.flush()
            os.fsync(evidence.fileno())
            summary.update(status="complete", retained_bytes=retained)
        finally:
            selector.close()
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait(timeout=2)
            status(status_path, summary)


def self_test(evidence):
    """Use two real sessions on the disposable fixture; observe an actual wait."""
    evidence = Path(evidence)
    evidence.mkdir(mode=0o700)
    env = psql_env(os.environ, "med-qualification-lock-probe",
                   "-c statement_timeout=10000 -c lock_timeout=0")
    name = "med_lock_probe_" + secrets.token_hex(12)
    sessions = []
    rolled_back = set()
    observer = None
    logs = []
    def session(role):
        errors = (evidence / (role + ".stderr.log")).open("wb")
        logs.append(errors)
        process = subprocess.Popen(psql_command(),
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=errors, env=env)
        sessions.append(process)
        return process
    def send(process, sql):
        process.stdin.write((sql + "\n").encode()); process.stdin.flush()
    def line(process, deadline=5.0):
        ready = selectors.DefaultSelector(); ready.register(process.stdout, selectors.EVENT_READ)
        try:
            if not ready.select(deadline):
                raise TimeoutError("Held-lock probe session did not reach its barrier")
            value = process.stdout.readline()
            if not value:
                raise RuntimeError("Held-lock probe session exited before its barrier")
            return value.decode().strip()
        finally:
            ready.close()
    try:
        blocker, waiter = session("blocker"), session("waiter")
        send(blocker, f"CREATE TABLE {name} (id integer PRIMARY KEY, value integer NOT NULL); "
             f"INSERT INTO {name} VALUES(1, 0); BEGIN; UPDATE {name} SET value=1 WHERE id=1; "
             "SELECT pg_backend_pid();")
        blocker_pid = int(line(blocker))
        send(waiter, "BEGIN; SELECT pg_backend_pid();")
        waiter_pid = int(line(waiter))
        send(waiter, f"UPDATE {name} SET value=2 WHERE id=1; SELECT 'released';")
        output, stop = evidence / "waits.jsonl", evidence / "observer.stop"
        observer = subprocess.Popen([sys.executable, str(Path(__file__).resolve()),
            "--output", str(output), "--stop", str(stop), "--interval-ms", "50"],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
        if line(observer) != "PG18 lock observer ready":
            raise RuntimeError("Observer failed its startup barrier")
        deadline = time.monotonic() + 5
        observed = None
        while time.monotonic() < deadline:
            samples = [json.loads(row) for row in output.read_text().splitlines()]
            for sample in samples:
                for row in sample["waiters"]:
                    if row["pid"] == waiter_pid and blocker_pid in row["blockers"] and \
                       any(lock["wait_start_ms"] is not None for lock in row["locks"]):
                        observed = {"sample":sample, "waiter":row}
            if observed:
                break
            time.sleep(0.05)
        if observed is None:
            raise AssertionError("Observer missed the known blocker PID or real lock waitstart")
        send(blocker, "ROLLBACK;")
        rolled_back.add(blocker)
        if line(waiter) != "released":
            raise AssertionError("Waiter did not resume when the actual holder released")
        send(waiter, "ROLLBACK; SELECT 'closed';")
        rolled_back.add(waiter)
        if line(waiter) != "closed":
            raise AssertionError("Waiter transaction did not close")
        stop.write_text("clean stop\n")
        _, errors = observer.communicate(timeout=5)
        if observer.returncode != 0:
            raise RuntimeError(errors.decode(errors="replace"))
        summary = json.loads(Path(str(output)+".status.json").read_text())
        if summary["status"] != "complete" or summary["dropped_samples"] != 0:
            raise AssertionError("Observer did not drain completely")
        report = {"schema":"medfabric.pg_wait_probe.v1", "status":"passed",
                  "blocker_pid":blocker_pid, "waiter_pid":waiter_pid,
                  "observed":observed, "observer":summary,
                  "fixture":"real two-session row lock on owned synthetic table"}
        status(evidence / "result.json", report)
    finally:
        if observer is not None and observer.poll() is None:
            observer.terminate()
            try: observer.wait(timeout=3)
            except subprocess.TimeoutExpired: observer.kill(); observer.wait(timeout=2)
        for process in reversed(sessions):
            if process.poll() is None:
                try: send(process, "\\q" if process in rolled_back else "ROLLBACK;\n\\q")
                except (BrokenPipeError, OSError): pass
                try: process.wait(timeout=2)
                except subprocess.TimeoutExpired: process.kill(); process.wait(timeout=2)
        for log in logs: log.close()
        # Only the unique table this invocation created is reclaimed.
        subprocess.run([*psql_command(), "-c", f"DROP TABLE IF EXISTS {name}"],
                       env=env, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, timeout=5)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output")
    parser.add_argument("--stop")
    parser.add_argument("--interval-ms", type=int, default=150)
    parser.add_argument("--self-test", action="store_true")
    parser.add_argument("--evidence")
    args = parser.parse_args()
    if args.self_test:
        if not args.evidence or args.output or args.stop:
            parser.error("self-test requires --evidence NEW_DIR only")
        return self_test(args.evidence)
    if not args.output or not args.stop or args.evidence:
        parser.error("observation requires --output NEW_FILE --stop MARKER")
    if not 50 <= args.interval_ms <= 5000:
        parser.error("interval must be 50..5000 ms")
    observe(args.output, args.stop, args.interval_ms)


if __name__ == "__main__":
    main()

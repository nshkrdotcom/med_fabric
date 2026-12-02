#!/usr/bin/env python3
"""Create one owned A12 host configuration on an existing private local PG18.

Export DATABASE_URL from the owned local service wrapper first, then:
  python integration/support/prepare_playback_fixture.py --work /private/new-case

The helper creates its own uniquely named database, loopback-only server config,
actual OpenSSL certificate/key and empty0700 evidence directory. It never starts
or stops another PostgreSQL cluster. --cleanup drops only the recorded database
after checking cluster identity, database OID and original admin URL identity.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import socket
import subprocess
from urllib.parse import parse_qsl, unquote, urlsplit, urlunsplit
import uuid

from slow_playback_measurement import MeasurementError, private_directory, private_json, write_private


def connection(url):
    parsed = urlsplit(url)
    if parsed.scheme not in {"postgres", "postgresql"} or not parsed.path.startswith("/"):
        raise MeasurementError("DATABASE_URL must name the existing private PostgreSQL database")
    options = dict(parse_qsl(parsed.query, strict_parsing=True))
    if set(options) - {"host", "sslmode"}:
        raise MeasurementError("unsupported local fixture connection option")
    host = options.get("host", parsed.hostname or "localhost")
    if host not in {"localhost", "127.0.0.1", "::1"} and not host.startswith("/"):
        raise MeasurementError("fixture setup requires a local owned PostgreSQL endpoint")
    if options.get("sslmode", "disable") not in {"disable", "verify-full"}:
        raise MeasurementError("unsupported fixture SSL mode")
    env = {key: value for key, value in os.environ.items() if not key.startswith("PG")}
    env.update(PGHOST=host, PGPORT=str(parsed.port or 5432), PGDATABASE=unquote(parsed.path[1:]),
               PGUSER=unquote(parsed.username or os.environ.get("USER", "")),
               PGPASSWORD=unquote(parsed.password or ""), PGSSLMODE=options.get("sslmode", "disable"),
               PGCONNECT_TIMEOUT="5")
    if not env["PGDATABASE"] or not env["PGUSER"]:
        raise MeasurementError("fixture database and user must be explicit")
    return parsed, env


def sql(env, statement):
    executable = shutil.which("psql")
    if not executable:
        raise MeasurementError("PostgreSQL18 psql must be on PATH")
    result = subprocess.run([executable, "-X", "--no-psqlrc", "--set=ON_ERROR_STOP=1",
                             "--tuples-only", "--no-align", "--command", statement],
                            env=env, capture_output=True, text=True, timeout=30)
    if result.returncode:
        # Keep connection strings and runtime error details out of shared logs.
        raise MeasurementError("owned PostgreSQL setup command failed; inspect private service logs")
    return result.stdout.strip()


def cluster(env):
    version = int(sql(env, "SELECT current_setting('server_version_num')"))
    if not 180000 <= version < 190000:
        raise MeasurementError("PostgreSQL18 is required")
    if sql(env, "SHOW server_encoding") != "UTF8" or sql(env, "SHOW client_encoding") != "UTF8":
        raise MeasurementError("UTF8 server and client encoding are required")
    identifier = sql(env, "SELECT system_identifier FROM pg_control_system()")
    if not identifier.isdigit():
        raise MeasurementError("cannot authenticate the owned PostgreSQL cluster")
    return {"version": version, "system_identifier": identifier}


def choose_port(requested):
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as listener:
        listener.bind(("127.0.0.1", requested or 0))
        port = listener.getsockname()[1]
    if not 1024 <= port <= 65535:
        raise MeasurementError("choose an available unprivileged loopback port")
    return port


def prepare(args, url):
    work = Path(args.work).absolute()
    if work.exists():
        raise MeasurementError("work path must not exist; prior evidence is never overwritten")
    private_directory(work.parent)
    parsed, env = connection(url)
    identity = cluster(env)
    http = choose_port(args.http_port)
    tls = choose_port(args.tls_port)
    if tls == http:
        tls = choose_port(None)
    if tls == http:
        raise MeasurementError("distinct HTTP and TLS ports are required")
    openssl = shutil.which("openssl")
    if not openssl:
        raise MeasurementError("OpenSSL is required to generate actual fixture credentials")
    work.mkdir(mode=0o700)
    evidence = work / "evidence"
    evidence.mkdir(mode=0o700)
    database = "mfa12_" + secrets.token_hex(12)
    state = {"schema": "medfabric.playback-fixture-setup.v1", "uid": os.geteuid(),
             "database": database, "cluster": identity,
             "admin_url_sha256": hashlib.sha256(url.encode()).hexdigest(),
             "database_oid": None, "created_database": False}
    cert, key = work / "localhost.pem", work / "localhost.key"
    result = subprocess.run([openssl, "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                             "-keyout", str(key), "-out", str(cert), "-days", "2",
                             "-subj", "/CN=localhost", "-addext", "subjectAltName=DNS:localhost,IP:127.0.0.1"],
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30)
    if result.returncode:
        raise MeasurementError("fixture certificate generation failed")
    cert.chmod(0o600)
    key.chmod(0o600)
    # Write known ownership before creation; on any interruption the state is
    # retained. Cleanup refuses to guess if creation/OID acknowledgement is lost.
    write_private(work / "setup.json", state)
    sql(env, f'CREATE DATABASE "{database}" ENCODING \'UTF8\' TEMPLATE template0')
    oid = sql(env, f"SELECT oid FROM pg_database WHERE datname='{database}'")
    if not oid.isdigit():
        raise MeasurementError("database creation acknowledgement was incomplete; inspect the owned cluster")
    state.update(created_database=True, database_oid=int(oid))
    pending = work / "setup.pending.json"
    write_private(pending, state)
    pending.replace(work / "setup.json")
    target_url = urlunsplit(parsed._replace(path="/" + database))
    config = {"deployment_uuid": str(uuid.uuid4()), "database_url": target_url,
              "artifact_dir": str(evidence / "artifacts"), "http_port": http, "tls_port": tls,
              "cert": str(cert), "key": str(key), "cookie_secret": secrets.token_urlsafe(64),
              "devices": [], "encounters": [{"exam": "encounter", "patient_actor": "patient",
                  "clinician_actor": "clinician", "patient_key": secrets.token_urlsafe(48),
                  "clinician_key": secrets.token_urlsafe(48)}]}
    write_private(work / "server.json", config)
    print(f"Prepared private fixture configuration: {work / 'server.json'}")
    print(f"Empty evidence directory: {evidence}")
    print("The generator rechecks empty schema and activates its own root before producing evidence.")
    print("Selected ports are checked, not held; a later collision must fail startup, never displace another listener.")


def cleanup(args, url):
    work = private_directory(Path(args.cleanup))
    state = private_json(work / "setup.json")
    if (state.get("schema") != "medfabric.playback-fixture-setup.v1"
            or state.get("uid") != os.geteuid() or state.get("created_database") is not True
            or state.get("admin_url_sha256") != hashlib.sha256(url.encode()).hexdigest()
            or not re.fullmatch(r"mfa12_[0-9a-f]{24}", state.get("database", ""))):
        raise MeasurementError("fixture ownership is missing or ambiguous; cleanup refused")
    _, env = connection(url)
    if cluster(env) != state["cluster"]:
        raise MeasurementError("PostgreSQL instance identity changed; cleanup refused")
    database = state["database"]
    actual = sql(env, f"SELECT oid FROM pg_database WHERE datname='{database}'")
    if actual != str(state["database_oid"]):
        raise MeasurementError("database OID changed or is missing; cleanup refused")
    # No FORCE: an active measurement host must be stopped explicitly first.
    sql(env, f'DROP DATABASE "{database}"')
    state["created_database"] = False
    state["removed_database_oid"] = state.pop("database_oid")
    write_private(work / "cleanup.json", state)
    print("Removed the exact recorded fixture database; preserved all measurement files.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--work")
    mode.add_argument("--cleanup")
    parser.add_argument("--http-port", type=int)
    parser.add_argument("--tls-port", type=int)
    args = parser.parse_args()
    if any(port is not None and not 1024 <= port <= 65535 for port in (args.http_port, args.tls_port)):
        parser.error("ports must be unprivileged integers in1024..65535")
    url = os.environ.get("DATABASE_URL")
    if not url:
        parser.error("export DATABASE_URL from the owned local PostgreSQL18 wrapper first")
    try:
        if args.work:
            prepare(args, url)
        else:
            cleanup(args, url)
    except (OSError, ValueError, subprocess.SubprocessError, MeasurementError) as error:
        raise SystemExit("FIXTURE SETUP FAILED: " + type(error).__name__ + ": " + str(error)) from error


if __name__ == "__main__":
    main()

#!/usr/bin/env python3
"""Measure real two-reader HTTP/1.1 playback against max_manifest_fixture --serve.

python integration/support/slow_playback_measurement.py --probe-dir /private/evidence

No credentials appear in output. The protected request comes from a real local
clinician login. The host probe supplies actual root/BEAM counts; no product
endpoint or configurable product hook is introduced. Output is a measurement,
never an A12/release PASS receipt. HTTP/2 requires a separate protocol run.
"""
from __future__ import annotations

import argparse
import concurrent.futures
import hashlib
import json
import os
from pathlib import Path
import re
import socket
import ssl
import stat
import threading
import time
from urllib.parse import urlsplit
import uuid


class MeasurementError(RuntimeError):
    pass


class InputChanged(MeasurementError):
    pass


def private_json(path: Path, maximum: int = 65536):
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid():
        raise MeasurementError(f"non-owned regular input: {path.name}")
    if info.st_mode & 0o077 or not 0 < info.st_size <= maximum:
        raise MeasurementError(f"non-private or oversized input: {path.name}")
    with path.open("rb") as source:
        opened = os.fstat(source.fileno())
        if (info.st_dev, info.st_ino, info.st_size) != (
            opened.st_dev, opened.st_ino, opened.st_size
        ):
            raise InputChanged("input changed at open")
        data = source.read(maximum + 1)
    if len(data) > maximum:
        raise MeasurementError("input grew past bound")
    return json.loads(data)


def private_directory(path: Path) -> Path:
    path = path.absolute()
    info = path.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid() or info.st_mode & 0o077:
        raise MeasurementError("probe directory must be an owned real mode0700 directory")
    return path


def write_private(path: Path, value):
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as target:
        json.dump(value, target, sort_keys=True, separators=(",", ":"))
        target.write("\n")
        target.flush()
        os.fsync(target.fileno())


def check_maximum(directory: Path, request):
    report = private_json(directory / "maximum_fixture.json")
    if report.get("schema") != "medfabric.maximum-manifest-fixture.v1":
        raise MeasurementError("missing actual maximum fixture report")
    limit = 16_777_216
    indices = report.get("indices", {})
    if set(indices) != {"audio", "ecg"}:
        raise MeasurementError("both maximum native indices are required")
    for value in indices.values():
        if not (limit * 99 // 100 <= value.get("index_bytes", 0) <= limit):
            raise MeasurementError("index is absent or not at the actual maximum boundary")
        if value.get("next_gap_refused") != "index_limit" or value.get("gap_count", 0) <= 0:
            raise MeasurementError("no observed positive index-limit boundary")
    if (not report.get("physical_verified") or not report.get("next_fact_byte_refused")
            or report.get("ordinary_evidence_bytes") != limit - 65_536
            or not 33_554_432 <= report.get("manifest_bytes", 0) <= 67_108_864):
        raise MeasurementError("fixture did not reach native budgets with real verification")
    source = directory / "maximum.manifest.mej1"
    info = source.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_size != report["manifest_bytes"]:
        raise MeasurementError("maximum manifest is absent or changed")
    digest = hashlib.sha256()
    with source.open("rb") as file:
        while block := file.read(1_048_576):
            digest.update(block)
    if digest.hexdigest() != report["manifest_sha256"]:
        raise MeasurementError("maximum manifest hash changed")
    if request.get("manifest_sha256") != report["manifest_sha256"]:
        raise MeasurementError("request does not name this verified maximum manifest")
    return report


def check_verification(directory: Path):
    report = private_json(directory / "verification_fixture.json")
    limit = 16_777_216
    indices = report.get("indices", {})
    if (report.get("schema") != "medfabric.pending-maximum-verification.v1"
            or report.get("phase") != "settlement_pending"
            or not report.get("physical_indices_verified")
            or not report.get("next_fact_byte_refused")
            or report.get("ordinary_evidence_bytes") != limit - 65_536
            or not isinstance(report.get("acquisition"), str)
            or not re.fullmatch(r"maximum_[A-Za-z0-9_-]+", report["acquisition"])
            or set(indices) != {"audio", "ecg"}):
        raise MeasurementError("second real maximum acquisition is required for verification overlap")
    for value in indices.values():
        if (not limit * 99 // 100 <= value.get("index_bytes", 0) <= limit
                or value.get("next_gap_refused") != "index_limit"
                or value.get("gap_count", 0) <= 0):
            raise MeasurementError("verification inputs did not reach the actual native index boundary")
    return report


class Reader:
    def __init__(self, request, timeout=10.0):
        url = urlsplit(request["url"])
        if (url.scheme not in {"http", "https"} or not url.hostname or url.username
                or url.password or url.fragment):
            raise MeasurementError("invalid direct HTTP request URL")
        self.origin = (url.scheme, url.hostname, url.port or (443 if url.scheme == "https" else 80))
        # This fixture is deliberately a local synthetic service.
        if url.hostname not in {"localhost", "127.0.0.1", "::1"}:
            raise MeasurementError("maximum-fixture playback must target its loopback host")
        target = (url.path or "/") + ("?" + url.query if url.query else "")
        if any(char in target for char in "\r\n"):
            raise MeasurementError("invalid request target")
        headers = request.get("headers", {})
        if not isinstance(headers, dict) or not headers:
            raise MeasurementError("authenticated request headers are required")
        pairs = []
        for key, value in headers.items():
            if (not isinstance(key, str) or not isinstance(value, str)
                    or not re.fullmatch(r"[A-Za-z0-9-]+", key)
                    or any(char in value for char in "\r\n")):
                raise MeasurementError("invalid request header")
            if key.lower() in {"host", "connection", "content-length", "transfer-encoding"}:
                raise MeasurementError("transport headers are owned by this driver")
            pairs.append(f"{key}: {value}\r\n")
        hostname = f"[{url.hostname}]" if ":" in url.hostname else url.hostname
        self.request = (f"GET {target} HTTP/1.1\r\nHost: {hostname}:{self.origin[2]}\r\n"
                        "Connection: keep-alive\r\nAccept: audio/wav\r\n" + "".join(pairs) + "\r\n").encode("latin-1")
        if len(self.request) > 65536:
            raise MeasurementError("request headers exceed bound")
        self.socket = socket.create_connection(self.origin[1:], timeout=timeout)
        try:
            self.socket.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
            self.receive_buffer = self.socket.getsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF)
            if url.scheme == "https":
                self.socket = ssl.create_default_context().wrap_socket(self.socket, server_hostname=url.hostname)
            self.socket.settimeout(timeout)
        except BaseException:
            self.socket.close()
            raise

    def send(self):
        self.socket.sendall(self.request)

    def receive(self, size, deadline):
        if deadline is not None:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise MeasurementError("reader exceeded its original measurement deadline")
            self.socket.settimeout(remaining)
        return self.socket.recv(size)

    def headers(self, deadline=None):
        data = bytearray()
        while not data.endswith(b"\r\n\r\n"):
            part = self.receive(1, deadline)
            if not part:
                raise MeasurementError("connection ended before response headers")
            data += part
            if len(data) > 65536:
                raise MeasurementError("response header bound exceeded")
        lines = bytes(data).decode("latin-1").split("\r\n")
        status = lines[0].split(" ", 2)
        if len(status) < 2 or status[0] != "HTTP/1.1" or not status[1].isdigit():
            raise MeasurementError("unexpected HTTP response protocol")
        headers = {}
        for line in lines[1:]:
            if not line:
                continue
            key, separator, value = line.partition(":")
            if not separator:
                raise MeasurementError("malformed response header")
            key = key.lower().strip()
            if key in headers and key in {"content-length", "transfer-encoding"}:
                raise MeasurementError("ambiguous body framing")
            headers[key] = value.strip()
        length = headers.get("content-length", "")
        if not re.fullmatch(r"0|[1-9][0-9]*", length) or "transfer-encoding" in headers:
            raise MeasurementError("expected the endpoint's bounded Content-Length send_resp")
        size = int(length)
        if size > 268_435_456:
            raise MeasurementError("response body bound exceeded")
        return int(status[1]), headers, size

    def drain(self, size, chunk, delay, deadline):
        remaining = size
        digest = hashlib.sha256()
        while remaining:
            part = self.receive(min(chunk, remaining), deadline)
            if not part:
                raise MeasurementError("response truncated")
            digest.update(part)
            remaining -= len(part)
            if delay:
                time.sleep(delay)
        return {"body_bytes": size, "body_sha256": digest.hexdigest(),
                "kernel_receive_buffer_bytes": self.receive_buffer}

    def close(self):
        self.socket.close()


def probe(directory: Path):
    # The owned host intentionally replaces this immutable snapshot atomically.
    # Retry only that precise race; bad ownership, malformed data and stale
    # samples remain failures, including on the third attempt.
    for attempt in range(3):
        try:
            value = private_json(directory / "playback_probe.json")
            break
        except InputChanged:
            if attempt == 2:
                raise
            time.sleep(0.001)
    if value.get("schema") != "medfabric.playback-probe.v1":
        raise MeasurementError("missing live host probe")
    age = int(time.time() * 1000) - value.get("at_ms", 0)
    if not 0 <= age <= 3000:
        raise MeasurementError("host probe is stale")
    for key in ("playback_slots", "verification_jobs", "beam_process_bytes", "beam_binary_bytes",
                "beam_total_bytes", "beam_process_count", "beam_port_count", "mailbox_messages",
                "beam_os_pid", "memory_quota"):
        if type(value.get(key)) is not int or value[key] < 0:
            raise MeasurementError("host probe lacks real numeric resource data")
    if (type(value.get("capture_active")) is not bool
            or type(value.get("verification_active")) is not bool or value["beam_os_pid"] <= 0
            or value["memory_quota"] <= 0):
        raise MeasurementError("host probe lacks actual capture/owner/quota data")
    progress = value.get("capture_progress", {})
    for key in ("frames", "durable_sequence", "durable_sample", "last_frame_us", "maximum_frame_us"):
        if type(progress.get(key)) is not int or progress[key] < 0:
            raise MeasurementError("host probe lacks actual capture progress and latency")
    return value


def proc_memory(pid):
    try:
        text = Path(f"/proc/{pid}/status").read_text()
    except OSError:
        return None
    return {label: int(match.group(1)) * 1024 for label in ("VmRSS", "VmHWM")
            if (match := re.search(rf"^{label}:\s+(\d+) kB$", text, re.MULTILINE))}


def run(args):
    directory = private_directory(Path(args.probe_dir))
    request = private_json(directory / "playback_request.json")
    fixture = check_maximum(directory, request)
    verification_fixture = check_verification(directory)
    initial = probe(directory)
    if (initial["playback_slots"] != 0 or not initial["capture_active"]
            or initial.get("verification_state") != "pending"
            or initial.get("verification_acquisition") != verification_fixture["acquisition"]):
        raise MeasurementError("start with actual live capture, pending verification and no playback owner")
    deadline = time.monotonic() + args.deadline_seconds
    stop = threading.Event()
    samples, sampling_errors = [], []

    def sample():
        while not stop.is_set():
            try:
                value = probe(directory)
                numeric = {key: value[key] for key in ("at_ms", "playback_slots", "verification_jobs",
                    "capture_active", "verification_active", "verification_state",
                    "capture_progress",
                    "beam_process_bytes", "beam_binary_bytes", "beam_total_bytes",
                    "beam_process_count", "beam_port_count", "mailbox_messages", "fd_count")}
                numeric["beam_os_memory"] = proc_memory(value["beam_os_pid"])
                numeric["postgres_os_memory"] = {str(pid): proc_memory(pid) for pid in args.postgres_pid}
                samples.append(numeric)
                if len(samples) > 12000:
                    raise MeasurementError("measurement sample bound exceeded")
            except (OSError, ValueError, MeasurementError) as error:
                sampling_errors.append(type(error).__name__ + ": " + str(error))
                return
            stop.wait(0.02)

    readers = []
    sampler = threading.Thread(target=sample, daemon=True)
    sampler.start()
    try:
        for _ in range(2):
            readers.append(Reader(request))
        verification_request = uuid.uuid4().hex
        write_private(directory / "playback_verification_request.json",
                      {"action": "start_verification", "request_id": verification_request,
                       "acquisition": verification_fixture["acquisition"]})
        started_at_ms = int(time.time() * 1000)
        for reader in readers:
            reader.send()
        observed = None
        admission_deadline = min(deadline, time.monotonic() + 10)
        while time.monotonic() < admission_deadline:
            current = probe(directory)
            if (current["at_ms"] >= started_at_ms and current["playback_slots"] == 2
                    and current["capture_active"] and current["verification_active"]
                    and current.get("verification_request_id") == verification_request
                    and current["verification_jobs"] > 0
                    and current["capture_progress"]["frames"] > initial["capture_progress"]["frames"]
                    and current["capture_progress"]["durable_sequence"] > initial["capture_progress"]["durable_sequence"]):
                observed = current
                break
            time.sleep(0.005)
        if observed is None:
            raise MeasurementError("two actual playback admissions under capture and verification were not observed")
        third = Reader(request)
        try:
            third.send()
            status, headers, size = third.headers(deadline)
            if status != 503 or headers.get("cache-control") != "no-store":
                raise MeasurementError("third request was not 503 no-store while both admissions were held")
            if size > 65536:
                raise MeasurementError("refusal body is not bounded")
            third.drain(size, 4096, 0, deadline)
        finally:
            third.close()

        request_id = uuid.uuid4().hex
        write_private(directory / "playback_control_request.json",
                      {"action": "urgent_stop", "request_id": request_id})
        control = None
        control_deadline = min(deadline, time.monotonic() + 5)
        while time.monotonic() < control_deadline:
            try:
                value = private_json(directory / "playback_control_result.json")
                if value.get("request_id") == request_id:
                    control = value
                    break
            except FileNotFoundError:
                pass
            time.sleep(0.01)
        if not control or control.get("ok") is not True or control.get("elapsed_us", 3_000_000) >= 2_000_000:
            raise MeasurementError("actual urgent stop was not confirmed inside its control budget")

        def finish(reader):
            status, headers, size = reader.headers(deadline)
            if (status != 200 or headers.get("cache-control") != "no-store" or size <= 44
                    or not headers.get("content-type", "").lower().startswith("audio/wav")):
                raise MeasurementError("admitted reader did not produce a real complete WAV response")
            time.sleep(args.stall_seconds)
            return reader.drain(size, args.chunk_bytes, args.delay_ms / 1000, deadline)

        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as executor:
            results = list(executor.map(finish, readers))
        if results[0]["body_sha256"] != results[1]["body_sha256"] or results[0]["body_bytes"] != results[1]["body_bytes"]:
            raise MeasurementError("two authorized readers received different bytes")
        if (results[0]["body_sha256"] != fixture.get("audio_response_sha256")
                or results[0]["body_bytes"] != fixture.get("audio_response_bytes")):
            raise MeasurementError("HTTP response differs from the actual independently verified WAV projection")
        # Keep the first HTTP owner alive and use its existing connection again.
        readers[0].send()
        status, headers, size = readers[0].headers(deadline)
        if (status != 200 or headers.get("cache-control") != "no-store"
                or not headers.get("content-type", "").lower().startswith("audio/wav")):
            raise MeasurementError("keep-alive owner did not return its prior reservation")
        reused = readers[0].drain(size, 65536, 0, deadline)
        if reused["body_sha256"] != results[0]["body_sha256"]:
            raise MeasurementError("reused connection changed verified response bytes")
        handed_off_at_ms = int(time.time() * 1000)
        final = None
        while time.monotonic() < deadline:
            current = probe(directory)
            if current["at_ms"] >= handed_off_at_ms and current["playback_slots"] == 0:
                final = current
                break
            time.sleep(0.005)
        if final is None:
            raise MeasurementError("playback reservation remains after local response handoff")
        verification = None
        while time.monotonic() < deadline:
            try:
                value = private_json(directory / "playback_verification_result.json")
                if (value.get("request_id") == verification_request
                        and value.get("acquisition") == verification_fixture["acquisition"]):
                    verification = value
                    break
            except FileNotFoundError:
                pass
            time.sleep(0.01)
        if (not verification or verification.get("ok") is not True
                or not re.fullmatch(r"[0-9a-f]{64}", verification.get("manifest_sha256") or "")):
            raise MeasurementError("real concurrent verification did not complete successfully")
        while time.monotonic() < deadline:
            final = probe(directory)
            if final["verification_jobs"] == 0 and not final["verification_active"]:
                break
            time.sleep(0.005)
        else:
            raise MeasurementError("actual verification job did not retire within the measurement deadline")
        if sampling_errors or not samples:
            raise MeasurementError("live measurement failed: " + "; ".join(sampling_errors))
        return {"schema": "medfabric.slow-playback-measurement.v1", "protocol": "HTTP/1.1 keep-alive",
                "classification": "MEASUREMENT_ONLY; not an A12 or release PASS receipt",
                "source_sha256": hashlib.sha256(Path(__file__).read_bytes()).hexdigest(),
                "manifest_sha256": fixture["manifest_sha256"], "manifest_bytes": fixture["manifest_bytes"],
                "runtime_identity": fixture.get("runtime_identity"),
                "measurement_graph": fixture.get("measurement_graph"),
                "index_bytes": {key: value["index_bytes"] for key, value in fixture["indices"].items()},
                "capture_observed_at_two_admissions": True, "third_status": 503,
                "capture_progress_at_overlap": observed["capture_progress"],
                "verification_observed_at_two_admissions": True,
                "verification_result": verification,
                "urgent_stop": control, "readers": results, "reused_connection": reused,
                "stall_seconds": args.stall_seconds, "read_delay_ms": args.delay_ms,
                "sample_interval_ms": 20, "samples": samples,
                "memory_scope": "observed samples; BEAM VM totals; OS VmHWM is process lifetime",
                "backend_sample_pids": args.postgres_pid,
                "backend_samples_required_separately": not bool(args.postgres_pid),
                "response_delivery_claim": "local handoff and client bytes observed; no remote clinical delivery claim"}
    finally:
        stop.set()
        sampler.join(timeout=2)
        for reader in readers:
            reader.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--probe-dir", required=True)
    parser.add_argument("--output")
    parser.add_argument("--postgres-pid", type=int, action="append", default=[])
    parser.add_argument("--stall-seconds", type=float, default=3)
    parser.add_argument("--delay-ms", type=float, default=10)
    parser.add_argument("--chunk-bytes", type=int, default=256)
    parser.add_argument("--deadline-seconds", type=float, default=60)
    args = parser.parse_args()
    if (not 0 < args.stall_seconds <= 30 or not 0 <= args.delay_ms <= 1000
            or not 1 <= args.chunk_bytes <= 65536 or not 5 <= args.deadline_seconds <= 120
            or any(pid <= 0 for pid in args.postgres_pid)):
        parser.error("measurement bounds must be positive and within documented limits")
    output = Path(args.output) if args.output else Path(args.probe_dir) / "slow_playback_measurement.json"
    private_directory(output.parent)
    if output.exists():
        parser.error("output already exists; preserve prior evidence and select a new path")
    try:
        report = run(args)
    except (OSError, ValueError, MeasurementError) as error:
        raise SystemExit("MEASUREMENT FAILED: " + type(error).__name__ + ": " + str(error)) from error
    write_private(output, report)
    print("Recorded actual slow-playback measurement; A12 qualification remains evidence-gated.")


if __name__ == "__main__":
    main()

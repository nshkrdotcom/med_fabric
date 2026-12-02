"""Driver component tests only; these are not real Fabric qualification results."""
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import importlib.util
import json
from pathlib import Path
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

SPEC = importlib.util.spec_from_file_location(
    "slow_playback_measurement", Path(__file__).with_name("slow_playback_measurement.py")
)
DRIVER = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(DRIVER)


class Response(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    body = b"RIFF" + bytes(range(256)) * 12

    def do_GET(self):
        if self.headers.get("Cookie") != "fixture=authorized":
            self.send_response(403)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        self.send_response(200)
        self.send_header("Content-Length", str(len(self.body)))
        if self.path == "/duplicate-length":
            self.send_header("Content-Length", str(len(self.body)))
            self.close_connection = True
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(self.body)

    def log_message(self, *_):
        pass


class DriverTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = ThreadingHTTPServer(("127.0.0.1", 0), Response)
        cls.thread = threading.Thread(target=cls.server.serve_forever, daemon=True)
        cls.thread.start()

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()
        cls.thread.join()

    def request(self, path="/"):
        return {"url": f"http://127.0.0.1:{self.server.server_port}{path}",
                "headers": {"Cookie": "fixture=authorized"}}

    def test_real_socket_complete_bytes_and_reusable_connection(self):
        reader = DRIVER.Reader(self.request())
        try:
            for _ in range(2):
                reader.send()
                status, headers, length = reader.headers()
                self.assertEqual(status, 200)
                self.assertEqual(headers["cache-control"], "no-store")
                result = reader.drain(length, 73, 0, time.monotonic() + 3)
                self.assertEqual(result["body_sha256"], hashlib.sha256(Response.body).hexdigest())
                self.assertEqual(result["body_bytes"], len(Response.body))
        finally:
            reader.close()

    def test_expired_header_deadline_fails_before_waiting_for_bytes(self):
        reader = DRIVER.Reader(self.request())
        try:
            with self.assertRaisesRegex(DRIVER.MeasurementError, "deadline"):
                reader.headers(time.monotonic() - 1)
        finally:
            reader.close()

    def test_ambiguous_response_framing_fails(self):
        reader = DRIVER.Reader(self.request("/duplicate-length"))
        try:
            reader.send()
            with self.assertRaises(DRIVER.MeasurementError):
                reader.headers()
        finally:
            reader.close()

    def test_no_external_destination_or_transport_header_override(self):
        bad = self.request()
        bad["url"] = "http://example.invalid/"
        with self.assertRaises(DRIVER.MeasurementError):
            DRIVER.Reader(bad)
        for headers in ({"Host": "other"}, {"Cookie": "fixture\r\nInjected: true"}):
            bad = self.request()
            bad["headers"] = headers
            with self.assertRaises(DRIVER.MeasurementError):
                DRIVER.Reader(bad)

    def test_private_inputs_and_maximum_are_required(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            file = directory / "input.json"
            file.write_text('{"value":1}')
            file.chmod(0o644)
            with self.assertRaises(DRIVER.MeasurementError):
                DRIVER.private_json(file)
            file.chmod(0o600)
            self.assertEqual(DRIVER.private_json(file), {"value": 1})
            link = directory / "link.json"
            link.symlink_to(file)
            with self.assertRaises(DRIVER.MeasurementError):
                DRIVER.private_json(link)
            DRIVER.write_private(directory / "maximum_fixture.json",
                                 {"schema": "medfabric.maximum-manifest-fixture.v1", "indices": {}})
            with self.assertRaises(DRIVER.MeasurementError):
                DRIVER.check_maximum(directory, {})
            DRIVER.write_private(directory / "verification_fixture.json", {})
            with self.assertRaises(DRIVER.MeasurementError):
                DRIVER.check_verification(directory)
            with self.assertRaises(FileExistsError):
                DRIVER.write_private(file, {"replacement": True})

    def test_probe_requires_fresh_real_numeric_samples(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            value = {"schema": "medfabric.playback-probe.v1", "at_ms": 0}
            DRIVER.write_private(directory / "playback_probe.json", value)
            with self.assertRaises(DRIVER.MeasurementError):
                DRIVER.probe(directory)
            value["at_ms"] = int(time.time() * 1000)
            (directory / "playback_probe.json").write_text(json.dumps(value))
            with self.assertRaises(DRIVER.MeasurementError):
                DRIVER.probe(directory)

    def test_probe_retries_only_the_atomic_rename_boundary(self):
        value = {"schema": "medfabric.playback-probe.v1", "at_ms": int(time.time() * 1000),
                 "capture_active": True, "verification_active": True,
                 "beam_os_pid": 123, "memory_quota": 2_147_483_648}
        value["capture_progress"] = {key: 1 for key in
            ("frames", "durable_sequence", "durable_sample", "last_frame_us", "maximum_frame_us")}
        for key in ("playback_slots", "verification_jobs", "beam_process_bytes", "beam_binary_bytes",
                    "beam_total_bytes", "beam_process_count", "beam_port_count", "mailbox_messages"):
            value[key] = 1
        with patch.object(DRIVER, "private_json", side_effect=[DRIVER.InputChanged("race"), value]) as read:
            self.assertEqual(DRIVER.probe(Path("unused")), value)
            self.assertEqual(read.call_count, 2)
        with patch.object(DRIVER, "private_json", side_effect=DRIVER.MeasurementError("unsafe")) as read:
            with self.assertRaises(DRIVER.MeasurementError):
                DRIVER.probe(Path("unused"))
            self.assertEqual(read.call_count, 1)


if __name__ == "__main__":
    unittest.main()

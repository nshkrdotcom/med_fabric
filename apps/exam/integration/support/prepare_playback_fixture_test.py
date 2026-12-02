#!/usr/bin/env python3
"""Bootstrap boundary checks; PostgreSQL calls are mocked, never qualification."""
from __future__ import annotations

import argparse
import contextlib
import hashlib
import io
import json
import os
from pathlib import Path
import shutil
import tempfile
import unittest
from unittest.mock import patch

import prepare_playback_fixture as SETUP


class BootstrapTests(unittest.TestCase):
    url = "postgres://fixture:private%24value@127.0.0.1:54321/owned_admin"
    identity = {"version": 180001, "system_identifier": "123456789"}

    def state(self):
        return {"schema": "medfabric.playback-fixture-setup.v1", "uid": os.geteuid(),
                "database": "mfa12_" + "a" * 24, "cluster": self.identity,
                "admin_url_sha256": hashlib.sha256(self.url.encode()).hexdigest(),
                "database_oid": 42, "created_database": True}

    def test_connection_is_local_and_credential_arguments_are_separate(self):
        with patch.dict(os.environ, {"PGOPTIONS": "unrelated", "PGSERVICE": "unrelated"}):
            parsed, env = SETUP.connection(self.url)
        self.assertEqual(parsed.path, "/owned_admin")
        self.assertEqual(env["PGPASSWORD"], "private$value")
        self.assertEqual(env["PGPORT"], "54321")
        self.assertNotIn("PGOPTIONS", env)
        self.assertNotIn("PGSERVICE", env)
        for url in ("postgres://user@remote.invalid/data", self.url + "?options=unsafe",
                    self.url + "?sslmode=require", "https://localhost/data"):
            with self.subTest(url=url), self.assertRaises(SETUP.MeasurementError):
                SETUP.connection(url)

    def test_cleanup_refuses_changed_cluster_oid_and_unacknowledged_creation(self):
        for change in ("cluster", "oid", "unacknowledged"):
            with self.subTest(change=change), tempfile.TemporaryDirectory() as temporary:
                directory = Path(temporary)
                state = self.state()
                if change == "unacknowledged":
                    state["created_database"] = False
                    state["database_oid"] = None
                SETUP.write_private(directory / "setup.json", state)
                identity = dict(self.identity)
                if change == "cluster":
                    identity["system_identifier"] = "987654321"
                with patch.object(SETUP, "cluster", return_value=identity), \
                     patch.object(SETUP, "sql", return_value="43") as sql:
                    with self.assertRaises(SETUP.MeasurementError):
                        SETUP.cleanup(argparse.Namespace(cleanup=str(directory)), self.url)
                    self.assertTrue(all(not call.args[1].startswith("DROP") for call in sql.call_args_list))

    def test_cleanup_drops_only_recorded_database_without_force(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            state = self.state()
            SETUP.write_private(directory / "setup.json", state)
            with patch.object(SETUP, "cluster", return_value=self.identity), \
                 patch.object(SETUP, "sql", side_effect=["42", ""]) as sql, \
                 contextlib.redirect_stdout(io.StringIO()):
                SETUP.cleanup(argparse.Namespace(cleanup=str(directory)), self.url)
            self.assertEqual(sql.call_args_list[1].args[1], 'DROP DATABASE "' + state["database"] + '"')
            cleanup = SETUP.private_json(directory / "cleanup.json")
            self.assertFalse(cleanup["created_database"])
            self.assertEqual(cleanup["removed_database_oid"], 42)
            self.assertTrue((directory / "setup.json").exists())

    @unittest.skipUnless(shutil.which("openssl"), "actual OpenSSL required for certificate component")
    def test_fresh_config_has_real_private_credentials_and_recorded_database(self):
        with tempfile.TemporaryDirectory() as temporary:
            work = Path(temporary) / "case"
            args = argparse.Namespace(work=str(work), http_port=None, tls_port=None)
            with patch.object(SETUP, "cluster", return_value=self.identity), \
                 patch.object(SETUP, "sql", side_effect=["", "42"]) as sql, \
                 contextlib.redirect_stdout(io.StringIO()):
                SETUP.prepare(args, self.url)
            config = SETUP.private_json(work / "server.json")
            state = SETUP.private_json(work / "setup.json")
            self.assertTrue(state["created_database"])
            self.assertEqual(state["database_oid"], 42)
            self.assertEqual(sql.call_args_list[0].args[1],
                             'CREATE DATABASE "' + state["database"] + '" ENCODING \'UTF8\' TEMPLATE template0')
            self.assertIn("BEGIN CERTIFICATE", (work / "localhost.pem").read_text())
            for path in (work / "server.json", work / "setup.json", work / "localhost.key"):
                self.assertEqual(path.stat().st_mode & 0o777, 0o600)
            self.assertEqual(list((work / "evidence").iterdir()), [])
            self.assertEqual(config["artifact_dir"], str(work / "evidence" / "artifacts"))
            self.assertNotEqual(config["http_port"], config["tls_port"])
            self.assertEqual(config["devices"], [])
            self.assertEqual(config["encounters"][0]["clinician_actor"], "clinician")
            with self.assertRaises(SETUP.MeasurementError):
                SETUP.prepare(args, self.url)


if __name__ == "__main__":
    unittest.main()

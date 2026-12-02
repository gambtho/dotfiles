import contextlib
import importlib.util
import io
import json
import sys
import tempfile
import unittest
import urllib.error
from collections import Counter
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "tools/lane-worker/runtime-advisories.py"


def load_script():
    spec = importlib.util.spec_from_file_location("runtime_advisories", SCRIPT)
    if spec is None or spec.loader is None:
        raise AssertionError(f"cannot load {SCRIPT}")
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


def fake_binary(path: Path, output: str, *, exit_code: int = 0) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(
        "#!/bin/sh\n"
        f"printf '%s\\n' '{output}'\n"
        f"exit {exit_code}\n"
    )
    path.chmod(0o755)


class RuntimeDiscoveryTests(unittest.TestCase):
    def setUp(self):
        self.module = load_script()
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.home = Path(self.temp.name) / "home"
        self.tmp = Path(self.temp.name) / "tmp"
        self.home.mkdir()
        self.tmp.mkdir()

    def test_finds_all_supported_paths_and_queries_each_runtime_version_once(self):
        fake_binary(
            self.home / ".local/share/mise/installs/node/22.1.0/bin/node",
            "v22.1.0",
        )
        fake_binary(
            self.home / ".cache/ms-playwright/node/22.1.0/node",
            "v22.1.0",
        )
        fake_binary(self.home / ".venv/bin/python3", "Python 3.12.4")
        fake_binary(self.tmp / "npx-cache/node", "v20.11.1")
        (self.home / "notes.txt").write_text("untouched")

        calls = []

        def fake_osv(url, payload):
            calls.append(payload)
            if payload.get("version") == "22.1.0":
                return {
                    "vulns": [
                        {
                            "id": "BIT-node-test",
                            "aliases": ["CVE-2026-1000"],
                            "summary": "test issue",
                            "affected": [
                                {
                                    "package": {
                                        "ecosystem": "Bitnami",
                                        "name": "node",
                                    },
                                    "ranges": [
                                        {
                                            "events": [
                                                {"introduced": "22.0.0"},
                                                {"fixed": "22.1.1"},
                                            ]
                                        }
                                    ],
                                }
                            ],
                        }
                    ]
                }
            return {"vulns": []}

        report = self.module.scan_runtimes(
            (self.home, self.tmp), query=fake_osv, max_entries=10_000
        )

        self.assertEqual(report["status"], "flagged")
        self.assertEqual(report["counts"]["runtimes"], 4)
        self.assertEqual(report["counts"]["flagged"], 2)
        self.assertEqual(len(calls), 3)
        versions = Counter(call["version"] for call in calls)
        self.assertEqual(versions, {"22.1.0": 1, "20.11.1": 1, "3.12.4": 1})
        flagged = [item for item in report["runtimes"] if item["advisories"]]
        self.assertEqual(len(flagged), 2)
        self.assertTrue(all(item["fixed_versions"] == ["22.1.1"] for item in flagged))
        self.assertTrue(all(item["folder_size_bytes"] > 0 for item in report["runtimes"]))
        self.assertEqual((self.home / "notes.txt").read_text(), "untouched")

    def test_osv_failure_is_unknown_and_not_clean(self):
        fake_binary(self.home / ".local/bin/node", "v24.0.0")

        def unavailable(url, payload):
            raise urllib.error.URLError("offline")

        report = self.module.scan_runtimes(
            (self.home,), query=unavailable, max_entries=1000
        )

        self.assertEqual(report["status"], "unknown")
        self.assertEqual(report["counts"]["unknown"], 1)
        runtime = report["runtimes"][0]
        self.assertEqual(runtime["advisory_status"], "unknown")
        self.assertIn("offline", runtime["advisory_error"])

    def test_unreadable_version_is_reported_as_unknown(self):
        fake_binary(self.home / "node", "bad", exit_code=1)

        report = self.module.scan_runtimes(
            (self.home,), query=lambda url, payload: {"vulns": []}, max_entries=1000
        )

        self.assertEqual(report["status"], "unknown")
        self.assertTrue(any("--version exited 1" in item for item in report["skipped"]))
        self.assertEqual(report["counts"]["runtimes"], 0)

    def test_scan_cap_is_reported_before_full_coverage_is_claimed(self):
        for index in range(4):
            fake_binary(self.home / f"directory-{index}/node", "v22.0.0")

        report = self.module.scan_runtimes(
            (self.home,), query=lambda url, payload: {"vulns": []}, max_entries=1
        )

        self.assertEqual(report["status"], "unknown")
        self.assertTrue(any("entry limit" in item for item in report["skipped"]))
        self.assertEqual(report["counts"]["runtimes"], 0)

    def test_json_mode_has_machine_readable_paths_and_skip_details(self):
        fake_binary(self.home / ".cache/uv/node", "v20.0.0")
        fake_binary(self.tmp / "python3", "Python 3.11.9")
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            status = self.module.main(
                ["--json"],
                roots=(self.home, self.tmp),
                query=lambda url, payload: {"vulns": []},
                max_entries=10_000,
            )

        self.assertEqual(status, 0)
        payload = json.loads(output.getvalue())
        self.assertEqual(payload["status"], "clean")
        self.assertEqual(payload["counts"]["runtimes"], 2)
        self.assertEqual(payload["skipped"], [])
        self.assertEqual(
            {Path(item["path"]).name for item in payload["runtimes"]},
            {"node", "python3"},
        )


if __name__ == "__main__":
    unittest.main()

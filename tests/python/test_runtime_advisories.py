import contextlib
import importlib.util
import io
import json
import os
import sys
import tempfile
import time
import unittest
import urllib.error
from collections import Counter
from pathlib import Path
from unittest import mock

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


class RuntimeSourceTests(unittest.TestCase):
    def test_mise_python_uses_python_release_tags(self):
        module = load_script()
        with mock.patch.object(
            module,
            "get_json",
            return_value=[{"name": "v3.14.5"}, {"name": "v3.14.4"}],
        ):
            versions = module.available_source_versions("mise", "python")

        self.assertEqual(versions, ["3.14.4", "3.14.5"])

    def test_uv_python_index_excludes_prerelease_assets(self):
        module = load_script()
        with mock.patch.object(
            module,
            "get_json",
            return_value=[
                {
                    "assets": [
                        {"name": "cpython-3.14.0rc2-x86_64.tar.gz"},
                        {"name": "cpython-3.14.0+20250101-x86_64.tar.gz"},
                    ]
                }
            ],
        ):
            versions = module.available_source_versions("uv-python", "python", 5)

        self.assertEqual(versions, ["3.14.0"])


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
            (self.home, self.tmp),
            query=fake_osv,
            release_lookup=lambda source, kind, timeout: ["22.1.1"],
            max_entries=10_000,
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

    def test_expired_scan_deadline_skips_release_lookup(self):
        runtime = {
            "runtime": "node",
            "version": "22.1.0",
            "source": "mise",
            "fixed_versions": ["22.1.1"],
        }

        verdict = self.module.newer_build_verdict(
            runtime,
            lambda source, kind, timeout: self.fail("expired scan must not use the network"),
            time.monotonic() - 1,
            {},
        )

        self.assertEqual(verdict["status"], "unknown")
        self.assertEqual(verdict["reason"], "scan time limit reached")

    def test_prunes_non_runtime_trees_but_keeps_playwright_runtime_cache(self):
        fake_binary(self.home / "project/node_modules/node", "v99.0.0")
        fake_binary(self.home / "go/pkg/mod/example/node", "v99.0.0")
        fake_binary(self.home / ".cache/uv/archive-v0/pkg/node", "v99.0.0")
        fake_binary(self.home / ".cache/ms-playwright/node/22.1.0/node", "v22.1.0")

        report = self.module.scan_runtimes(
            (self.home,), query=lambda url, payload: {"vulns": []}, max_entries=500
        )

        self.assertEqual(report["status"], "clean")
        self.assertEqual(report["counts"]["runtimes"], 1)
        self.assertIn("ms-playwright", report["runtimes"][0]["path"])
        self.assertGreaterEqual(report["counts"]["pruned_directories"], 3)

    def test_keeps_runtime_binaries_bundled_below_npx_node_modules(self):
        fake_binary(
            self.home / ".npm/_npx/deadbeef/node_modules/example/bin/node",
            "v22.1.0",
        )

        report = self.module.scan_runtimes(
            (self.home,), query=lambda url, payload: {"vulns": []}, max_entries=500
        )

        self.assertEqual(report["counts"]["runtimes"], 1)
        self.assertIn("/_npx/", report["runtimes"][0]["path"])

    def test_keeps_playwright_runtime_bundled_inside_a_venv(self):
        venv = self.home / "project/.venv"
        venv.mkdir(parents=True)
        (venv / "pyvenv.cfg").write_text("home = /python\n")
        fake_binary(
            venv / "lib/python3.12/site-packages/playwright/driver/node",
            "v22.1.0",
        )

        report = self.module.scan_runtimes(
            (self.home,), query=lambda url, payload: {"vulns": []}, max_entries=500
        )

        self.assertEqual(report["counts"]["runtimes"], 1)
        self.assertEqual(report["runtimes"][0]["source"], "playwright")

    def test_prunes_manager_shims_and_ignores_empty_venv_wrappers(self):
        fake_binary(self.home / ".local/share/mise/shims/node", "v26.5.0")
        wrapper = self.tmp / "review-venv/bin/python"
        wrapper.parent.mkdir(parents=True)
        (wrapper.parent.parent / "pyvenv.cfg").write_text("home = /python\n")
        wrapper.write_text("#!/bin/sh\n")
        wrapper.chmod(0o755)

        report = self.module.scan_runtimes(
            (self.home, self.tmp), query=lambda url, payload: {"vulns": []}, max_entries=500
        )

        self.assertEqual(report["status"], "clean")
        self.assertEqual(report["counts"]["runtimes"], 0)
        self.assertEqual(report["skipped"], [])
        self.assertGreaterEqual(report["counts"]["pruned_directories"], 1)

    def test_lane_node_launcher_is_attributed_to_the_selected_mise_runtime(self):
        target = self.home / ".local/share/mise/installs/node/26.5.0/bin/node"
        fake_binary(target, "v26.5.0")
        data = self.home / "custom data"
        launcher = data / "lane-worker/node/node"
        launcher.parent.mkdir(parents=True)
        launcher.write_text(
            "#!/bin/sh\n"
            f"if [ \"$1\" = -p ]; then printf '%s\\n' '{target}'; "
            f"else exec '{target}' \"$@\"; fi\n"
        )
        launcher.chmod(0o755)
        link = self.home / ".local/bin/node"
        link.parent.mkdir(parents=True)
        link.symlink_to(launcher)

        with mock.patch.dict(os.environ, {"XDG_DATA_HOME": str(data)}):
            report = self.module.scan_runtimes(
                (self.home,), query=lambda url, payload: {"vulns": []}, max_entries=500
            )

        self.assertEqual(report["counts"]["runtimes"], 1)
        runtime = report["runtimes"][0]
        self.assertEqual(runtime["path"], str(target))
        self.assertEqual(runtime["source"], "mise")
        self.assertIn(str(link), runtime["paths"])

    def test_distro_owned_runtime_is_reported_without_an_upstream_query(self):
        target = self.home / "system/python3.12"
        fake_binary(target, "Python 3.12.3")
        link = self.home / ".local/bin/python3"
        link.parent.mkdir(parents=True)
        link.symlink_to(target)

        report = self.module.scan_runtimes(
            (self.home,),
            query=lambda url, payload: self.fail("distro runtimes must not be queried"),
            package_owner=lambda path: (
                "python3.12-minimal",
                "3.12.3-0ubuntu0.24.04.1",
            ),
            max_entries=500,
        )

        self.assertEqual(report["status"], "clean")
        self.assertEqual(report["counts"]["runtimes"], 1)
        self.assertEqual(report["counts"]["distro_managed"], 1)
        runtime = report["runtimes"][0]
        self.assertEqual(runtime["advisory_status"], "distro-managed")
        self.assertEqual(runtime["package"], "python3.12-minimal")
        self.assertEqual(runtime["package_version"], "3.12.3-0ubuntu0.24.04.1")
        self.assertNotIn(".local/bin", runtime["path"])

    def test_multiple_venv_symlinks_are_grouped_under_their_canonical_python(self):
        target = self.home / ".local/share/uv/python/cpython-3.11.18/bin/python3.11"
        fake_binary(target, "Python 3.11.18")
        for name in ("project-a/.venv", "project-b/venv"):
            venv = self.home / name
            (venv / "bin").mkdir(parents=True)
            (venv / "pyvenv.cfg").write_text("home = /python\n")
            (venv / "bin/python").symlink_to(target)
            (venv / "bin/python3").symlink_to(target)

        report = self.module.scan_runtimes(
            (self.home,), query=lambda url, payload: {"vulns": []}, max_entries=500
        )

        self.assertEqual(report["counts"]["runtimes"], 1)
        runtime = report["runtimes"][0]
        self.assertEqual(runtime["venv_count"], 2)
        self.assertEqual(len(runtime["venv_folders"]), 2)
        self.assertEqual(runtime["alias_count"], 4)
        self.assertEqual(Path(runtime["path"]), target)

    def test_flagged_runtime_reports_an_available_fix_from_its_source(self):
        fake_binary(
            self.home / ".local/share/mise/installs/node/22.1.0/bin/node",
            "v22.1.0",
        )

        def fixed_osv(url, payload):
            return {
                "vulns": [
                    {
                        "id": "BIT-node-fix",
                        "summary": "fixed runtime issue",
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
                    },
                    {
                        "id": "BIT-node-fix-later",
                        "summary": "later runtime fix",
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
                                            {"fixed": "22.2.0"},
                                        ]
                                    }
                                ],
                            }
                        ],
                    },
                ]
            }

        report = self.module.scan_runtimes(
            (self.home,),
            query=fixed_osv,
            release_lookup=lambda source, kind, timeout: [
                "22.1.0",
                "22.1.1",
                "22.2.0",
                "24.0.0",
            ],
            max_entries=500,
        )

        runtime = report["runtimes"][0]
        self.assertEqual(runtime["source"], "mise")
        self.assertEqual(
            runtime["newer_build"],
            {
                "status": "available",
                "version": "22.2.0",
                "source": "mise",
                "reason": "source has a build at or above all listed fixed versions",
            },
        )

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

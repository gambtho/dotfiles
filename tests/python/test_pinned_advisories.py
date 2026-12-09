import importlib.util
import io
import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "libexec/check_pinned_advisories.py"
spec = importlib.util.spec_from_file_location("check_pinned_advisories", SCRIPT)
assert spec is not None and spec.loader is not None
advisories = importlib.util.module_from_spec(spec)
sys.modules["check_pinned_advisories"] = advisories
spec.loader.exec_module(advisories)


class PinDiscoveryTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        (self.root / "config/mise").mkdir(parents=True)
        (self.root / "config").mkdir(exist_ok=True)
        (self.root / "ai/pi").mkdir(parents=True)
        (self.root / ".github/workflows").mkdir(parents=True)
        (self.root / "config/mise/config.toml").write_text("""
[tools]
node = "26.5.0"
"npm:@biomejs/biome" = { version = "2.5.15", npm_args = "--ignore-scripts" }
""")
        (self.root / "config/versions.env").write_text("""
PREZTO_REF=abc123
AZURE_CLI_VERSION=2.93.0
""")
        (self.root / "ai/pi/settings.json").write_text(
            json.dumps(
                {
                    "packages": [
                        "npm:pi-web-access",
                        "npm:@gotgenes/pi-permission-system@43.0.0",
                        "git:github.com/gambtho/gambtho-skills@v0.3.12",
                    ]
                }
            )
        )
        (self.root / ".github/workflows/check.yml").write_text("""
steps:
  - uses: actions/checkout@v4
  - uses: ./local-action
""")

    def test_discovers_supported_exact_pins_without_machine_specific_paths(self):
        pins, unchecked = advisories.discover_pins(self.root)
        self.assertEqual(unchecked, [])
        rendered = {(pin.kind, pin.name, pin.version) for pin in pins}

        self.assertIn(("runtime", "node", "26.5.0"), rendered)
        self.assertIn(("npm", "@biomejs/biome", "2.5.15"), rendered)
        self.assertIn(("npm", "@gotgenes/pi-permission-system", "43.0.0"), rendered)
        self.assertIn(("pypi", "azure-cli", "2.93.0"), rendered)
        self.assertIn(("github-actions", "actions/checkout", "v4"), rendered)
        self.assertIn(("git", "gambtho/gambtho-skills", "v0.3.12"), rendered)
        self.assertIn(("commit", "prezto", "abc123"), rendered)
        self.assertNotIn(("github-actions", "./local-action", ""), rendered)

    def test_rejects_unknown_mise_pin_instead_of_silently_missing_it(self):
        (self.root / "config/mise/config.toml").write_text("""
[tools]
future-tool = "1.2.3"
""")
        with self.assertRaisesRegex(ValueError, "no OSV mapping for future-tool"):
            advisories.discover_pins(self.root)

    def test_rejects_unknown_version_variable_instead_of_silently_missing_it(self):
        with (self.root / "config/versions.env").open("a") as manifest:
            manifest.write("FUTURE_TOOL_VERSION=1.2.3\n")
        with self.assertRaisesRegex(ValueError, "no OSV mapping for FUTURE_TOOL_VERSION"):
            advisories.discover_pins(self.root)

    def test_scan_reports_pins_with_no_source_without_querying_them(self):
        manifest = "config/versions.env"
        mise = "config/mise/config.toml"
        with (self.root / manifest).open("a") as versions:
            versions.write("REX_VERSION=1.2.3\nAGY_VERSION=4.5.6\n")
        with (self.root / mise).open("a") as config:
            config.write('vendor-tool = "7.8.9"\n')
        discover = advisories.discover_pins
        with (
            mock.patch.dict(
                advisories.NO_ADVISORY_SOURCE, {(mise, "vendor-tool"): "No OSV source."}
            ),
            mock.patch.object(
                advisories, "discover_pins", side_effect=lambda: discover(self.root)
            ),
            mock.patch.object(advisories, "post_json", return_value={}) as post,
            mock.patch("sys.stdout", new_callable=io.StringIO) as output,
        ):
            self.assertEqual(advisories.main([]), 0)
        report = json.loads(output.getvalue())
        self.assertEqual(
            [(pin["source"], pin["name"], pin["version"]) for pin in report["unchecked"]],
            [
                (mise, "vendor-tool", "7.8.9"),
                (manifest, "AGY_VERSION", "4.5.6"),
                (manifest, "REX_VERSION", "1.2.3"),
            ],
        )
        for pin in report["unchecked"]:
            self.assertTrue(pin["reason"])
        self.assertGreater(post.call_count, 0)
        self.assertEqual(report["pins"], post.call_count)
        queried_versions = {call.args[1].get("version") for call in post.call_args_list}
        self.assertTrue(queried_versions.isdisjoint({"1.2.3", "4.5.6", "7.8.9"}))


class RepositoryPinCoverageTests(unittest.TestCase):
    def test_all_tracked_pins_have_an_osv_mapping_or_no_source_reason(self):
        # The PR's python-test leg checks the real inventory without using OSV.
        advisories.discover_pins(ROOT)


class AdvisoryTests(unittest.TestCase):
    def test_node_2650_is_reported_with_alias_and_fixed_version(self):
        pin = advisories.Pin("runtime", "node", "26.5.0", "Bitnami", "node")
        response = {
            "id": "BIT-node-2026-111497",
            "aliases": ["CVE-2026-111497"],
            "summary": "Node.js Brotli decoder RCE",
            "affected": [
                {
                    "package": {"ecosystem": "Bitnami", "name": "node"},
                    "ranges": [
                        {
                            "events": [
                                {"introduced": "26.0.0"},
                                {"fixed": "26.12.1"},
                            ]
                        }
                    ],
                }
            ],
        }
        with mock.patch.object(
            advisories, "post_json", return_value={"vulns": [response]}
        ):
            findings = advisories.scan_pins([pin])

        self.assertEqual(len(findings), 1)
        self.assertEqual(findings[0].advisory, "CVE-2026-111497")
        self.assertEqual(findings[0].fixed, "26.12.1")
        self.assertIn("config/mise/config.toml", findings[0].sources)

    def test_clean_scan_has_no_findings_and_makes_no_issue_request(self):
        pin = advisories.Pin("runtime", "node", "26.12.1", "Bitnami", "node")
        with (
            mock.patch.object(advisories, "post_json", return_value={}),
            mock.patch.object(advisories, "request_json") as request,
        ):
            findings = advisories.scan_pins([pin])
            advisories.publish_issue(findings, "owner/repo", "token")

        self.assertEqual(findings, [])
        request.assert_not_called()


class IssuePublicationTests(unittest.TestCase):
    finding = advisories.Finding(
        pin_name="node",
        version="26.5.0",
        advisory="CVE-2026-111497",
        summary="Node.js Brotli decoder RCE",
        fixed="26.12.1",
        sources=["config/mise/config.toml"],
    )
    owned = {
        "number": 42,
        "title": advisories.ISSUE_TITLE,
        "user": {"login": "github-actions[bot]"},
        "body": f"{advisories.ISSUE_MARKER}\n\nExisting report",
    }
    unowned = [
        {**owned, "number": 41, "body": "Old report without an ownership marker"},
        {**owned, "number": 40, "user": {"login": "someone"}},
        {**owned, "number": 39, "pull_request": {}},
    ]

    def test_findings_update_only_the_marked_workflow_issue(self):
        with mock.patch.object(
            advisories,
            "request_json",
            side_effect=[
                [*self.unowned, self.owned],
                {"html_url": "https://example.test/42"},
            ],
        ) as request:
            result = advisories.publish_issue([self.finding], "owner/repo", "token")

        self.assertEqual(result, "https://example.test/42")
        self.assertEqual(request.call_count, 2)
        update = request.call_args_list[1]
        self.assertEqual(
            update.args, ("PATCH", f"{advisories.GITHUB_API}/repos/owner/repo/issues/42")
        )
        body = update.kwargs["payload"]["body"]
        self.assertEqual(body.splitlines()[0], advisories.ISSUE_MARKER)
        self.assertIn("CVE-2026-111497", body)
        self.assertIn("26.12.1", body)

    def test_findings_create_a_marked_issue_if_no_owned_issue_exists(self):
        with mock.patch.object(
            advisories, "request_json", side_effect=[self.unowned, {}]
        ) as request:
            advisories.publish_issue([self.finding], "owner/repo", "token")

        self.assertEqual(request.call_count, 2)
        create = request.call_args_list[1]
        self.assertEqual(
            create.args, ("POST", f"{advisories.GITHUB_API}/repos/owner/repo/issues")
        )
        payload = create.kwargs["payload"]
        self.assertEqual(payload["title"], advisories.ISSUE_TITLE)
        self.assertEqual(payload["body"].splitlines()[0], advisories.ISSUE_MARKER)

    def test_findings_leave_multiple_marked_workflow_issues_untouched(self):
        first_page = [self.owned, *({"number": n} for n in range(100, 199))]
        with mock.patch.object(
            advisories,
            "request_json",
            side_effect=[first_page, [{**self.owned, "number": 43}]],
        ) as request:
            with self.assertRaisesRegex(ValueError, "multiple open issues"):
                advisories.publish_issue([self.finding], "owner/repo", "token")

        self.assertEqual(request.call_count, 2)
        for page, call in enumerate(request.call_args_list, 1):
            self.assertEqual(call.args[0], "GET")
            self.assertTrue(call.args[1].endswith(f"&page={page}"))


class WorkflowTests(unittest.TestCase):
    def test_weekly_workflow_is_manual_and_uses_only_github_token(self):
        workflow = (ROOT / ".github/workflows/pinned-advisories.yml").read_text()
        self.assertIn("schedule:", workflow)
        self.assertIn("workflow_dispatch:", workflow)
        self.assertIn("issues: write", workflow)
        self.assertIn("GITHUB_TOKEN", workflow)
        self.assertNotIn("PAT", workflow)


if __name__ == "__main__":
    unittest.main()

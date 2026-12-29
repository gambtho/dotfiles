import dataclasses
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
STARSHIP_VERSION=v1.28.1
AZURE_CLI_VERSION=2.93.0
""")
        (self.root / "ai/pi/settings.json").write_text(
            json.dumps(
                {
                    "packages": [
                        "npm:pi-web-access",
                        "npm:@gotgenes/pi-permission-system@43.0.0",
                        "git:github.com/gambtho/gambtho-skills@v0.3.13",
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
        self.assertIn(("git", "gambtho/gambtho-skills", "v0.3.13"), rendered)
        self.assertIn(("artifact", "starship", "v1.28.1"), rendered)
        self.assertNotIn(("github-actions", "./local-action", ""), rendered)

    def test_go_channel_and_artifact_share_the_exact_osv_query(self):
        with (self.root / "config/mise/config.toml").open("a") as config:
            config.write('go = "1.26"\n')
        with (self.root / "config/versions.env").open("a") as manifest:
            manifest.write("GO_VERSION=1.26.11\n")

        pins, _ = advisories.discover_pins(self.root)
        go = [pin for pin in pins if pin.package == "stdlib"]
        self.assertEqual(len(go), 1)
        self.assertEqual(
            go[0].sources, ("config/mise/config.toml", "config/versions.env")
        )
        with mock.patch.object(advisories, "post_json", return_value={}) as post:
            advisories.scan_pins(go)
        post.assert_called_once_with(
            advisories.OSV_QUERY,
            {"package": {"ecosystem": "Go", "name": "stdlib"}, "version": "1.26.11"},
        )

    def test_go_channel_rejects_a_missing_or_incompatible_artifact_patch(self):
        with (self.root / "config/mise/config.toml").open("a") as config:
            config.write('go = "1.26"\n')
        for version in (None, "1.27.1", "1.26", "1.26.12rc1"):
            with self.subTest(version=version):
                file = self.root / "config/versions.env"
                file.write_text(f"GO_VERSION={version}\n" if version else "")
                with self.assertRaisesRegex(ValueError, "needs a matching GO_VERSION patch"):
                    advisories.discover_pins(self.root)

    def test_temurin_build_is_scanned_as_its_java_patch_version(self):
        config = self.root / "config/mise/config.toml"
        for patch in ("25.0.5", "25.0.5.1"):
            with self.subTest(patch=patch):
                config.write_text(f'[tools]\njava = "temurin-{patch}+8.0.LTS"\n')
                pins, _ = advisories.discover_pins(self.root)
                self.assertIn(
                    advisories.Pin("runtime", "java", patch, "Bitnami", "java"), pins
                )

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
            findings, exceptions = advisories.scan_pins([pin])

        self.assertEqual(exceptions, [])
        self.assertEqual(len(findings), 1)
        self.assertEqual(findings[0].advisory, "CVE-2026-111497")
        self.assertEqual(findings[0].fixed, "26.12.1")
        self.assertIn("config/mise/config.toml", findings[0].sources)

    def test_clean_scan_has_no_findings_and_opens_no_issue(self):
        pin = advisories.Pin("runtime", "node", "26.12.1", "Bitnami", "node")
        with (
            mock.patch.object(advisories, "post_json", return_value={}),
            mock.patch.object(advisories, "request_json", return_value=[]) as request,
        ):
            findings, exceptions = advisories.scan_pins([pin])
            new = advisories.publish_issue(findings, "owner/repo", "token")

        self.assertEqual(findings, [])
        self.assertEqual(exceptions, [])
        self.assertEqual(new, [])
        self.assertEqual([call.args[0] for call in request.call_args_list], ["GET"])

    def test_a_probe_cannot_update_the_issue(self) -> None:
        with (
            mock.patch.object(advisories, "scan_pins") as scan,
            mock.patch.object(advisories, "publish_issue") as publish,
            mock.patch("sys.stderr", new_callable=io.StringIO),
            self.assertRaises(SystemExit) as stopped,
        ):
            advisories.main(["--probe", "node=24.0.0", "--github-issue"])
        self.assertEqual(stopped.exception.code, 2)
        scan.assert_not_called()
        publish.assert_not_called()

    def test_cli_reports_exact_exceptions_without_publishing_them(self):
        client = advisories.Pin(
            "artifact", "kubernetes", "v1.37.4", "Go", "k8s.io/kubernetes"
        )
        next_client = advisories.Pin(
            "artifact", "kubernetes", "v1.37.5", "Go", "k8s.io/kubernetes"
        )
        server = {"id": "GO-2025-3547", "aliases": ["CVE-2024-7598"]}
        another = {"id": "GO-unrelated"}
        with (
            mock.patch.object(
                advisories, "discover_pins", return_value=([client, next_client], [])
            ),
            mock.patch.object(
                advisories, "post_json", return_value={"vulns": [server, another]}
            ),
            mock.patch.object(
                advisories, "publish_issue", side_effect=lambda findings, *_: findings
            ) as publish,
            mock.patch.dict(
                "os.environ", {"GITHUB_TOKEN": "token", "GITHUB_REPOSITORY": "owner/repo"}
            ),
            mock.patch("sys.stdout", new_callable=io.StringIO) as output,
        ):
            self.assertEqual(advisories.main(["--github-issue"]), 1)
        report = json.loads(output.getvalue())
        self.assertEqual(len(report["exceptions"]), 1)
        exception = report["exceptions"][0]
        self.assertEqual(exception["pin_name"], "kubernetes")
        self.assertEqual(exception["version"], "v1.37.4")
        self.assertEqual(exception["advisory"], "CVE-2024-7598")
        self.assertIn("kube-apiserver", exception["reason"])
        findings, _, _ = publish.call_args.args
        self.assertEqual(
            {(finding.version, finding.advisory) for finding in findings},
            {
                ("v1.37.5", "CVE-2024-7598"),
                ("v1.37.5", "GO-unrelated"),
                ("v1.37.4", "GO-unrelated"),
            },
        )

    def test_python_exception_expires_on_stable_publication(self):
        pin = advisories.Pin("runtime", "python", "3.15.3", "Bitnami", "python")
        fixed_ids = {
            "CVE-2026-103995",
            "CVE-2026-107784",
            "CVE-2026-115559",
            "CVE-2026-115791",
            "CVE-2026-116566",
            "CVE-2026-16052",
        }
        no_fix_id = "CVE-2026-19552"
        affected = {
            "package": {"ecosystem": "Bitnami", "name": "python"},
            "ranges": [{"events": [{"introduced": "0"}, {"fixed": "3.16.0"}]}],
        }
        vulns = [
            {"id": advisory, "affected": [affected]} for advisory in sorted(fixed_ids)
        ] + [{"id": no_fix_id}]
        stable = {"name": "Python 3.16.0", "is_published": True, "pre_release": False}
        preview = {**stable, "name": "Python 3.16.0rc1", "pre_release": True}
        for releases, expected_exit in (
            ([], 0),
            ([preview, {**stable, "is_published": False}], 0),
            ([preview, stable], 1),
        ):
            with (
                self.subTest(releases=releases),
                mock.patch.object(
                    advisories, "discover_pins", return_value=([pin], [])
                ),
                mock.patch.object(
                    advisories, "post_json", return_value={"vulns": vulns}
                ),
                mock.patch.object(
                    advisories.urllib.request,
                    "urlopen",
                    return_value=io.BytesIO(json.dumps(releases).encode()),
                ) as fetch,
                mock.patch("sys.stdout", new_callable=io.StringIO) as output,
            ):
                self.assertEqual(advisories.main([]), expected_exit)
                report = json.loads(output.getvalue())
            fetch.assert_called_once_with(
                "https://www.python.org/api/v2/downloads/release/?name=Python+3.16.0",
                timeout=20,
            )
            visible, empty = (
                ("findings", "exceptions") if expected_exit else ("exceptions", "findings")
            )
            self.assertEqual(report[empty], [])
            self.assertEqual(
                {row["advisory"] for row in report[visible]}, fixed_ids | {no_fix_id}
            )
            if not expected_exit:
                reasons = {row["advisory"]: row["reason"] for row in report[visible]}
                self.assertIn("OSV lists no fixed version", reasons[no_fix_id])
                for advisory in fixed_ids:
                    self.assertIn("OSV lists 3.16.0 as fixed", reasons[advisory])
                for reason in reasons.values():
                    self.assertIn("Expires when Python 3.16.0", reason)

    def test_python_exception_does_not_cover_other_versions_or_fix_statuses(self):
        cases = (
            ("3.15.3", "CVE-2026-103995"),  # OSV no longer lists the expected fix.
            ("3.15.3", "CVE-unrelated"),
            ("3.15.4", "CVE-2026-19552"),  # Matching ID and fix status, newer pin.
        )
        for version, advisory in cases:
            pin = advisories.Pin("runtime", "python", version, "Bitnami", "python")
            with (
                self.subTest(version=version, advisory=advisory),
                mock.patch.object(
                    advisories, "post_json", return_value={"vulns": [{"id": advisory}]}
                ),
                mock.patch.object(advisories, "python_release_published") as fetch,
            ):
                findings, exceptions = advisories.scan_pins([pin])
                self.assertEqual([finding.advisory for finding in findings], [advisory])
                self.assertEqual(exceptions, [])
                fetch.assert_not_called()

    def test_python_exception_fails_closed_on_invalid_release_metadata(self):
        with (
            mock.patch.object(
                advisories.urllib.request,
                "urlopen",
                return_value=io.BytesIO(b'{"error":"unknown"}'),
            ),
            self.assertRaisesRegex(ValueError, "cannot verify advisory expiry"),
        ):
            advisories.python_release_published("3.16.0")

    def test_python_findings_without_a_patch_in_the_pinned_minor_explain_why(self):
        for fixed, expected in (
            ("3.15.0", "OSV lists a fix in 3.15.0, but not in Python 3.14."),
            ("not listed", "OSV lists no fixed version for this pin."),
            ("3.14.12", None),
        ):
            with self.subTest(fixed=fixed):
                finding = advisories.Finding(
                    "python", "3.14.11", "BIT-python-test", "summary", fixed, []
                )
                self.assertEqual(finding.report().get("reason"), expected)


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

        self.assertEqual(result, [self.finding])
        self.assertEqual(request.call_count, 2)
        update = request.call_args_list[1]
        self.assertEqual(
            update.args, ("PATCH", f"{advisories.GITHUB_API}/repos/owner/repo/issues/42")
        )
        body = update.kwargs["payload"]["body"]
        self.assertEqual(body.splitlines()[0], advisories.ISSUE_MARKER)
        self.assertIn("CVE-2026-111497", body)
        self.assertIn("26.12.1", body)

    def test_only_findings_missing_from_the_issue_are_new(self):
        other = dataclasses.replace(self.finding, advisory="CVE-2026-999999")
        listed = {**self.owned, "body": advisories.issue_body([self.finding])}
        for findings, new in (([self.finding], []), ([self.finding, other], [other])):
            with mock.patch.object(
                advisories, "request_json", side_effect=[[listed], {}]
            ):
                self.assertEqual(
                    advisories.publish_issue(findings, "owner/repo", "token"), new
                )

    def test_clean_scan_closes_the_owned_issue(self):
        with mock.patch.object(
            advisories, "request_json", side_effect=[[self.owned], {}]
        ) as request:
            self.assertEqual(advisories.publish_issue([], "owner/repo", "token"), [])
        self.assertEqual(request.call_args.kwargs["payload"], {"state": "closed"})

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

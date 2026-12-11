import sys
import unittest
from datetime import datetime, timezone
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "libexec"))
import check_agent_cli_drift as drift
import check_pinned_advisories as advisories


class ReleaseTest(unittest.TestCase):
    def test_npm_excludes_prereleases_deprecated_and_versions_above_latest(self):
        releases = ["1.0.0", "1.2.0", "1.10.0", "1.11.0", "1.9.0-rc.1"]
        response = {
            "dist-tags": {"latest": "1.10.0", "next": "1.11.0"},
            "versions": dict.fromkeys(releases, {}) | {"1.0.0": {"deprecated": "obsolete"}},
            "time": dict.fromkeys(releases, "2026-12-01T10:00:00Z"),
        }
        with patch.object(drift, "fetch", return_value=response):
            self.assertEqual(set(drift.npm_releases("@vendor/cli")), {"1.2.0", "1.10.0"})

    def test_scan_uses_numeric_order_and_seven_full_days(self):
        pins = dict.fromkeys((*drift.NPM, "AGY_VERSION"), "1.2.0")
        releases = {
            "1.9.0": "2026-12-02T00:00:00Z",
            "1.10.0": "2026-12-03T00:00:00Z",
            "1.11.0": "2026-12-03T00:00:01Z",
        }
        with (
            patch.object(drift, "npm_releases", return_value=releases),
            patch.object(drift, "agy_releases", return_value={"1.1.0": releases["1.9.0"]}),
        ):
            findings = drift.scan(pins, datetime(2026, 12, 10, tzinfo=timezone.utc))
        self.assertEqual([item[:4] for item in findings], [
            (name, "1.2.0", "1.10.0", "2026-12-03") for name, _ in drift.NPM.values()
        ])

    def test_weekly_issue_reports_an_antigravity_pin_behind(self):
        pins = dict.fromkeys((*drift.NPM, "AGY_VERSION"), "1.5.23")
        with (
            patch.object(drift, "npm_releases", return_value={"1.5.23": "2026-12-01T00:00:00Z"}),
            patch.object(drift, "agy_releases", return_value={"1.6.0": "2026-12-03T00:00:00Z"}),
        ):
            findings = drift.scan(pins, datetime(2026, 12, 10, tzinfo=timezone.utc))
        self.assertEqual([item[:4] for item in findings], [
            ("Antigravity", "1.5.23", "1.6.0", "2026-12-03"),
        ])
        with patch.object(drift, "find_open_issue", return_value=None), patch.object(drift, "request_json") as write:
            drift.sync_issue(findings, "owner/repo", "token")
        self.assertIn("| [Antigravity](", write.call_args.kwargs["payload"]["body"])

    def test_antigravity_uses_only_published_stable_releases(self):
        def release(tag, *, draft=False, prerelease=False):
            return {"tag_name": tag, "published_at": "2026-12-01T00:00:00Z",
                    "draft": draft, "prerelease": prerelease}

        with patch.object(drift, "fetch", return_value=[
            release("v1.5.0"), release("1.6.0", draft=True), release("v1.7.0", prerelease=True),
        ]):
            self.assertEqual(drift.agy_releases("token"), {"1.5.0": "2026-12-01T00:00:00Z"})


class IssueTest(unittest.TestCase):
    finding = ("Pi", "1.8.0", "1.9.1", "2026-12-10", "https://example.com/releases")
    owned = {"number": 42, "title": drift.TITLE, "body": drift.MARKER,
             "user": {"login": advisories.ISSUE_AUTHOR}}
    advisory = {**owned, "number": 43, "title": advisories.ISSUE_TITLE, "body": advisories.ISSUE_MARKER}
    issues = f"{drift.GITHUB_API}/repos/owner/repo/issues"

    def sync(self, findings, issues):
        with (
            patch.object(advisories, "request_json", return_value=issues),
            patch.object(drift, "request_json") as mutate,
        ):
            drift.sync_issue(findings, "owner/repo", "token")
        return mutate

    def test_creates_only_if_no_owned_issue(self):
        unowned = {**self.owned, "user": {"login": "someone"}}
        mutate = self.sync([self.finding], [unowned, self.advisory])
        self.assertEqual(mutate.call_args.args, ("POST", self.issues))
        self.assertEqual(mutate.call_args.kwargs["payload"]["title"], drift.TITLE)

    def test_updates_owned_issue_and_leaves_unchanged_body_alone(self):
        mutate = self.sync([self.finding], [self.owned, self.advisory])
        self.assertEqual(mutate.call_args.args, ("PATCH", f"{self.issues}/42"))
        body = mutate.call_args.kwargs["payload"]["body"]
        self.assertTrue(body.startswith(drift.MARKER + "\n"))
        self.assertIn("`1.8.0` | `1.9.1`", body)
        self.sync([self.finding], [{**self.owned, "body": body}]).assert_not_called()

    def test_closes_only_owned_issue_when_clean(self):
        mutate = self.sync([], [self.advisory, self.owned])
        mutate.assert_called_once_with("PATCH", f"{self.issues}/42", token="token",
                                       payload={"state": "closed", "state_reason": "completed"})
        self.sync([], [self.advisory]).assert_not_called()

    def test_lookup_refuses_duplicate_owned_issues(self):
        with self.assertRaisesRegex(ValueError, "multiple open issues"):
            self.sync([self.finding], [self.owned, {**self.owned, "number": 44}])

    def test_failed_scan_does_not_close_or_create_an_issue(self):
        with (
            patch.dict(drift.os.environ, {"GITHUB_TOKEN": "token", "GITHUB_REPOSITORY": "owner/repo"}),
            patch.object(drift, "scan", side_effect=OSError("upstream failed")),
            patch.object(drift, "sync_issue") as sync,
            patch.object(sys, "argv", ["check_agent_cli_drift.py", "--github-issue"]),
        ):
            self.assertEqual(drift.main(), 2)
        sync.assert_not_called()

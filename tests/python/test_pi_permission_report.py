import json
import os
import pathlib
import stat
import subprocess
import tempfile
import unittest


ROOT = pathlib.Path(__file__).resolve().parents[2]
REPORT = ROOT / "libexec" / "pi-permission-report"


class PermissionReportTest(unittest.TestCase):
    def run_report(self, log: pathlib.Path):
        return subprocess.run(
            [
                str(REPORT),
                "--log",
                str(log),
                "--now",
                "2026-11-28T12:00:00Z",
            ],
            check=True,
            capture_output=True,
            text=True,
        ).stdout

    def test_groups_recent_prompts_without_printing_payloads(self):
        with tempfile.TemporaryDirectory() as temporary:
            log = pathlib.Path(temporary) / "review.jsonl"
            rows = [
                {
                    "timestamp": "2026-11-28T10:00:00Z",
                    "event": "permission_request.waiting",
                    "requestId": "one",
                    "surface": "bash",
                    "matchedPattern": "git push*",
                    "command": "git push origin lane/task SECRET=token-value",
                },
                {
                    "timestamp": "2026-11-28T10:00:01Z",
                    "event": "permission_request.approved",
                    "requestId": "one",
                    "resolution": "approved",
                    "decidedBy": {"kind": "authorizer", "source": "lane-owned-operations"},
                },
                {
                    "timestamp": "2026-11-28T09:00:00Z",
                    "event": "permission_request.waiting",
                    "requestId": "two",
                    "surface": "bash",
                    "matchedPattern": "git push*",
                    "command": "git push origin main",
                },
                {
                    "timestamp": "2026-11-20T09:00:00Z",
                    "event": "permission_request.waiting",
                    "requestId": "old",
                    "surface": "bash",
                    "matchedPattern": "old-rule",
                },
            ]
            log.write_text("\n".join(json.dumps(row) for row in rows) + "\n")
            (log.parent / "config.json").write_text(
                json.dumps({"permissionReviewLog": True, "permission": {"bash": {"git push*": "ask"}}})
            )

            output = self.run_report(log)

        self.assertIn("Pi permission prompts: 1 in the last 7 days", output)
        self.assertIn("tool=bash rule=current:ask pattern=git push*", output)
        self.assertNotIn("authorizer=1", output)
        self.assertNotIn("token-value", output)
        self.assertNotIn("origin lane/task", output)
        self.assertNotIn("old-rule", output)

    def test_reports_surface_specific_action_when_pattern_is_ambiguous_globally(self):
        with tempfile.TemporaryDirectory() as temporary:
            log = pathlib.Path(temporary) / "review.jsonl"
            log.write_text(
                json.dumps(
                    {
                        "timestamp": "2026-11-28T10:00:00Z",
                        "event": "permission_request.waiting",
                        "requestId": "mcp",
                        "surface": "mcp",
                        "matchedPattern": "*",
                    }
                )
                + "\n"
            )
            (log.parent / "config.json").write_text(
                json.dumps(
                    {
                        "permissionReviewLog": True,
                        "permission": {"bash": {"*": "allow"}, "mcp": {"*": "ask"}},
                    }
                )
            )

            output = self.run_report(log)

        self.assertIn("tool=mcp rule=current:ask pattern=*", output)
        self.assertNotIn("<rule unavailable>", output)

    def test_reports_supported_scalar_permission_shorthand(self):
        with tempfile.TemporaryDirectory() as temporary:
            log = pathlib.Path(temporary) / "review.jsonl"
            log.write_text(
                json.dumps(
                    {
                        "timestamp": "2026-11-28T10:00:00Z",
                        "event": "permission_request.waiting",
                        "requestId": "mcp-scalar",
                        "surface": "mcp",
                        "matchedPattern": "*",
                    }
                )
                + "\n"
            )
            (log.parent / "config.json").write_text(
                json.dumps(
                    {
                        "permissionReviewLog": True,
                        "permission": {"bash": {"*": "allow"}, "mcp": "ask"},
                    }
                )
            )

            output = self.run_report(log)

        self.assertIn("tool=mcp rule=current:ask pattern=*", output)
        self.assertNotIn("<rule unavailable>", output)

    def test_pattern_named_action_does_not_replace_the_surface_map(self):
        with tempfile.TemporaryDirectory() as temporary:
            log = pathlib.Path(temporary) / "review.jsonl"
            log.write_text(
                json.dumps(
                    {
                        "timestamp": "2026-11-28T10:00:00Z",
                        "event": "permission_request.waiting",
                        "requestId": "mcp-action-pattern",
                        "surface": "mcp",
                        "matchedPattern": "*",
                    }
                )
                + "\n"
            )
            (log.parent / "config.json").write_text(
                json.dumps(
                    {
                        "permissionReviewLog": True,
                        "permission": {"mcp": {"*": "ask", "action": "deny"}},
                    }
                )
            )

            output = self.run_report(log)

        self.assertIn("tool=mcp rule=current:ask pattern=*", output)
        self.assertNotIn("rule=current:deny", output)

    def test_hardens_recent_owner_log_even_without_expired_rows(self):
        with tempfile.TemporaryDirectory() as temporary:
            log = pathlib.Path(temporary) / "review.jsonl"
            log.write_text(
                json.dumps(
                    {
                        "timestamp": "2026-11-28T10:00:00Z",
                        "event": "permission_request.waiting",
                        "requestId": "recent",
                        "surface": "bash",
                        "matchedPattern": "git push*",
                    }
                )
                + "\n"
            )
            log.chmod(0o644)
            (log.parent / "config.json").write_text(
                json.dumps({"permissionReviewLog": True, "permission": {"bash": {"git push*": "ask"}}})
            )

            self.run_report(log)
            mode = stat.S_IMODE(log.stat().st_mode)

        self.assertEqual(mode, 0o600)

    def test_retention_keeps_rows_newer_than_report_now(self):
        with tempfile.TemporaryDirectory() as temporary:
            log = pathlib.Path(temporary) / "review.jsonl"
            recent = {
                "timestamp": "2026-11-28T10:00:00Z",
                "event": "permission_request.waiting",
                "requestId": "recent",
                "surface": "bash",
                "matchedPattern": "git push*",
            }
            future = {**recent, "timestamp": "2026-11-29T10:00:00Z", "requestId": "future"}
            expired = {**recent, "timestamp": "2026-11-20T10:00:00Z", "requestId": "expired"}
            log.write_text("\n".join(json.dumps(row) for row in [recent, future, expired]) + "\n")
            (log.parent / "config.json").write_text(
                json.dumps({"permissionReviewLog": True, "permission": {"bash": {"git push*": "ask"}}})
            )

            self.run_report(log)
            retained = [json.loads(row) for row in log.read_text().splitlines()]

        self.assertEqual(retained, [recent, future])

    def test_prunes_expired_and_unparseable_rows_but_keeps_recent_shapes(self):
        with tempfile.TemporaryDirectory() as temporary:
            log = pathlib.Path(temporary) / "review.jsonl"
            recent = {
                "timestamp": "2026-11-28T10:00:00Z",
                "event": "permission_request.waiting",
                "requestId": "recent",
                "surface": "bash",
                "matchedPattern": "git push*",
                "command": "git push origin private-branch SECRET=token-value",
            }
            old = {
                "timestamp": "2026-11-20T10:00:00Z",
                "event": "permission_request.waiting",
                "requestId": "old",
                "surface": "bash",
                "matchedPattern": "old-rule",
                "command": "git push origin expired-branch SECRET=old-token",
            }
            log.write_text(json.dumps(recent) + "\n" + json.dumps(old) + "\n{broken\n")
            (log.parent / "config.json").write_text(
                json.dumps({"permissionReviewLog": True, "permission": {"bash": {"git push*": "ask"}}})
            )

            output = self.run_report(log)
            retained = log.read_text().splitlines()
            mode = stat.S_IMODE(log.stat().st_mode)
            owner = log.stat().st_uid

        self.assertIn("Pruned 2 expired or malformed review-log rows.", output)
        self.assertEqual([json.loads(row) for row in retained], [recent])
        self.assertEqual(mode, 0o600)
        self.assertEqual(owner, os.getuid())

    def test_prunes_recent_invalid_utf8_rows(self):
        with tempfile.TemporaryDirectory() as temporary:
            log = pathlib.Path(temporary) / "review.jsonl"
            log.write_bytes(
                b'{"timestamp":"2026-11-28T10:00:00Z","event":"permission_request.waiting",'
                b'"requestId":"\xff","surface":"bash","matchedPattern":"git push*"}\n'
            )
            (log.parent / "config.json").write_text(
                json.dumps({"permissionReviewLog": True, "permission": {"bash": {"git push*": "ask"}}})
            )

            output = self.run_report(log)
            retained = log.read_bytes()

        self.assertIn("Ignored malformed log lines: 1", output)
        self.assertIn("Pruned 1 expired or malformed review-log rows.", output)
        self.assertEqual(retained, b"")

    def test_decoder_recursion_counts_as_malformed(self):
        with tempfile.TemporaryDirectory() as temporary:
            log = pathlib.Path(temporary) / "review.jsonl"
            nested = "[" * 1200 + "]" * 1200 + "\n"
            log.write_text(nested)
            (log.parent / "config.json").write_text(
                json.dumps({"permissionReviewLog": True, "permission": {"bash": {}}})
            )

            output = self.run_report(log)

        self.assertIn("prompt count is provisional", output)
        self.assertIn("Ignored malformed log lines: 1", output)

    def test_unrecognized_rule_values_are_not_printed(self):
        with tempfile.TemporaryDirectory() as temporary:
            log = pathlib.Path(temporary) / "review.jsonl"
            log.write_text(
                json.dumps(
                    {
                        "timestamp": "2026-11-28T10:00:00Z",
                        "event": "permission_request.waiting",
                        "requestId": "unsafe",
                        "surface": "bash",
                        "matchedPattern": "/secret/project SECRET=payload",
                    }
                )
                + "\n"
            )
            (log.parent / "config.json").write_text(
                json.dumps({"permissionReviewLog": True, "permission": {"bash": {"git push*": "ask"}}})
            )

            output = self.run_report(log)

        self.assertIn("<rule unavailable>", output)
        self.assertNotIn("SECRET=payload", output)

    def test_forwarded_request_counts_one_ui_dialog(self):
        with tempfile.TemporaryDirectory() as temporary:
            log = pathlib.Path(temporary) / "review.jsonl"
            rows = []
            for _ in range(2):
                rows.append(
                    {
                        "timestamp": "2026-11-28T10:00:00Z",
                        "event": "permission_request.waiting",
                        "requestId": "forwarded",
                        "surface": "bash",
                        "matchedPattern": "git push*",
                    }
                )
            rows.extend(
                [
                    {
                        "timestamp": "2026-11-28T10:00:01Z",
                        "event": "permission_request.approved",
                        "requestId": "forwarded",
                        "decidedBy": {"kind": "forwarded"},
                    },
                    {
                        "timestamp": "2026-11-28T10:00:02Z",
                        "event": "permission_request.approved",
                        "requestId": "forwarded",
                        "decidedBy": {"kind": "user"},
                    },
                ]
            )
            log.write_text("\n".join(json.dumps(row) for row in rows) + "\n")
            (log.parent / "config.json").write_text(
                json.dumps({"permissionReviewLog": True, "permission": {"bash": {"git push*": "ask"}}})
            )

            output = self.run_report(log)

        self.assertIn("Pi permission prompts: 1 in the last 7 days", output)
        self.assertIn("tool=bash rule=current:ask pattern=git push*", output)
        self.assertIn("forwarded=1", output)
        self.assertIn("user=1", output)

    def test_forwarded_policy_rule_did_not_open_ui(self):
        with tempfile.TemporaryDirectory() as temporary:
            log = pathlib.Path(temporary) / "review.jsonl"
            rows = [
                {
                    "timestamp": "2026-11-28T10:00:00Z",
                    "event": "permission_request.waiting",
                    "requestId": "forwarded-rule",
                    "surface": "bash",
                    "matchedPattern": "git push*",
                },
                {
                    "timestamp": "2026-11-28T10:00:01Z",
                    "event": "permission_request.approved",
                    "requestId": "forwarded-rule",
                    "decidedBy": {"kind": "forwarded", "decision": {"kind": "rule"}},
                },
            ]
            log.write_text("\n".join(json.dumps(row) for row in rows) + "\n")
            (log.parent / "config.json").write_text(
                json.dumps({"permissionReviewLog": True, "permission": {"bash": {"git push*": "ask"}}})
            )

            output = self.run_report(log)

        self.assertIn("No permission prompts recorded", output)
        self.assertNotIn("rule=", output)

    def test_forwarded_automatic_authorizer_did_not_open_ui(self):
        with tempfile.TemporaryDirectory() as temporary:
            log = pathlib.Path(temporary) / "review.jsonl"
            rows = [
                {
                    "timestamp": "2026-11-28T10:00:00Z",
                    "event": "permission_request.waiting",
                    "requestId": "forwarded-auto",
                    "surface": "bash",
                    "matchedPattern": "git push*",
                },
                {
                    "timestamp": "2026-11-28T10:00:01Z",
                    "event": "permission_request.approved",
                    "requestId": "forwarded-auto",
                    "decidedBy": {
                        "kind": "forwarded",
                        "decision": {"kind": "authorizer"},
                    },
                },
            ]
            log.write_text("\n".join(json.dumps(row) for row in rows) + "\n")
            (log.parent / "config.json").write_text(
                json.dumps({"permissionReviewLog": True, "permission": {"bash": {"git push*": "ask"}}})
            )

            output = self.run_report(log)

        self.assertIn("No permission prompts recorded", output)
        self.assertNotIn("forwarded=", output)

    def test_deeply_nested_decision_is_treated_as_unavailable(self):
        with tempfile.TemporaryDirectory() as temporary:
            log = pathlib.Path(temporary) / "review.jsonl"
            decision: object = {"kind": "user"}
            for _ in range(80):
                decision = {"kind": "forwarded", "decision": decision}
            rows = [
                {
                    "timestamp": "2026-11-28T10:00:00Z",
                    "event": "permission_request.waiting",
                    "requestId": "deep",
                    "surface": "bash",
                    "matchedPattern": "git push*",
                },
                {
                    "timestamp": "2026-11-28T10:00:01Z",
                    "event": "permission_request.approved",
                    "requestId": "deep",
                    "decidedBy": decision,
                },
            ]
            log.write_text("\n".join(json.dumps(row) for row in rows) + "\n")
            (log.parent / "config.json").write_text(
                json.dumps({"permissionReviewLog": True, "permission": {"bash": {"git push*": "ask"}}})
            )

            output = self.run_report(log)

        self.assertIn("No permission prompts recorded", output)

    def test_unavailable_authority_did_not_open_ui(self):
        with tempfile.TemporaryDirectory() as temporary:
            log = pathlib.Path(temporary) / "review.jsonl"
            rows = [
                {
                    "timestamp": "2026-11-28T10:00:00Z",
                    "event": "permission_request.waiting",
                    "requestId": "headless",
                    "surface": "bash",
                    "matchedPattern": "rm *",
                },
                {
                    "timestamp": "2026-11-28T10:00:01Z",
                    "event": "permission_request.denied",
                    "requestId": "headless",
                    "decidedBy": {"kind": "unavailable"},
                },
            ]
            log.write_text("\n".join(json.dumps(row) for row in rows) + "\n")
            (log.parent / "config.json").write_text(
                json.dumps({"permissionReviewLog": True, "permission": {"bash": {"rm *": "ask"}}})
            )

            output = self.run_report(log)

        self.assertIn("No permission prompts recorded", output)
        self.assertNotIn("unavailable=", output)

    def test_missing_log_claims_unknown_instead_of_zero(self):
        with tempfile.TemporaryDirectory() as temporary:
            output = self.run_report(pathlib.Path(temporary) / "missing.jsonl")

        self.assertIn("log unavailable", output)
        self.assertIn("No prompt count can be claimed", output)
        self.assertNotIn("missing.jsonl", output)
        self.assertNotIn("permission prompts: 0", output)

    def test_disabled_logging_does_not_claim_zero(self):
        with tempfile.TemporaryDirectory() as temporary:
            agent = pathlib.Path(temporary)
            config_dir = agent / "extensions" / "pi-permission-system"
            config_dir.mkdir(parents=True)
            (config_dir / "config.json").write_text(json.dumps({"permissionReviewLog": False}))
            log = config_dir / "logs" / "pi-permission-system-permission-review.jsonl"
            log.parent.mkdir()
            log.write_text("")

            output = self.run_report(log)

        self.assertIn("review logging is disabled", output)
        self.assertIn("No prompt count can be claimed", output)
        self.assertNotIn("permission prompts: 0", output)

    def test_malformed_decision_makes_valid_waiting_count_provisional(self):
        with tempfile.TemporaryDirectory() as temporary:
            log = pathlib.Path(temporary) / "review.jsonl"
            waiting = json.dumps(
                {
                    "timestamp": "2026-11-28T10:00:00Z",
                    "event": "permission_request.waiting",
                    "requestId": "automatic",
                    "surface": "bash",
                    "matchedPattern": "git push*",
                }
            )
            log.write_text(waiting + "\n{\"timestamp\":\"broken\"\n")
            (log.parent / "config.json").write_text(
                json.dumps({"permissionReviewLog": True, "permission": {"bash": {"git push*": "ask"}}})
            )

            output = self.run_report(log)

        self.assertIn("prompt count is provisional: 1", output)
        self.assertNotIn("at least 1", output)

    def test_non_object_and_invalid_timestamp_rows_are_reported_malformed(self):
        with tempfile.TemporaryDirectory() as temporary:
            log = pathlib.Path(temporary) / "review.jsonl"
            log.write_bytes(
                b"null\n"
                + (
                    json.dumps(
                        {
                            "timestamp": "not-a-time",
                            "event": "permission_request.waiting",
                        }
                    )
                    + "\n"
                ).encode()
                + b"\xff\n"
            )
            (log.parent / "config.json").write_text(
                json.dumps({"permissionReviewLog": True, "permission": {"bash": {}}})
            )
            output = self.run_report(log)

        self.assertIn("prompt count is provisional", output)
        self.assertIn("Ignored malformed log lines: 3", output)
        self.assertNotIn("No permission prompts recorded", output)


if __name__ == "__main__":
    unittest.main()

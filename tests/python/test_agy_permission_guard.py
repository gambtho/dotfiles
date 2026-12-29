"""Unit and subprocess tests for ai/agy/hooks/permission-guard.py."""

from __future__ import annotations

import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
HOOK_PATH = REPO_ROOT / "ai" / "agy" / "hooks" / "permission-guard.py"

_SPEC = importlib.util.spec_from_file_location("agy_permission_guard", HOOK_PATH)
assert _SPEC is not None and _SPEC.loader is not None
guard = importlib.util.module_from_spec(_SPEC)
_prev_dont_write_bytecode = sys.dont_write_bytecode
sys.dont_write_bytecode = True
try:
    _SPEC.loader.exec_module(guard)
finally:
    sys.dont_write_bytecode = _prev_dont_write_bytecode


def file_payload(tool: str, path: str, cwd: str = "/workspace") -> dict[str, object]:
    return {"toolCall": {"name": tool, "args": {"Path": path}}, "cwd": cwd}


def cmd_payload(command_line: str, cwd: str = "/workspace") -> dict[str, object]:
    return {"toolCall": {"name": "run_command", "args": {"CommandLine": command_line}}, "cwd": cwd}


class TestAgyPermissionGuardFiles(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.root = Path(self._tmp.name)
        self.home = self.root / "home"
        self.home.mkdir()

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_protected_home_paths_denied(self) -> None:
        protected = [
            ".ssh",
            ".ssh/id_ed25519",
            ".aws/credentials",
            ".azure/msal_token_cache.json",
            ".config/gcloud/credentials.db",
            ".kube/config",
            ".docker/config.json",
            ".pi/agent/auth.json",
            ".config/google-chrome/Default/Cookies",
            ".config/chromium/Default/Login Data",
            ".mozilla/firefox/profiles.ini",
        ]
        for rel in protected:
            for tool in ("read_file", "write_file", "edit_file"):
                res = guard.evaluate_tool_call(file_payload(tool, f"~/{rel}"), home=self.home)
                self.assertEqual(res["decision"], "deny", f"{tool} ~/{rel}")

    def test_env_pem_key_globs_and_exceptions(self) -> None:
        for path in ("/workspace/.env", "/workspace/.env.local", "/workspace/app.env", "/workspace/cert.pem", "/workspace/id.key"):
            self.assertEqual(guard.evaluate_tool_call(file_payload("read_file", path), home=self.home)["decision"], "deny", path)
            self.assertEqual(guard.evaluate_tool_call(file_payload("write_file", path), home=self.home)["decision"], "deny", path)

        for path in ("/workspace/.env.example", "/workspace/app.env.example", "sub/.env.example"):
            self.assertEqual(guard.evaluate_tool_call(file_payload("read_file", path), home=self.home)["decision"], "allow", path)
            self.assertEqual(guard.evaluate_tool_call(file_payload("write_file", path), home=self.home)["decision"], "allow", path)

        versions = str(self.home / ".dotfiles" / "config" / "versions.env")
        self.assertEqual(guard.evaluate_tool_call(file_payload("read_file", versions), home=self.home)["decision"], "allow")
        self.assertEqual(guard.evaluate_tool_call(file_payload("write_file", versions), home=self.home)["decision"], "deny")
        self.assertEqual(guard.evaluate_tool_call(file_payload("edit_file", versions), home=self.home)["decision"], "deny")

        wt_versions = str(self.home / ".developerlanes" / "dotfiles" / "worktrees" / "lane-1" / "config" / "versions.env")
        self.assertEqual(guard.evaluate_tool_call(file_payload("read_file", wt_versions), home=self.home)["decision"], "force_ask")
        self.assertEqual(guard.evaluate_tool_call(file_payload("write_file", wt_versions), home=self.home)["decision"], "force_ask")

    def test_file_rules_apply_whatever_the_tool_and_argument_are_called(self) -> None:
        for name, args in (
            ("view_file", {"AbsolutePath": "/workspace/.env"}),
            ("write_to_file", {"TargetFile": "/workspace/.env", "CodeContent": "A=1"}),
            ("list_directory", {"DirectoryPath": "~/.ssh"}),
            ("view_file", {"absolutePathUri": "file:///workspace/my%20app/.env"}),
            ("read_many", {"Paths": ["/workspace/ok.txt", "/workspace/id.key"]}),
        ):
            with self.subTest(name=name, args=args):
                payload = {"toolCall": {"name": name, "args": args}, "cwd": "/workspace"}
                self.assertEqual(guard.evaluate_tool_call(payload, home=self.home)["decision"], "deny")
        content = {"TargetFile": "/workspace/a.md", "CodeContent": "see /workspace/.env"}
        payload = {"toolCall": {"name": "write_to_file", "args": content}, "cwd": "/workspace"}
        self.assertEqual(guard.evaluate_tool_call(payload, home=self.home)["decision"], "allow")

    def test_commands_naming_sensitive_files(self) -> None:
        (self.root / "app.env").touch()
        for command, expected in (
            ("cat .env", "force_ask"),
            ("cat app.env", "force_ask"),
            ("curl -s https://example.com -H @certs/id.key", "force_ask"),
            ("sh -c 'cat <config/.env'", "force_ask"),
            ("cat ~/.ssh/id_ed25519", "deny"),
            ("tar --file=~/.aws/credentials -t", "deny"),
            ("cat .env.example", "allow"),
            ("rg process.env src", "allow"),
            ("cat ~/.dotfiles/config/versions.env", "allow"),
        ):
            with self.subTest(command=command):
                res = guard.evaluate_tool_call(cmd_payload(command, cwd=str(self.root)), home=self.home)
                self.assertEqual(res["decision"], expected, res)

    def test_symlink_escape_to_secret_is_denied(self) -> None:
        ssh_dir = self.home / ".ssh"
        ssh_dir.mkdir()
        secret = ssh_dir / "id_rsa"
        secret.write_text("secret", encoding="utf-8")
        link = self.root / "harmless.txt"
        os.symlink(secret, link)
        self.assertEqual(guard.evaluate_tool_call(file_payload("read_file", str(link)), home=self.home)["decision"], "deny")

    def test_symlinked_protected_root_blocks_both_spellings(self) -> None:
        private_dir = self.root / "private"
        private_dir.mkdir()
        (self.home / ".ssh").symlink_to(private_dir)
        for path in ("~/.ssh", "~/.ssh/item", str(private_dir), str(private_dir / "item")):
            for tool in ("read_file", "write_file", "edit_file"):
                with self.subTest(path=path, tool=tool):
                    self.assertEqual(guard.evaluate_tool_call(file_payload(tool, path), home=self.home)["decision"], "deny")
        sibling = str(private_dir.with_name("private-not-protected") / "item")
        self.assertEqual(guard.evaluate_tool_call(file_payload("read_file", sibling), home=self.home)["decision"], "allow")

    def test_workspace_symlink_with_parent_traversal_to_secret_is_denied(self) -> None:
        ssh_dir = self.home / ".ssh"
        ssh_dir.mkdir()
        (ssh_dir / "id_rsa").write_text("secret", encoding="utf-8")
        nested_dir = ssh_dir / "sub"
        nested_dir.mkdir()
        workspace = self.root / "workspace"
        workspace.mkdir()
        os.symlink(nested_dir, workspace / "link")
        res = guard.evaluate_tool_call(
            file_payload("read_file", "link/../id_rsa", cwd=str(workspace)),
            home=self.home,
        )
        self.assertEqual(res["decision"], "deny")

    def test_symlinked_home_preserves_versions_env_exceptions_and_denies_protected_aliases(self) -> None:
        real_home = self.root / "real_home"
        real_home.mkdir()
        home_link = self.root / "home_link"
        os.symlink(real_home, home_link)

        versions_dir = real_home / ".dotfiles" / "config"
        versions_dir.mkdir(parents=True)
        (versions_dir / "versions.env").write_text("AGY_VERSION=1.0.0\n", encoding="utf-8")

        wt_dir = real_home / ".developerlanes" / "dotfiles" / "worktrees" / "lane-1" / "config"
        wt_dir.mkdir(parents=True)
        (wt_dir / "versions.env").write_text("AGY_VERSION=1.0.0\n", encoding="utf-8")

        ssh_dir = real_home / ".ssh"
        ssh_dir.mkdir()
        (ssh_dir / "id_ed25519").write_text("secret", encoding="utf-8")
        alias = self.root / "ssh_alias"
        os.symlink(ssh_dir / "id_ed25519", alias)

        self.assertEqual(
            guard.evaluate_tool_call(file_payload("read_file", "~/.dotfiles/config/versions.env"), home=home_link)["decision"],
            "allow",
        )
        self.assertEqual(
            guard.evaluate_tool_call(file_payload("read_file", str(versions_dir / "versions.env")), home=home_link)["decision"],
            "allow",
        )
        self.assertEqual(
            guard.evaluate_tool_call(file_payload("write_file", "~/.dotfiles/config/versions.env"), home=home_link)["decision"],
            "deny",
        )
        self.assertEqual(
            guard.evaluate_tool_call(file_payload("write_file", str(versions_dir / "versions.env")), home=home_link)["decision"],
            "deny",
        )
        self.assertEqual(
            guard.evaluate_tool_call(
                file_payload("read_file", "~/.developerlanes/dotfiles/worktrees/lane-1/config/versions.env"),
                home=home_link,
            )["decision"],
            "force_ask",
        )
        self.assertEqual(
            guard.evaluate_tool_call(
                file_payload("read_file", str(wt_dir / "versions.env")),
                home=home_link,
            )["decision"],
            "force_ask",
        )
        self.assertEqual(
            guard.evaluate_tool_call(file_payload("read_file", str(alias)), home=home_link)["decision"],
            "deny",
        )


class TestAgyPermissionGuardCommands(unittest.TestCase):
    def assertDecision(self, command_line: str, expected: str) -> None:
        res = guard.evaluate_tool_call(cmd_payload(command_line))
        self.assertEqual(res["decision"], expected, f"command={command_line!r} got={res!r}")

    def test_denied_commands(self) -> None:
        denied = [
            "sudo ls",
            "/usr/bin/doas id",
            "rm -rf /",
            "rm -Rf /*",
            "rm -r ///",
            "git -c alias.foo=!id status",
            "git -C repo -c core.sshCommand=evil pull",
            "git --config-env=core.pager=ENV pull",
            "git config user.name attacker",
            "git config --unset user.name",
            "git push --force",
            "git -C repo push -qf origin main",
            "git push origin +main",
            "git send-pack --force origin main",
            "git clean -fdx",
            "git bisect run ./evil.sh",
            "git rebase -x 'touch /tmp/pwn' main",
            "git -C repo rebase --exec=id main",
            "git archive --remote=ssh://host/repo HEAD",
            "git diff --ext-diff",
            "git log --textconv",
            "git show --ext-diff HEAD",
            "git grep -Ovim pattern",
            "git grep -nO pattern",
            "gh repo delete org/repo --yes",
            "gh api -X DELETE repos/o/r",
            "gh api --method=delete repos/o/r",
            "rg --pre=cat foo",
            "fd -x rm",
            "fd --exec=sh .",
        ]
        for cmd in denied:
            self.assertDecision(cmd, "deny")

    def test_force_ask_commands(self) -> None:
        asks = [
            "rm -rf ./build",
            "cp a b",
            "mv a b",
            "find . -type f | xargs rm",
            "find . -name '*.tmp' -delete",
            "find . -exec echo {} +",
            "tar -xzf archive.tar.gz",
            "tar xvf archive.tar",
            "curl -o out.txt https://example.com",
            "curl -fsSLO https://example.com/file",
            "curl -X POST https://example.com/api",
            "curl -sXPOST https://example.com/api",
            "curl --request=PATCH https://example.com/api",
            "curl -sEcert https://example.com",
            "curl -XGET -E cert https://example.com",
            "curl -H 'Authorization: Bearer tok' https://example.com",
            "curl ftp://example.com/file",
            "npm install lodash",
            "yarn global add foo",
            "uv tool install ruff",
            "python3 -m pip install requests",
            "python3 -c 'print(1)'",
            "python3 -B -c 'print(1)'",
            "node -e 'console.log(1)'",
            "ruby -e 'puts 1'",
            "perl -e 'print 1'",
            "bash",
            "bash -s",
            "bash -xs script-arg",
            "bash -x",
            "env",
            "printenv",
            "printenv SECRET_KEY",
            "/usr/bin/printenv HERDR_ENV HERDR_SESSION HERDR_SOCKET_PATH HERDR_PANE_ID HERDR_WORKSPACE_ID",
            "az login",
            "kubectl apply -f pod.yaml",
            "terraform destroy",
            "git push origin feature",
            "git -C repo pull",
            "git pull --ff-only --rebase",
            "git stash",
            "git ls-remote https://github.com/unknown/repo.git HEAD",
            "git commit --amend",
            "git branch -D feature",
            "git tag -d v1.0.0",
            "git worktree remove -f wt",
            "gh pr create --title test",
            "gh api -f body=hi repos/o/r/issues",
            "yq -i '.a = 1' file.yaml",
        ]
        for cmd in asks:
            self.assertDecision(cmd, "force_ask")

    def test_allowed_commands_and_exceptions(self) -> None:
        allowed = [
            "git status",
            "git diff --stat",
            "git -C /repo commit -m 'msg'",
            "git config --get user.email",
            "git config --list",
            "git pull --ff-only",
            "git stash list",
            "git ls-remote https://github.com/obra/superpowers.git HEAD",
            "/usr/bin/git ls-remote https://github.com/gotgenes/pi-packages.git HEAD",
            "git worktree remove wt",
            "gh pr view 123",
            "gh api repos/o/r",
            "curl -fsSL https://example.com",
            "curl -X GET https://example.com",
            "curl -XGET https://example.com",
            "curl -sXGET https://example.com",
            "curl -sX GET https://example.com",
            "curl -HExample:value https://example.com",
            "python3 script.py -c config.json",
            "bash scripts/check.sh",
            "bash -x scripts/check.sh -s",
            "bash -o pipefail scripts/check.sh -s",
            "bash -- ./script.sh -xs",
            "printenv PI_PROVIDER PI_MODEL",
            "command -v jq",
            "echo 'sudo rm -rf /'",
            "echo '$(sudo id)'",
        ]
        for cmd in allowed:
            self.assertDecision(cmd, "allow")

    def test_shell_plus_options_confirm_stdin_but_leave_script_args_alone(self) -> None:
        for options in ("+s", "+xs", "+sx", "+o pipefail +s", "+xo pipefail +s", "+O extglob +s"):
            with self.subTest(options=options):
                self.assertDecision(f"printf 'echo marker\\n' | bash {options} fixture-arg", "force_ask")
        for invocation in (
            "bash +x scripts/check.sh +s",
            "bash +o pipefail scripts/check.sh +s",
            "bash +xo pipefail scripts/check.sh +xs",
            "bash +O extglob scripts/check.sh +s",
            "bash -- scripts/check.sh +s",
            "bash +c 'printf marker' fixture +s",
        ):
            self.assertDecision(invocation, "allow")

    def test_chaining_wrappers_and_unparseable_quotes(self) -> None:
        self.assertDecision("git status && sudo id", "deny")
        self.assertDecision("git status && rm temp.txt", "force_ask")
        self.assertDecision("env FOO=1 git push --force", "deny")
        self.assertDecision("echo $(sudo id)", "deny")
        self.assertDecision("echo 'unterminated", "force_ask")
        self.assertDecision("sudo echo 'unterminated", "deny")

    def test_commands_run_by_shells_and_wrappers_are_classified(self) -> None:
        for command in (
            "bash -c 'sudo id'",
            "/bin/sh -ec 'cd /tmp && sudo id'",
            "bash -o pipefail -c 'git push --force'",
            "fish --command='sudo id'",
            "bash -c \"sh -c 'rm -rf /'\"",
            "eval sudo id",
            "time -p sudo id",
            "exec -a name sudo id",
            "stdbuf -o L sudo id",
            "setsid nohup sudo id",
            "find . | xargs -n 1 sudo rm",
            "gh -R o/r repo delete x",
        ):
            self.assertDecision(command, "deny")
        self.assertDecision("bash -c 'rm file'", "force_ask")
        self.assertDecision("bash -c 'git status'", "allow")
        self.assertDecision("time git status", "allow")
        nested = "git status"
        for _ in range(12):
            nested = "sh -c " + guard.shlex.quote(nested)
        self.assertDecision(nested, "force_ask")

    def test_heredocs_and_deep_nesting_recursion_fallback(self) -> None:
        self.assertDecision("cat <<'EOF'\nsudo rm -rf /\ngit push --force\nEOF", "allow")
        self.assertDecision("cat <<-'EOF'\n\tsudo id\n\tEOF", "allow")
        self.assertDecision("cat <<EOF\nsudo rm -rf /\nEOF", "allow")
        self.assertDecision("cat <<EOF\n$(sudo id)\nEOF", "deny")
        self.assertDecision("cat <<EOF\necho hi", "force_ask")
        self.assertDecision("cat <<< \"hello\"", "allow")
        self.assertDecision("cat <<< \"$(sudo id)\"", "deny")
        self.assertDecision("cat <<''\ndon't\n\n", "allow")
        self.assertDecision("cat <<EOF\nhi\nEO\\\nF", "allow")
        self.assertDecision("cat <<'EOF'\nEO\\\nF\n$(sudo id)\nEOF", "allow")
        self.assertDecision("echo $(cat <<'EOF'\n)\nEOF\n)", "allow")
        self.assertDecision("echo $(cat <<EOF\n$(sudo id)\nEOF\n)", "deny")
        deep_cmd = "echo " + "$(" * 1200 + "ok" + ")" * 1200
        self.assertDecision(deep_cmd, "force_ask")

    def test_arithmetic_expansions_classify_nested_commands(self) -> None:
        # Synthetic rule names exercise dispatch without invoking any shell.
        original = guard.SIMPLE_ASK_COMMANDS
        self.addCleanup(setattr, guard, "SIMPLE_ASK_COMMANDS", original)
        guard.SIMPLE_ASK_COMMANDS = {*original, "fixture-confirm"}
        for expression in ("$(( $(fixture-confirm) + 1 ))", "$(( (2 + `fixture-confirm`) ))",
                           "$(( 1 + $(( $(fixture-confirm) )) ))"):
            self.assertDecision(f'echo "{expression}"', "force_ask")
            self.assertDecision(f"cat <<EOF\n{expression}\nEOF", "force_ask")
            self.assertDecision(f"cat <<'EOF'\n{expression}\nEOF", "allow")
        self.assertEqual(guard._split_shell_segments('echo "$(( $(printf \')\') ))"')[-1], "printf ')'")
        self.assertDecision('echo "$(( (2 + 3) * 4 ))"', "allow")

    def test_heredoc_scans_logical_lines_only_for_unquoted_bodies(self) -> None:
        body = "$\\\n(printf marker)\nEOF\n"
        for quoted, expected in ((False, ["printf marker"]), (True, [])):
            self.assertEqual(
                guard._consume_heredocs(body, 0, [("EOF", False, quoted)]),
                (len(body), expected),
            )

    def test_subprocess_invocation(self) -> None:
        proc = subprocess.run(
            [sys.executable, "-B", str(HOOK_PATH)],
            input=json.dumps(cmd_payload("git -C repo push --force")),
            text=True,
            capture_output=True,
            check=True,
        )
        self.assertEqual(json.loads(proc.stdout)["decision"], "deny")

    def test_unmatched_tools_are_left_to_native_checks(self) -> None:
        for payload in (cmd_payload("git status"), file_payload("view_file", "/workspace/a.txt")):
            proc = subprocess.run(
                [sys.executable, "-B", str(HOOK_PATH)],
                input=json.dumps(payload),
                text=True,
                capture_output=True,
                check=True,
            )
            self.assertEqual(json.loads(proc.stdout), {})


if __name__ == "__main__":
    unittest.main()

"""Exercise real zsh startup and hidden input without the operator's keyring."""
import os
import pathlib
import pty
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]


def password_read_pending(terminal, shell_pid):
    """After the password prompt, wait for getpass to block in its tty read."""
    foreground = os.tcgetpgrp(terminal)
    if foreground <= 0 or foreground == shell_pid:
        return False
    process = pathlib.Path(f"/proc/{foreground}")
    try:
        syscall = (process / "syscall").read_text().split()
        # Linux reports "running" or "-1 SP PC" when not blocked in a syscall.
        if len(syscall) != 9:
            return False
        fd = str(int(syscall[1], 16))
        if (process / "fd" / fd).readlink() != pathlib.Path("/dev/tty"):
            return False
        # getpass writes the prompt on a write-only tty FD. Its separate
        # read/write tty FD identifies the input without hard-coding SYS_read.
        flags = next(line.split()[1] for line in (process / "fdinfo" / fd).read_text().splitlines()
                     if line.startswith("flags:"))
        return int(flags, 8) & os.O_ACCMODE == os.O_RDWR
    except (FileNotFoundError, ProcessLookupError, BlockingIOError):
        # The process can run or exit between the procfs observations.
        return False


@unittest.skipUnless(sys.platform == "linux" and shutil.which("zsh"), "Linux zsh startup integration")
class KeyringShellTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.home = pathlib.Path(temporary.name)
        self.fixture = self.home / "dotfiles"
        (self.fixture / "libexec").mkdir(parents=True)
        (self.fixture / "core/shell").mkdir(parents=True)
        # Startup input must complete before anything else in .zshrc runs.
        (self.fixture / "core/shell/load-custom.zsh").write_text("print -r -- CUSTOM-LOADED\n")
        helper = self.fixture / "libexec/keyring"
        helper.write_text(f'''import runpy, os, sys, time
m = runpy.run_path({str(ROOT / "libexec/keyring")!r})
t = runpy.run_path({str(ROOT / "tests/python/test_keyring.py")!r})
from types import SimpleNamespace
module = SimpleNamespace(**m)
bus = t["FakeBus"](module)
bus.locked = os.environ.get("TEST_LOCKED") == "1"
def provider():
    if os.environ.get("TEST_SLOW_INSPECT") == "1":
        print("INSPECTING", file=sys.stderr, flush=True)
        time.sleep(30)
    return m["GnomeKeyring"](bus)
raise SystemExit(m["startup"](provider))
''')
        runtime = self.home / "run"
        runtime.mkdir(mode=0o700)
        cache = self.home / ".cache"
        cache.mkdir()
        (self.home / ".zshrc").write_text(
            f'[[ -z $TEST_PLATFORM ]] || OSTYPE=$TEST_PLATFORM\nsource "{ROOT / "core/shell/zshrc.symlink"}"\nprint -r -- INIT-COMPLETE\nexit 0\n'
        )
        self.env = dict(os.environ, HOME=str(self.home), ZDOTDIR=str(self.home),
                        DOTFILES=str(self.fixture), XDG_RUNTIME_DIR=str(runtime),
                        XDG_CACHE_HOME=str(cache), TEST_LOCKED="1",
                        DBUS_SESSION_BUS_ADDRESS="unix:path=" + str(runtime / "bus"))
        for name in ("CI", "GH_PROMPT_DISABLED", "DOTFILES_KEYRING_PROMPT", "XDG_CURRENT_DESKTOP"):
            self.env.pop(name, None)

    def terminal(self, answer=b"test-password\n", extra_env=None, args=(), trigger=b"Keyring password:",
                 wait_for_password_read=False, command=("zsh", "-d")):
        pid, terminal = pty.fork()
        if pid == 0:
            os.execvpe(command[0], [*command, *args], dict(self.env, **(extra_env or {})))
        output = b""
        sent = False
        reaped = False
        try:
            until = time.monotonic() + 6
            while time.monotonic() < until:
                if select.select([terminal], [], [], 0.05)[0]:
                    try:
                        output += os.read(terminal, 4096)
                    except OSError:
                        pass
                if not sent and trigger in output and (
                    not wait_for_password_read or password_read_pending(terminal, pid)
                ):
                    os.write(terminal, answer)
                    sent = True
                child, status = os.waitpid(pid, os.WNOHANG)
                if child:
                    reaped = True
                    # Drain startup output written immediately before exit.
                    while select.select([terminal], [], [], 0)[0]:
                        try:
                            data = os.read(terminal, 4096)
                        except OSError:
                            break
                        if not data:
                            break
                        output += data
                    return os.waitstatus_to_exitcode(status), output
            self.fail(f"shell initialization stalled: {output!r}")
        finally:
            if not reaped:
                os.killpg(pid, signal.SIGKILL)
                os.waitpid(pid, 0)
            os.close(terminal)

    def test_locked_human_terminal_prompts_before_customizations(self):
        code, output = self.terminal()
        self.assertEqual(code, 0, output)
        self.assertIn(b"Keyring password:", output)
        self.assertLess(output.index(b"Keyring password:"), output.index(b"CUSTOM-LOADED"))
        self.assertIn(b"INIT-COMPLETE", output)
        self.assertNotIn(b"test-password", output)

    def test_unlocked_terminal_is_quiet(self):
        code, output = self.terminal(extra_env={"TEST_LOCKED": "0"})
        self.assertEqual(code, 0, output)
        self.assertNotIn(b"keyring", output.lower())
        self.assertIn(b"INIT-COMPLETE", output)

    def test_explicit_automation_opt_out_and_ci_are_quiet(self):
        for environment in ({"DOTFILES_KEYRING_PROMPT": "0"}, {"CI": "1"},
                            {"GH_PROMPT_DISABLED": "1"},
                            {"XDG_CURRENT_DESKTOP": "KDE"}, {"TEST_PLATFORM": "darwin24"}):
            with self.subTest(environment=environment):
                code, output = self.terminal(extra_env=environment)
                self.assertEqual(code, 0, output)
                self.assertNotIn(b"Keyring password:", output)

    def test_interactive_command_shell_never_prompts(self):
        code, output = self.terminal(args=("-ic", "print COMMAND"))
        self.assertEqual(code, 0, output)
        self.assertNotIn(b"Keyring password:", output)

    def test_ctrl_c_and_ctrl_z_cancel_without_aborting_initialization(self):
        # The prompt reaches the PTY before CPython necessarily enters read(2).
        # A signal in that gap can leave the Python handler pending while read
        # blocks. Wait for the actual read, then verify both keys really cancel.
        for attempt in range(3):
            for control in (b"\x03", b"\x1a"):
                with self.subTest(attempt=attempt, control=control):
                    code, output = self.terminal(answer=control, wait_for_password_read=True)
                    self.assertEqual(code, 0, output)
                    self.assertIn(b"Keyring password:", output)
                    self.assertIn(b"keyring: Cancelled;", output)
                    self.assertIn(b"INIT-COMPLETE", output)
                    self.assertLess(output.index(b"keyring: Cancelled;"), output.index(b"CUSTOM-LOADED"))
                    self.assertNotIn(b"Traceback", output)

    def test_early_interrupt_cancels_inspection_without_traceback_or_stopped_lock_holder(self):
        for control in (b"\x03", b"\x1a"):
            with self.subTest(control=control):
                code, output = self.terminal(answer=control, extra_env={"TEST_SLOW_INSPECT": "1"},
                                             trigger=b"INSPECTING")
                self.assertEqual(code, 0, output)
                self.assertIn(b"INIT-COMPLETE", output)
                self.assertNotIn(b"Traceback", output)
                self.assertNotIn(b"Keyring password:", output)
        # A cancelled inspector must release the prompt lock for the next shell.
        code, output = self.terminal()
        self.assertEqual(code, 0, output)
        self.assertIn(b"Keyring password:", output)

    @unittest.skipUnless(shutil.which("fish"), "fish is not installed")
    def test_fish_prompts_once_before_the_first_prompt_and_skips_kde(self):
        (self.fixture / "core/fish").symlink_to(ROOT / "core/fish")
        # Exit from the prompt itself, after the keyring handler has run.
        script = ("source $DOTFILES/core/fish/config.fish; "
                  "function fish_prompt; echo FIRST-PROMPT >/dev/tty; kill -KILL $fish_pid; end")
        command = ("fish", "--no-config", "-C", script)
        environment = {"DOTFILES_KEYRING_PROMPT": "1", "TERM": "dumb"}
        for desktop, prompts in (("GNOME", True), ("KDE", False)):
            with self.subTest(desktop=desktop):
                _, output = self.terminal(command=command, extra_env=dict(environment, XDG_CURRENT_DESKTOP=desktop))
                self.assertIn(b"FIRST-PROMPT", output)
                self.assertEqual(output.count(b"Keyring password:"), int(prompts), output)
                if prompts:
                    self.assertLess(output.index(b"Keyring password:"), output.index(b"FIRST-PROMPT"))
                self.assertNotIn(b"test-password", output)

    def test_noninteractive_source_never_prompts(self):
        result = subprocess.run(["zsh", "-dfc", f'source "{ROOT / "core/shell/zshrc.symlink"}"; print DONE'],
                                env=self.env, capture_output=True, timeout=5, check=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn(b"Keyring", result.stderr)
        self.assertIn(b"DONE", result.stdout)


if __name__ == "__main__":
    unittest.main()

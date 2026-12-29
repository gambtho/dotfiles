#!/usr/bin/env python3
"""Antigravity PreToolUse permission guard matching Pi permission-system rules.

Enforces file-glob rules (*.env, *.pem, *.key, protected credential/profile paths)
and flag-position-independent shell command rules that cannot be expressed with
Antigravity's token-prefix settings.json matcher.

It catches mistakes; it is not a sandbox. A command built from variables, a script
or an interpreter other than a shell is not analyzed.
"""

from __future__ import annotations

import json
import os
import re
import shlex
import sys
from pathlib import Path
from urllib.parse import unquote

PROTECTED_HOME_PATHS = (
    ".ssh",
    ".aws",
    ".azure",
    ".config/gcloud",
    ".kube",
    ".docker",
    ".pi/agent/auth.json",
    ".config/google-chrome",
    ".config/chromium",
    ".mozilla",
)

SAFE_PRINTENV_OPERANDS = frozenset(
    {
        "PI_PROVIDER",
        "PI_MODEL",
        "PI_REASONING_LEVEL",
        "PI_PROVIDER PI_MODEL",
        "PI_PROVIDER PI_MODEL PI_REASONING_LEVEL",
        "XDG_CONFIG_HOME PI_CODING_AGENT_DIR",
    }
)

ALLOWLISTED_LS_REMOTE_URLS = frozenset(
    {
        "https://github.com/earendil-works/pi.git",
        "https://github.com/gotgenes/pi-packages.git",
        "https://github.com/narumiruna/pi-extensions.git",
        "https://github.com/tmustier/pi-extensions.git",
        "https://github.com/tmustier/pi-queue-steer.git",
        "https://github.com/nicobailon/pi-web-access.git",
        "https://github.com/nicobailon/pi-powerline-footer.git",
        "https://github.com/pasky/pi-amplike.git",
        "https://github.com/obra/superpowers.git",
        "https://github.com/addyosmani/agent-skills.git",
    }
)

GIT_GLOBAL_VALUE_FLAGS = frozenset(
    {
        "-C",
        "-c",
        "--config-env",
        "--git-dir",
        "--work-tree",
        "--namespace",
        "--super-prefix",
        "--exec-path",
        "--list-cmds",
    }
)

GH_GLOBAL_VALUE_FLAGS = frozenset({"-R", "--repo", "--hostname"})

SHELLS = frozenset({"sh", "bash", "zsh", "dash", "ksh", "fish"})

# Commands that run the rest of their arguments, with their options that take a
# separate value. nice, timeout, env and command have their own parsing below.
PREFIX_WRAPPERS: dict[str, frozenset[str]] = {
    "nohup": frozenset(),
    "setsid": frozenset(),
    "time": frozenset({"-o", "--output", "-f", "--format"}),
    "exec": frozenset({"-a"}),
    "stdbuf": frozenset({"-i", "--input", "-o", "--output", "-e", "--error"}),
    "ionice": frozenset({"-c", "--class", "-n", "--classdata"}),
    "xargs": frozenset({"-a", "-d", "-E", "-I", "-L", "-n", "-P", "-s"}),
}

READ_TOOL_PREFIXES = ("view", "read", "list", "grep", "find", "search")

GIT_ASK_SUBCOMMANDS = frozenset(
    {
        "push",
        "reset",
        "rebase",
        "merge",
        "checkout",
        "switch",
        "restore",
        "cherry-pick",
        "revert",
        "rm",
        "filter-branch",
        "filter-repo",
        "prune",
        "replace",
        "credential",
        "send-pack",
        "daemon",
        "fast-import",
        "svn",
        "p4",
        "update-ref",
    }
)

SIMPLE_ASK_COMMANDS = frozenset(
    {
        "rm",
        "cp",
        "mv",
        "xargs",
        "wget",
        "ssh",
        "scp",
        "rsync",
        "sftp",
        "ftp",
        "nc",
        "ncat",
        "socat",
        "telnet",
        "unzip",
        "eval",
        "powershell.exe",
        "builtin",
        "env",
        "export",
        "set",
        "declare",
        "typeset",
    }
)

GH_ASK_TOP_LEVEL = frozenset(
    {
        "secret",
        "variable",
        "ssh-key",
        "gpg-key",
        "codespace",
        "label",
        "project",
        "alias",
    }
)

GH_ASK_SUBCOMMANDS: dict[str, frozenset[str]] = {
    "auth": frozenset({"login", "logout", "refresh", "token", "setup-git", "switch"}),
    "release": frozenset({"create", "upload", "delete", "edit"}),
    "pr": frozenset(
        {
            "create",
            "edit",
            "close",
            "reopen",
            "comment",
            "review",
            "merge",
            "checkout",
            "ready",
            "update-branch",
        }
    ),
    "issue": frozenset(
        {
            "create",
            "edit",
            "close",
            "reopen",
            "comment",
            "delete",
            "transfer",
            "lock",
            "unlock",
            "pin",
            "unpin",
            "develop",
        }
    ),
    "repo": frozenset(
        {
            "create",
            "fork",
            "edit",
            "archive",
            "unarchive",
            "clone",
            "rename",
            "sync",
            "deploy-key",
            "autolink",
            "set-default",
        }
    ),
    "workflow": frozenset({"run", "enable", "disable"}),
    "run": frozenset({"cancel", "delete", "rerun"}),
    "gist": frozenset({"create", "edit", "delete", "rename", "clone"}),
    "extension": frozenset({"exec", "install", "remove", "upgrade"}),
    "cache": frozenset({"delete"}),
    "config": frozenset({"set", "clear-cache"}),
}

RAW_FALLBACK_DENY_PATTERNS = (
    re.compile(r"(?:^|[;&|(\s])(?:.*/)?(?:sudo|doas)\b"),
    re.compile(r"(?:^|[;&|(\s])(?:.*/)?rm\b.*(?:-[a-zA-Z]*[rR]|--recursive).*\s+/(?:\*|\s|$)"),
    re.compile(r"(?:^|[;&|(\s])(?:.*/)?git\b.*\bpush\b.*(?:\s-[a-zA-Z]*f|--force|--mirror|\s\+)"),
    re.compile(r"(?:^|[;&|(\s])(?:.*/)?gh\b.*\brepo\s+delete\b"),
    re.compile(r"(?:^|[;&|(\s])(?:.*/)?gh\b.*\bapi\b.*(?:-X|--method)\s*=?\s*delete\b", re.IGNORECASE),
)


def _decision(kind: str, reason: str | None = None) -> dict[str, str]:
    result: dict[str, str] = {"decision": kind}
    if reason:
        result["reason"] = reason
    return result


def _expand_user_path(raw_path: str, home: Path) -> str:
    if raw_path == "~":
        return str(home)
    if raw_path.startswith("~/"):
        return os.path.join(str(home), raw_path[2:])
    return os.path.expanduser(raw_path)


def _is_under_or_equal(path_str: str, target_str: str) -> bool:
    return path_str == target_str or path_str.startswith(target_str.rstrip("/") + "/")


def _check_protected_path(candidate: str, home_str: str) -> tuple[str, str | None]:
    for rel in PROTECTED_HOME_PATHS:
        protected = os.path.normpath(os.path.join(home_str, rel))
        if _is_under_or_equal(candidate, protected) or _is_under_or_equal(candidate, os.path.realpath(protected)):
            return "deny", f"Access to protected path {protected} is denied."
    return "allow", None


def _check_sensitive_filename(
    candidate: str, is_write: bool, home_variants: tuple[str, ...]
) -> tuple[str, str | None]:
    basename = os.path.basename(candidate)
    if basename.endswith(".env.example"):
        return "allow", None

    for home_str in home_variants:
        versions_env = os.path.normpath(os.path.join(home_str, ".dotfiles/config/versions.env"))
        if candidate == versions_env:
            if is_write:
                return "deny", "Writing ~/.dotfiles/config/versions.env is denied."
            return "allow", None

        worktree_pattern = re.compile(
            re.escape(os.path.normpath(home_str))
            + r"/\.developerlanes/dotfiles/worktrees/[^/]+/config/versions\.env"
        )
        if worktree_pattern.fullmatch(candidate):
            return "force_ask", "Accessing worktree versions.env requires confirmation."

    if (
        basename == ".env"
        or basename.endswith(".env")
        or ".env." in basename
        or basename.endswith(".pem")
        or basename.endswith(".key")
    ):
        return "deny", f"Access to sensitive file {basename} is denied."

    return "allow", None


def _path_arguments(args: dict[str, object]) -> list[str]:
    """Return path-like argument values, whatever a tool calls them.

    Antigravity's tools use Path, AbsolutePath, TargetFile, SearchDirectory and
    more, and the names have changed between releases.
    """
    found: list[str] = []
    for key, value in args.items():
        if not any(word in key.lower() for word in ("path", "file", "dir", "uri")):
            continue
        for item in value if isinstance(value, list) else [value]:
            if isinstance(item, str) and item.strip() and "\n" not in item:
                item = item.strip()
                found.append(unquote(item[len("file://") :]) if item.startswith("file://") else item)
    return found


def _evaluate_file_tool(tool_name: str, args: dict[str, object], cwd: str, home: Path) -> dict[str, str]:
    is_write = not tool_name.startswith(READ_TOOL_PREFIXES)
    results = [_evaluate_path(path, is_write, cwd, home) for path in _path_arguments(args)]
    return _strictest(results)


def _strictest(results: list[dict[str, str]]) -> dict[str, str]:
    rank = {"allow": 0, "force_ask": 1, "deny": 2}
    return max(results, key=lambda result: rank[result["decision"]], default=_decision("allow"))


def _evaluate_path(raw_path: str, is_write: bool, cwd: str, home: Path) -> dict[str, str]:
    expanded = _expand_user_path(raw_path, home)
    base_dir = cwd if cwd else os.getcwd()
    joined = expanded if os.path.isabs(expanded) else os.path.join(base_dir, expanded)
    # Resolve symlinks before lexical normalization so `symlink/..` cannot erase the symlink hop.
    real = os.path.realpath(joined)
    lexical = os.path.normpath(joined)
    home_str = os.path.normpath(str(home))
    home_real = os.path.realpath(home_str)

    best_kind = "allow"
    best_reason: str | None = None
    rank = {"allow": 0, "force_ask": 1, "deny": 2}

    def record(kind: str, reason: str | None) -> None:
        nonlocal best_kind, best_reason
        if rank[kind] > rank[best_kind]:
            best_kind = kind
            best_reason = reason

    # Protected-path checks apply across all path/home combinations so aliases cannot bypass denies.
    path_variants = (lexical,) if real == lexical else (lexical, real)
    home_variants = (home_str,) if home_real == home_str else (home_str, home_real)
    for cand_path in path_variants:
        for cand_home in home_variants:
            record(*_check_protected_path(cand_path, cand_home))

    # Exception / glob checks preserve versions.env exceptions for both symlinked and real home spellings.
    for cand_path in path_variants:
        record(*_check_sensitive_filename(cand_path, is_write, home_variants))

    return _decision(best_kind, best_reason)


class _ShellParseError(ValueError):
    """Raised when shell quotes or substitutions cannot be parsed safely."""


def _consume_backtick(text: str, start: int) -> tuple[int, str]:
    """Consume `...` starting at start; return (end_index, inner_command)."""
    n = len(text)
    end = start + 1
    inner: list[str] = []
    while end < n:
        c = text[end]
        if c == "\\" and end + 1 < n:
            inner.append(text[end + 1])
            end += 2
            continue
        if c == "`":
            return end + 1, "".join(inner)
        inner.append(c)
        end += 1
    raise _ShellParseError("unclosed backtick")


def _consume_dollar_paren(text: str, start: int) -> tuple[int, list[str]]:
    """Consume $(...) or $((...)); return (end_index, commands to classify)."""
    n = len(text)
    if text.startswith("$((", start):
        depth = 0
        end = start + 3
        commands: list[str] = []
        while end < n:
            ch = text[end]
            if ch == "\\" and end + 1 < n:
                end += 2
                continue
            if ch == "`":
                end, inner = _consume_backtick(text, end)
                commands.append(inner)
                continue
            if text.startswith("$(", end):
                end, nested = _consume_dollar_paren(text, end)
                commands.extend(nested)
                continue
            if ch == "(":
                depth += 1
            elif ch == ")":
                if depth == 0:
                    if text.startswith("))", end):
                        return end + 2, commands
                    break
                depth -= 1
            end += 1
        raise _ShellParseError("unclosed arithmetic expansion")

    depth = 1
    end = start + 2
    sub_single = False
    sub_double = False
    pending_heredocs: list[tuple[str, bool, bool]] = []
    while end < n and depth > 0:
        c = text[end]
        if sub_single:
            if c == "'":
                sub_single = False
            end += 1
            continue
        if c == "\\" and end + 1 < n:
            end += 2
            continue
        if c == "`":
            end, _ = _consume_backtick(text, end)
            continue
        if c == "$" and end + 1 < n and text[end + 1] == "(":
            end, _ = _consume_dollar_paren(text, end)
            continue
        if sub_double:
            if c == '"':
                sub_double = False
            end += 1
            continue
        if c == "'":
            sub_single = True
            end += 1
            continue
        if c == '"':
            sub_double = True
            end += 1
            continue
        if c == "#" and (end == start + 2 or text[end - 1].isspace()):
            while end < n and text[end] != "\n":
                end += 1
            continue
        if text.startswith("<<<", end):
            end += 3
            continue
        if text.startswith("<<", end):
            end, spec = _parse_heredoc_delimiter(text, end)
            if spec is not None:
                pending_heredocs.append(spec)
            continue
        if c == "\n":
            end += 1
            if pending_heredocs:
                end, _ = _consume_heredocs(text, end, pending_heredocs)
                pending_heredocs.clear()
            continue
        if c == "(":
            depth += 1
        elif c == ")":
            depth -= 1
        end += 1
    if depth != 0 or pending_heredocs:
        raise _ShellParseError("unclosed command substitution")
    return end, [text[start + 2 : end - 1]]


def _scan_unquoted_expansions(body: str) -> list[str]:
    """Extract $(...) and `...` command substitutions inside an unquoted heredoc body."""
    found: list[str] = []
    i = 0
    n = len(body)
    while i < n:
        ch = body[i]
        if ch == "\\" and i + 1 < n:
            i += 2
            continue
        if ch == "`":
            i, inner = _consume_backtick(body, i)
            found.append(inner)
            continue
        if ch == "$" and i + 1 < n and body[i + 1] == "(":
            i, commands = _consume_dollar_paren(body, i)
            found.extend(commands)
            continue
        i += 1
    return found


def _parse_heredoc_delimiter(text: str, start: int) -> tuple[int, tuple[str, bool, bool] | None]:
    """Parse `<<[- ]DELIM` starting at `<<`; return (end_index, (delim, strip_tabs, quoted) | None)."""
    n = len(text)
    i = start + 2
    strip_tabs = False
    if i < n and text[i] == "-":
        strip_tabs = True
        i += 1
    while i < n and text[i] in {" ", "\t"}:
        i += 1

    delim_chars: list[str] = []
    quoted = False
    saw_token = False
    while i < n:
        ch = text[i]
        if ch in {" ", "\t", "\n", ";", "|", "&", "<", ">", "(", ")"}:
            break
        if ch == "'":
            quoted = True
            saw_token = True
            i += 1
            while i < n and text[i] != "'":
                delim_chars.append(text[i])
                i += 1
            if i >= n:
                raise _ShellParseError("unclosed heredoc delimiter quote")
            i += 1
        elif ch == '"':
            quoted = True
            saw_token = True
            i += 1
            while i < n and text[i] != '"':
                if text[i] == "\\" and i + 1 < n and text[i + 1] in {'"', "\\", "$", "`"}:
                    delim_chars.append(text[i + 1])
                    i += 2
                else:
                    delim_chars.append(text[i])
                    i += 1
            if i >= n:
                raise _ShellParseError("unclosed heredoc delimiter quote")
            i += 1
        elif ch == "\\" and i + 1 < n:
            quoted = True
            saw_token = True
            delim_chars.append(text[i + 1])
            i += 2
        else:
            saw_token = True
            delim_chars.append(ch)
            i += 1

    if not saw_token:
        return i, None
    return i, ("".join(delim_chars), strip_tabs, quoted)


def _consume_heredocs(text: str, start: int, pending: list[tuple[str, bool, bool]]) -> tuple[int, list[str]]:
    """Consume pending heredoc bodies starting after newline; return (end_index, nested_expansions)."""
    i = start
    n = len(text)
    expansions: list[str] = []
    for delim, strip_tabs, quoted in pending:
        lines: list[str] = []
        closed = False
        logical_parts: list[str] = []
        while i < n:
            nl = text.find("\n", i)
            if nl == -1:
                line = text[i:]
                i = n
            else:
                line = text[i:nl]
                i = nl + 1
            if not quoted:
                trailing_bs = len(line) - len(line.rstrip("\\"))
                if trailing_bs % 2 == 1 and i < n:
                    logical_parts.append(line[:-1])
                    continue
                logical_line = "".join(logical_parts) + line
                logical_parts.clear()
                check = logical_line.lstrip("\t") if strip_tabs else logical_line
                if check == delim:
                    closed = True
                    break
                # Expansion scanning must see the same joined lines as Bash.
                lines.append(check)
            elif (line.lstrip("\t") if strip_tabs else line) == delim:
                closed = True
                break
        if not closed:
            raise _ShellParseError("unclosed heredoc")
        if not quoted and lines:
            expansions.extend(_scan_unquoted_expansions("\n".join(lines)))
    return i, expansions


def _extract_command_substitutions(text: str) -> tuple[list[str], list[str]]:
    """Split a shell string on unquoted operators and collect $(...) / `...` contents."""
    segments: list[str] = []
    nested_raw: list[str] = []
    pending_heredocs: list[tuple[str, bool, bool]] = []
    buf: list[str] = []
    in_single = False
    in_double = False
    i = 0
    n = len(text)

    def flush() -> None:
        seg = "".join(buf).strip()
        buf.clear()
        if seg:
            segments.append(seg)

    while i < n:
        ch = text[i]
        if in_single:
            buf.append(ch)
            if ch == "'":
                in_single = False
            i += 1
            continue

        if ch == "\\" and i + 1 < n:
            buf.append(ch)
            buf.append(text[i + 1])
            i += 2
            continue

        if ch == "`":
            end, inner = _consume_backtick(text, i)
            nested_raw.append(inner)
            buf.append(text[i:end])
            i = end
            continue

        if ch == "$" and i + 1 < n and text[i + 1] == "(":
            end, commands = _consume_dollar_paren(text, i)
            nested_raw.extend(commands)
            buf.append(text[i:end])
            i = end
            continue

        if in_double:
            buf.append(ch)
            if ch == '"':
                in_double = False
            i += 1
            continue

        if ch == "'":
            in_single = True
            buf.append(ch)
            i += 1
            continue
        if ch == '"':
            in_double = True
            buf.append(ch)
            i += 1
            continue

        if ch == "#" and (not buf or buf[-1].isspace()):
            while i < n and text[i] != "\n":
                i += 1
            continue

        if text.startswith("<<<", i):
            buf.append("<<<")
            i += 3
            continue

        if text.startswith("<<", i):
            end, spec = _parse_heredoc_delimiter(text, i)
            buf.append(text[i:end])
            if spec is not None:
                pending_heredocs.append(spec)
            i = end
            continue

        if text.startswith("&&", i) or text.startswith("||", i):
            flush()
            i += 2
            continue

        if ch == "\n":
            flush()
            i += 1
            if pending_heredocs:
                i, expansions = _consume_heredocs(text, i, pending_heredocs)
                nested_raw.extend(expansions)
                pending_heredocs.clear()
            continue

        if ch in {";", "|", "&", "(", ")"}:
            flush()
            i += 1
            continue

        buf.append(ch)
        i += 1

    if in_single or in_double:
        raise _ShellParseError("unclosed quote")
    if pending_heredocs:
        raise _ShellParseError("unclosed heredoc")
    flush()

    all_segments = list(segments)
    for sub in nested_raw:
        all_segments.extend(_extract_command_substitutions(sub)[0])
    return all_segments, nested_raw


def _split_shell_segments(command_line: str) -> list[str]:
    segments, _ = _extract_command_substitutions(command_line)
    return segments


_ASSIGNMENT_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=")


def _strip_assignments(tokens: list[str]) -> list[str]:
    idx = 0
    while idx < len(tokens) and _ASSIGNMENT_RE.match(tokens[idx]):
        idx += 1
    return tokens[idx:]


def _unwrap_wrappers(tokens: list[str]) -> tuple[list[list[str]], bool]:
    """Return command token lists to evaluate (outermost + unwrapped) and ask_env flag."""
    results: list[list[str]] = []
    ask_wrapper = False
    cur = _strip_assignments(tokens)
    while cur and cur[0] in {"!", "{", "if", "elif", "then", "else", "do", "while", "until"}:
        cur = _strip_assignments(cur[1:])

    if not cur:
        return results, ask_wrapper

    results.append(cur)
    while cur:
        base = os.path.basename(cur[0])
        rest = cur[1:]
        if base in PREFIX_WRAPPERS:
            idx = 0
            while idx < len(rest) and rest[idx].startswith("-"):
                if rest[idx] == "--":
                    idx += 1
                    break
                idx += 2 if rest[idx] in PREFIX_WRAPPERS[base] else 1
            cur = _strip_assignments(rest[idx:])
        elif base == "nice":
            idx = 0
            while idx < len(rest):
                t = rest[idx]
                if t == "--":
                    idx += 1
                    break
                if t in {"-n", "--adjustment"}:
                    idx += 2
                elif t.startswith("--adjustment=") or (t.startswith("-") and t[1:].isdigit()):
                    idx += 1
                elif t.startswith("-n") and len(t) > 2:
                    idx += 1
                else:
                    break
            cur = _strip_assignments(rest[idx:])
        elif base == "timeout":
            idx = 0
            while idx < len(rest):
                t = rest[idx]
                if t == "--":
                    idx += 1
                    break
                if t in {"-k", "--kill-after", "-s", "--signal"}:
                    idx += 2
                elif t.startswith("--kill-after=") or t.startswith("--signal=") or t in {
                    "--preserve-status",
                    "--foreground",
                    "-v",
                    "--verbose",
                }:
                    idx += 1
                elif t.startswith("-"):
                    idx += 1
                else:
                    # duration argument
                    idx += 1
                    break
            cur = _strip_assignments(rest[idx:])
        elif base == "env":
            ask_wrapper = True
            idx = 0
            while idx < len(rest):
                t = rest[idx]
                if t == "--":
                    idx += 1
                    break
                if t in {"-u", "--unset", "-C", "--chdir", "-a", "--argv0"}:
                    idx += 2
                elif t in {"-S", "--split-string"}:
                    if idx + 1 < len(rest):
                        try:
                            split_toks = shlex.split(rest[idx + 1])
                            cur = _strip_assignments(split_toks + rest[idx + 2 :])
                            idx = -1
                        except ValueError:
                            pass
                    break
                elif t.startswith("--unset=") or t.startswith("--chdir=") or t.startswith("--argv0=") or t in {
                    "-i",
                    "--ignore-environment",
                    "-0",
                    "--null",
                    "-v",
                    "--debug",
                    "-",
                }:
                    idx += 1
                elif t.startswith("-"):
                    idx += 1
                else:
                    break
            if idx != -1:
                cur = _strip_assignments(rest[idx:])
        elif base == "command":
            if not (rest and rest[0] == "-v"):
                ask_wrapper = True
            idx = 0
            while idx < len(rest) and rest[idx].startswith("-") and rest[idx] != "--":
                idx += 1
            if idx < len(rest) and rest[idx] == "--":
                idx += 1
            cur = _strip_assignments(rest[idx:])
        else:
            break
        if cur:
            results.append(cur)

    return results, ask_wrapper


def _has_short_flag(token: str, chars: str) -> bool:
    return token.startswith("-") and not token.startswith("--") and len(token) > 1 and any(c in token[1:] for c in chars)


def _is_root_rm_operand(operand: str) -> bool:
    if not operand:
        return False
    if operand.endswith("/*") and operand[:-2].rstrip("/") == "":
        return True
    stripped = operand.rstrip("/")
    if stripped == "":
        return True
    return os.path.normpath(operand) == "/"


def _parse_git(tokens: list[str]) -> tuple[bool, str | None, list[str]]:
    """Return (has_denied_global_config, subcommand, sub_args)."""
    idx = 1
    denied_global = False
    n = len(tokens)
    while idx < n:
        t = tokens[idx]
        if t == "--":
            idx += 1
            break
        if t == "-c" or t.startswith("-c") or t == "--config-env" or t.startswith("--config-env="):
            denied_global = True
            if t in {"-c", "--config-env"}:
                idx += 2
            else:
                idx += 1
            continue
        if t in GIT_GLOBAL_VALUE_FLAGS:
            idx += 2
            continue
        if any(t.startswith(flag + "=") for flag in GIT_GLOBAL_VALUE_FLAGS if flag.startswith("--")):
            idx += 1
            continue
        if t.startswith("-C") and len(t) > 2:
            idx += 1
            continue
        if t.startswith("-"):
            idx += 1
            continue
        return denied_global, t, tokens[idx + 1 :]
    return denied_global, None, []


def _git_config_is_read_only(sub_args: list[str]) -> bool:
    read_flags = {"--get", "--get-all", "--get-regexp", "--get-urlmatch", "--list", "-l"}
    write_flags = {
        "--unset",
        "--unset-all",
        "--add",
        "--replace-all",
        "--edit",
        "-e",
        "--rename-section",
        "--remove-section",
    }
    saw_read = False
    for tok in sub_args:
        if tok == "--":
            break
        if tok in write_flags or _has_short_flag(tok, "e"):
            return False
        if tok in read_flags or any(tok.startswith(f + "=") for f in ("--get", "--get-all", "--get-regexp", "--get-urlmatch")):
            saw_read = True
        if _has_short_flag(tok, "l"):
            saw_read = True
    if not saw_read:
        return False
    joined = " ".join(sub_args)
    if "core.sshCommand" in joined or ("alias." in joined and "!" in joined):
        return False
    return True


def _check_git_deny(tokens: list[str]) -> str | None:
    denied_global, subcmd, sub_args = _parse_git(tokens)
    if denied_global:
        return "git -c / --config-env is denied."
    if not subcmd:
        return None

    if subcmd == "config":
        if not _git_config_is_read_only(sub_args):
            return "Mutating git config is denied."
        return None

    # Inspect options before `--` and positional args separately.
    before_dd: list[str] = []
    after_dd: list[str] = []
    if "--" in sub_args:
        pos = sub_args.index("--")
        before_dd = sub_args[:pos]
        after_dd = sub_args[pos + 1 :]
    else:
        before_dd = sub_args

    if subcmd in {"push", "send-pack"}:
        for tok in before_dd:
            if (
                tok in {"-f", "--force", "--force-with-lease", "--force-if-includes", "--mirror"}
                or tok.startswith("--force-with-lease=")
                or _has_short_flag(tok, "f")
            ):
                return f"Force/mirror git {subcmd} is denied."
        positional = [t for t in before_dd if not t.startswith("-")] + after_dd
        if any(p.startswith("+") for p in positional):
            return f"Refspec force git {subcmd} (+ref) is denied."

    elif subcmd == "clean":
        if any(tok in {"-f", "--force"} or _has_short_flag(tok, "f") for tok in before_dd):
            return "git clean -f is denied."

    elif subcmd == "bisect":
        positional = [t for t in before_dd if not t.startswith("-")] + after_dd
        if positional and positional[0] == "run":
            return "git bisect run is denied."

    elif subcmd == "rebase":
        for tok in before_dd:
            if tok in {"-x", "--exec"} or tok.startswith("--exec=") or tok.startswith("-x") or _has_short_flag(tok, "x"):
                return "git rebase --exec is denied."

    elif subcmd == "archive":
        if any(tok == "--remote" or tok.startswith("--remote=") for tok in before_dd):
            return "git archive --remote is denied."

    elif subcmd in {"show", "diff", "log"}:
        if any(tok in {"--ext-diff", "--textconv"} for tok in before_dd):
            return f"git {subcmd} --ext-diff/--textconv is denied."

    elif subcmd == "grep":
        for tok in before_dd:
            if (
                tok in {"-O", "--open-files-in-pager"}
                or tok.startswith("--open-files-in-pager=")
                or _has_short_flag(tok, "O")
            ):
                return "git grep --open-files-in-pager (-O) is denied."

    return None


def _gh_extract_positionals(args: list[str]) -> list[str]:
    positionals: list[str] = []
    skip_value = False
    for tok in args:
        if skip_value:
            skip_value = False
        elif tok in GH_GLOBAL_VALUE_FLAGS:
            skip_value = True
        elif not tok.startswith("-"):
            positionals.append(tok)
    return positionals


def _gh_api_method(args: list[str]) -> str | None:
    i = 0
    while i < len(args):
        t = args[i]
        if t == "--":
            break
        if t in {"-X", "--method"} and i + 1 < len(args):
            return args[i + 1]
        if t.startswith("--method="):
            return t.split("=", 1)[1]
        if t.startswith("-X") and len(t) > 2:
            return t[2:]
        i += 1
    return None


def _check_segment_deny(tokens: list[str]) -> str | None:
    if not tokens:
        return None
    cmd = os.path.basename(tokens[0])
    args = tokens[1:]

    if cmd in {"sudo", "doas"}:
        return f"Privilege escalation via {cmd} is denied."

    if cmd == "rm":
        has_recursive = False
        operands: list[str] = []
        past_dd = False
        for tok in args:
            if not past_dd and tok == "--":
                past_dd = True
                continue
            if not past_dd and tok.startswith("-"):
                if tok == "--recursive" or _has_short_flag(tok, "rR"):
                    has_recursive = True
            else:
                operands.append(tok)
        if has_recursive and any(_is_root_rm_operand(op) for op in operands):
            return "Recursive rm targeting / is denied."

    if cmd == "git":
        return _check_git_deny(tokens)

    if cmd == "gh":
        pos = _gh_extract_positionals(args)
        if len(pos) >= 2 and pos[0] == "repo" and pos[1] == "delete":
            return "gh repo delete is denied."
        if pos and pos[0] == "api":
            method = _gh_api_method(args[args.index("api") + 1 :] if "api" in args else args)
            if method and method.upper() == "DELETE":
                return "gh api DELETE is denied."

    if cmd == "rg":
        for tok in args:
            if tok == "--":
                break
            if tok in {"--pre", "--pre-glob"} or tok.startswith("--pre=") or tok.startswith("--pre-glob="):
                return "rg --pre / --pre-glob is denied."

    if cmd == "fd":
        for tok in args:
            if tok == "--":
                break
            if (
                tok in {"-x", "-X", "--exec", "--exec-batch"}
                or tok.startswith("--exec=")
                or tok.startswith("--exec-batch=")
                or _has_short_flag(tok, "xX")
            ):
                return "fd --exec / -x / -X is denied."

    return None


def _check_curl_ask(args: list[str]) -> str | None:
    for value in args:
        low = value.lower()
        if "ftp://" in low or "ftps://" in low:
            return "curl FTP transfer requires confirmation."
        if "authorization:" in low:
            return "curl Authorization header requires confirmation."

    write_methods = {"POST", "PUT", "PATCH", "DELETE"}
    past_dd = False
    i = 0
    while i < len(args):
        tok = args[i]
        if not past_dd and tok == "--":
            past_dd = True
            i += 1
            continue
        if not past_dd:
            if tok in {
                "-o",
                "-O",
                "--output",
                "--remote-name",
                "-d",
                "--data",
                "--data-raw",
                "--data-binary",
                "--data-urlencode",
                "-F",
                "--form",
                "-T",
                "--upload-file",
                "-u",
                "--user",
                "-b",
                "--cookie",
                "-E",
                "--cert",
                "--key",
                "--netrc",
                "--netrc-file",
                "--netrc-optional",
            }:
                return f"curl {tok} requires confirmation."
            if any(
                tok.startswith(prefix)
                for prefix in (
                    "--output=",
                    "--data=",
                    "--data-raw=",
                    "--data-binary=",
                    "--data-urlencode=",
                    "--form=",
                    "--upload-file=",
                    "--user=",
                    "--cookie=",
                    "--cert=",
                    "--key=",
                    "--netrc-file=",
                )
            ):
                return f"curl {tok.split('=', 1)[0]} requires confirmation."
            if tok == "--request" and i + 1 < len(args):
                i += 1
                if args[i].upper() in write_methods:
                    return f"curl {tok} {args[i]} requires confirmation."
            elif tok.startswith("--request=") and tok.split("=", 1)[1].upper() in write_methods:
                return f"curl {tok} requires confirmation."
            elif tok.startswith("-") and not tok.startswith("--"):
                for offset, flag in enumerate(tok[1:], start=1):
                    if flag in "oOdFTubE":
                        return f"curl {tok} requires confirmation."
                    if flag == "X":
                        method = tok[offset + 1 :]
                        if not method and i + 1 < len(args):
                            i += 1
                            method = args[i]
                        if method.upper() in write_methods:
                            return "curl write request method requires confirmation."
                        break
                    # These short options also consume the rest of the token
                    # (or the next token), so a value is never a flag cluster.
                    if flag in "ACDHhKPUQYcemrtwxyz":
                        if offset + 1 == len(tok) and i + 1 < len(args):
                            i += 1
                        break
        i += 1
    return None


def _check_git_ask(tokens: list[str]) -> str | None:
    _, subcmd, sub_args = _parse_git(tokens)
    if not subcmd:
        return None

    if subcmd in GIT_ASK_SUBCOMMANDS:
        return f"git {subcmd} requires confirmation."

    before_dd = sub_args[: sub_args.index("--")] if "--" in sub_args else sub_args
    positional = [t for t in before_dd if not t.startswith("-")] + (
        sub_args[sub_args.index("--") + 1 :] if "--" in sub_args else []
    )

    if subcmd == "pull":
        has_ff_only = "--ff-only" in before_dd
        has_blocked = any(
            t in {"--no-ff", "--ff", "--rebase", "-r"} or t.startswith("--rebase=") or _has_short_flag(t, "r")
            for t in before_dd
        )
        if not has_ff_only or has_blocked:
            return "git pull without --ff-only requires confirmation."

    elif subcmd == "stash":
        if not (positional and positional[0] == "list"):
            return "git stash mutations require confirmation."

    elif subcmd == "ls-remote":
        if not (
            tokens[0] in {"git", "/usr/bin/git"}
            and len(sub_args) == 2
            and sub_args[0] in ALLOWLISTED_LS_REMOTE_URLS
            and sub_args[1] == "HEAD"
            and tokens[1] == "ls-remote"
        ):
            return "git ls-remote requires confirmation."

    elif subcmd == "commit":
        if any(t == "--amend" or t.startswith("--amend=") for t in before_dd):
            return "git commit --amend requires confirmation."

    elif subcmd == "branch":
        if any(
            t in {"--delete", "--force", "--move", "--copy"} or _has_short_flag(t, "dDfmMC")
            for t in before_dd
        ):
            return "Destructive/renaming git branch requires confirmation."

    elif subcmd == "tag":
        if any(t in {"--delete", "--force"} or _has_short_flag(t, "df") for t in before_dd):
            return "Destructive/forced git tag requires confirmation."

    elif subcmd == "worktree":
        if positional and positional[0] == "remove":
            if any(t == "--force" or _has_short_flag(t, "f") for t in before_dd):
                return "Forced git worktree remove requires confirmation."

    elif subcmd == "submodule":
        if positional and positional[0] == "add":
            return "git submodule add requires confirmation."

    elif subcmd == "gc":
        if any(t == "--prune" or t.startswith("--prune=") for t in before_dd):
            return "git gc --prune requires confirmation."

    elif subcmd == "reflog":
        if positional and positional[0] in {"delete", "expire"}:
            return f"git reflog {positional[0]} requires confirmation."

    elif subcmd == "notes":
        if positional and positional[0] in {"remove", "prune"}:
            return f"git notes {positional[0]} requires confirmation."

    return None


def _check_gh_ask(args: list[str]) -> str | None:
    pos = _gh_extract_positionals(args)
    if not pos:
        return None
    top = pos[0]
    if top in GH_ASK_TOP_LEVEL:
        return f"gh {top} requires confirmation."
    if top in GH_ASK_SUBCOMMANDS and len(pos) >= 2 and pos[1] in GH_ASK_SUBCOMMANDS[top]:
        return f"gh {top} {pos[1]} requires confirmation."
    if top == "api":
        api_args = args[args.index("api") + 1 :] if "api" in args else args
        for tok in api_args:
            if tok == "--":
                break
            if tok in {"-X", "--method", "-f", "--raw-field", "-F", "--field", "--input"}:
                return f"gh api {tok} requires confirmation."
            if any(tok.startswith(p) for p in ("--method=", "--raw-field=", "--field=", "--input=")):
                return f"gh api {tok.split('=', 1)[0]} requires confirmation."
            if (tok.startswith("-X") or tok.startswith("-f") or tok.startswith("-F")) and len(tok) >= 2:
                return f"gh api {tok[:2]} requires confirmation."
    return None


def _check_segment_ask(tokens: list[str]) -> str | None:
    if not tokens:
        return None
    cmd = os.path.basename(tokens[0])
    args = tokens[1:]

    if cmd in SIMPLE_ASK_COMMANDS:
        return f"Command {cmd} requires confirmation."

    if cmd == "command":
        if not (len(args) >= 1 and args[0] == "-v"):
            return "command builtin requires confirmation."

    if cmd == "printenv":
        if not (tokens[0] in {"printenv", "/usr/bin/printenv"} and " ".join(args) in SAFE_PRINTENV_OPERANDS):
            return "printenv requires confirmation."

    if cmd == "find":
        if any(tok in {"-exec", "-execdir", "-ok", "-okdir", "-delete"} for tok in args):
            return "find -exec/-delete requires confirmation."

    if cmd == "tar":
        if any(tok == "--extract" or _has_short_flag(tok, "x") for tok in args if tok != "--"):
            return "tar extraction requires confirmation."
        if args and not args[0].startswith("-") and "x" in args[0]:
            return "tar extraction requires confirmation."

    if cmd == "curl":
        return _check_curl_ask(args)

    positional = [t for t in args if not t.startswith("-")]
    if cmd in {"npm", "pnpm", "yarn", "bun"}:
        if positional and positional[0] in {"i", "install", "add"}:
            return f"{cmd} {positional[0]} requires confirmation."
        if cmd == "yarn" and len(positional) >= 2 and positional[0] == "global" and positional[1] == "add":
            return "yarn global add requires confirmation."

    if cmd in {"pip", "pip3"} and positional and positional[0] in {"install", "uninstall"}:
        return f"{cmd} {positional[0]} requires confirmation."

    if cmd == "uv" and len(positional) >= 2 and positional[0] == "tool" and positional[1] == "install":
        return "uv tool install requires confirmation."

    if cmd in {"apt", "apt-get", "brew", "cargo", "go", "make"} and positional and positional[0] == "install":
        return f"{cmd} install requires confirmation."

    if cmd in {"python", "python3"}:
        # Scan Python interpreter flags only up to the script path or `--`.
        idx = 0
        while idx < len(args):
            tok = args[idx]
            if tok == "--":
                break
            if tok in {"-W", "-X", "--check-hash-based-pycs"}:
                idx += 2
                continue
            if tok.startswith("--"):
                idx += 1
                continue
            if tok.startswith("-") and len(tok) > 1:
                if "c" in tok[1:]:
                    return f"{cmd} -c inline execution requires confirmation."
                if tok == "-m":
                    if idx + 2 < len(args) and args[idx + 1] == "pip" and args[idx + 2] in {"install", "uninstall"}:
                        return f"{cmd} -m pip {args[idx + 2]} requires confirmation."
                    break
                if tok == "-mpip":
                    if idx + 1 < len(args) and args[idx + 1] in {"install", "uninstall"}:
                        return f"{cmd} -m pip {args[idx + 1]} requires confirmation."
                    break
                idx += 1
                continue
            break

    if cmd in {"node", "ruby", "perl"}:
        for tok in args:
            if tok == "--" or not tok.startswith("-"):
                break
            if tok in {"-e", "--eval"} or tok.startswith("--eval=") or _has_short_flag(tok, "e"):
                return f"{cmd} -e/--eval requires confirmation."

    if cmd in {"sh", "bash", "zsh", "dash", "ksh"}:
        i = 0
        while i < len(args):
            tok = args[i]
            if tok == "--":
                i += 1
                break
            if tok == "-":
                return f"Interactive or stdin {cmd} requires confirmation."
            if not tok.startswith(("-", "+")):
                break  # remaining arguments belong to the script
            # Shell invocation accepts both signs for short options; Bash reads
            # stdin for +s as well as -s, even when operands follow.
            short_opts = "" if tok.startswith(("--", "++")) else tok[1:]
            if "s" in short_opts:
                return f"Interactive or stdin {cmd} requires confirmation."
            if "c" in short_opts:
                break  # remaining arguments belong to the inline command
            if "o" in short_opts or "O" in short_opts or tok in {"--rcfile", "--init-file"}:
                i += 1
            i += 1
        if i >= len(args):
            return f"Interactive or stdin {cmd} requires confirmation."

    if cmd == "az" and positional and positional[0] == "login":
        return "az login requires confirmation."
    if cmd == "aws" and positional and positional[0] == "configure":
        return "aws configure requires confirmation."
    if cmd == "gcloud" and positional and positional[0] == "auth":
        return "gcloud auth requires confirmation."
    if cmd == "docker" and positional and positional[0] == "login":
        return "docker login requires confirmation."
    if cmd == "kubectl":
        if positional and positional[0] in {"apply", "delete"}:
            return f"kubectl {positional[0]} requires confirmation."
        if len(positional) >= 2 and positional[0] == "config" and positional[1] == "set-credentials":
            return "kubectl config set-credentials requires confirmation."
    if cmd == "terraform" and positional and positional[0] in {"apply", "destroy"}:
        return f"terraform {positional[0]} requires confirmation."

    if cmd == "git":
        return _check_git_ask(tokens)

    if cmd == "gh":
        return _check_gh_ask(args)

    if cmd == "yq":
        for tok in args:
            if tok == "--":
                break
            if tok == "--inplace" or tok.startswith("--inplace=") or _has_short_flag(tok, "i"):
                return "yq in-place edit requires confirmation."

    return None


def _inline_script(tokens: list[str]) -> str | None:
    """Return the code in `sh -c CODE` or `eval CODE`, or None."""
    cmd = os.path.basename(tokens[0])
    args = tokens[1:]
    if cmd == "eval":
        return " ".join(args)
    if cmd not in SHELLS:
        return None
    inline = False
    idx = 0
    while idx < len(args) and args[idx].startswith(("-", "+")) and args[idx] not in {"-", "--"}:
        tok = args[idx]
        if tok.startswith("--command="):
            return tok.split("=", 1)[1]
        short_opts = "" if tok.startswith(("--", "++")) else tok[1:]
        inline = inline or "c" in short_opts or tok == "--command"
        if "o" in short_opts or "O" in short_opts or tok in {"--rcfile", "--init-file"}:
            idx += 1
        idx += 1
    if idx < len(args) and args[idx] == "--":
        idx += 1
    return args[idx] if inline and idx < len(args) else None


def _evaluate_command_paths(tokens: list[str], cwd: str, home: Path) -> dict[str, str]:
    """Apply the file rules to operands that name a file."""
    results = []
    for tok in tokens[1:]:
        # --file=PATH, curl's @PATH and unspaced redirections.
        path = re.sub(r"^(?:--[\w-]+=|\d*[<>]+&?|@)+", "", tok)
        if not path or "\n" in path:
            continue
        # `rg process.env` is a search, not a file, unless such a file exists.
        if "/" not in path and not path.startswith((".", "~")):
            if not os.path.exists(os.path.join(cwd or os.getcwd(), path)):
                continue
        result = _evaluate_path(path, False, cwd, home)
        # A pattern can still look like a file name, so ask instead of refusing,
        # except for the credential folders.
        if result["decision"] == "deny" and "protected path" not in result.get("reason", ""):
            result = _decision("force_ask", f"Command names the sensitive file {os.path.basename(path)}.")
        results.append(result)
    return _strictest(results)


def _evaluate_command_line(
    command_line: str, cwd: str = "", home: Path | None = None, depth: int = 0
) -> dict[str, str]:
    if depth > 10:
        return _decision("force_ask", "Deeply nested shell commands require confirmation.")
    home = home if home is not None else Path.home()
    try:
        segments = _split_shell_segments(command_line)
    except (_ShellParseError, RecursionError):
        for pat in RAW_FALLBACK_DENY_PATTERNS:
            if pat.search(command_line):
                return _decision("deny", "Command matched safety deny rule.")
        return _decision("force_ask", "Unbalanced shell quotes or substitutions require confirmation.")

    tokenized_groups: list[tuple[list[list[str]], bool]] = []
    for seg in segments:
        try:
            raw_tokens = shlex.split(seg)
        except ValueError:
            for pat in RAW_FALLBACK_DENY_PATTERNS:
                if pat.search(command_line):
                    return _decision("deny", "Command matched safety deny rule.")
            return _decision("force_ask", "Unparseable shell segment requires confirmation.")
        if raw_tokens:
            tokenized_groups.append(_unwrap_wrappers(raw_tokens))

    # Precedence: deny > force_ask > allow across every segment.
    for cmd_lists, _ in tokenized_groups:
        for tokens in cmd_lists:
            reason = _check_segment_deny(tokens)
            if reason:
                return _decision("deny", reason)

    nested = []
    for cmd_lists, _ in tokenized_groups:
        for tokens in cmd_lists:
            script = _inline_script(tokens)
            if script is not None:
                nested.append(_evaluate_command_line(script, cwd, home, depth + 1))
        if cmd_lists:
            nested.append(_evaluate_command_paths(cmd_lists[0], cwd, home))
    strictest = _strictest(nested)
    if strictest["decision"] != "allow":
        return strictest

    for cmd_lists, ask_wrapper in tokenized_groups:
        if ask_wrapper:
            return _decision("force_ask", "Wrapper command requires confirmation.")
        for tokens in cmd_lists:
            reason = _check_segment_ask(tokens)
            if reason:
                return _decision("force_ask", reason)

    return _decision("allow")


def evaluate_tool_call(payload: dict[str, object], home: Path | None = None) -> dict[str, str]:
    tool_call = payload.get("toolCall")
    if not isinstance(tool_call, dict):
        return _decision("allow")

    tool_name = tool_call.get("name")
    args = tool_call.get("args")
    if not isinstance(tool_name, str) or not isinstance(args, dict):
        return _decision("allow")

    effective_home = home if home is not None else Path.home()
    cwd = payload.get("cwd") if isinstance(payload.get("cwd"), str) else ""

    cmd_line = args.get("CommandLine")
    if isinstance(cmd_line, str) and cmd_line.strip():
        return _evaluate_command_line(cmd_line, cwd, effective_home)
    return _evaluate_file_tool(tool_name, args, cwd, effective_home)


def main() -> int:
    try:
        payload = json.load(sys.stdin)
    except Exception:
        print(json.dumps(_decision("force_ask", "Failed to parse PreToolUse hook input.")))
        return 0

    if not isinstance(payload, dict):
        print(json.dumps(_decision("force_ask", "Invalid PreToolUse hook input.")))
        return 0

    result = evaluate_tool_call(payload)
    # "allow" would approve the tool outright; an empty object leaves it to
    # Antigravity's own rules, sandbox and prompts.
    print(json.dumps({} if result["decision"] == "allow" else result))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

#!/usr/bin/env python3
"""Check repository-owned dependency pins against OSV advisories."""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request
from collections.abc import Iterable
from dataclasses import dataclass, field
from itertools import count
from pathlib import Path
from typing import Any

import tomllib

ROOT = Path(__file__).resolve().parents[1]
OSV_QUERY = os.environ.get("OSV_API_URL", "https://api.osv.dev/v1/query")
GITHUB_API = os.environ.get("GITHUB_API_URL", "https://api.github.com")
ISSUE_TITLE = "Vulnerable pinned dependencies"
ISSUE_MARKER = "<!-- dotfiles:pinned-advisories -->"
ISSUE_AUTHOR = "github-actions[bot]"
SOURCE_BY_KIND = {
    "runtime": "config/mise/config.toml",
    "npm": "config/mise/config.toml",
    "artifact": "config/versions.env",
    "pypi": "config/versions.env",
    "git": "ai/pi/settings.json",
    "github-actions": ".github/workflows/",
}
# Keyed by pin file and name, so an exemption cannot hide a different pin.
NO_ADVISORY_SOURCE = {
    ("config/versions.env", "REX_VERSION"): (
        "Superlogical distributes Rex as vendor binaries with no known OSV source."
    ),
    ("config/versions.env", "AGY_VERSION"): (
        "Antigravity CLI ships binaries; no GitHub advisories or known OSV source."
    ),
}


# Exact pin name, scanned version and advisory ID. Recheck on pin updates;
# absent matches never suppress new releases or unrelated advisories.
ADVISORY_EXCEPTIONS = {
    ("kubernetes", "1.37", "CVE-2024-7598"): (
        "The APT channel is used for kubectl; this advisory affects kube-apiserver."
    ),
    ("kubernetes", "v1.37.4", "CVE-2024-7598"): (
        "Only kubectl is pinned here; this advisory affects kube-apiserver."
    ),
    ("kubernetes", "1.37", "CVE-2025-1767"): (
        "The APT channel is used for kubectl; this advisory affects kubelet gitRepo volumes."
    ),
    ("kubernetes", "v1.37.4", "CVE-2025-1767"): (
        "Only kubectl is pinned here; this advisory affects kubelet gitRepo volumes."
    ),
    ("mise", "v2026.7.18", "GHSA-g74g-rg72-j2p3"): (
        "Upstream lists v2026.7.14 as fixed, and v2026.7.18 contains that fix."
    ),
    ("python", "3.14.11", "CVE-2025-15366"): (
        "CPython includes the imaplib backport in its 3.14 changelog (gh-143921)."
    ),
    ("python", "3.14.11", "CVE-2026-103995"): (
        "CPython 3.14.11 release notes list the HTTP framing fix (gh-150751)."
    ),
    ("python", "3.14.11", "CVE-2026-115559"): (
        "CPython 3.14.11 release notes list the IMAP STARTTLS fix (gh-160369)."
    ),
    ("python", "3.14.11", "CVE-2026-115791"): (
        "CPython 3.14.11 release notes list the archive CLI shadowing fix (gh-161705)."
    ),
    ("python", "3.14.11", "CVE-2026-116566"): (
        "CPython 3.14.11 release notes list the getaddrinfo fix (gh-160898)."
    ),
    ("python", "3.14.11", "CVE-2026-124249"): (
        "CPython 3.14.11 release notes list the cookiejar policy fix (gh-161569)."
    ),
    ("python", "3.14.11", "CVE-2026-16052"): (
        "CPython 3.14.11 release notes list the Morsel attribute fix (gh-161707)."
    ),
}


# Temporary waiver for this exact stable pin and these OSV fix statuses only.
PYTHON_EXCEPTION_PIN = "3.15.3"
PYTHON_EXCEPTION_EXPIRY = "3.16.0"
PYTHON_EXCEPTION_FIXES = {
    "CVE-2026-103995": PYTHON_EXCEPTION_EXPIRY,
    "CVE-2026-107784": PYTHON_EXCEPTION_EXPIRY,
    "CVE-2026-115559": PYTHON_EXCEPTION_EXPIRY,
    "CVE-2026-115791": PYTHON_EXCEPTION_EXPIRY,
    "CVE-2026-116566": PYTHON_EXCEPTION_EXPIRY,
    "CVE-2026-16052": PYTHON_EXCEPTION_EXPIRY,
    "CVE-2026-19552": "not listed",
}


@dataclass(frozen=True)
class Pin:
    kind: str
    name: str
    version: str
    ecosystem: str
    package: str
    sources: tuple[str, ...] = field(default=())

    def __post_init__(self) -> None:
        if not self.sources:
            source = SOURCE_BY_KIND.get(self.kind)
            object.__setattr__(self, "sources", (source,) if source else ())


@dataclass(frozen=True)
class UncheckedPin:
    source: str
    name: str
    version: str
    reason: str


@dataclass(frozen=True)
class Finding:
    pin_name: str
    version: str
    advisory: str
    summary: str
    fixed: str
    sources: list[str]

    def report(self) -> dict[str, Any]:
        result = vars(self).copy()
        if self.fixed == "not listed":
            result["reason"] = "OSV lists no fixed version for this pin."
        elif self.pin_name == "python" and (
            self.fixed.split(".")[:2] != self.version.split(".")[:2]
        ):
            minor = ".".join(self.version.split(".")[:2])
            result["reason"] = f"OSV lists a fix in {self.fixed}, but not in Python {minor}."
        return result


@dataclass(frozen=True)
class AdvisoryException:
    pin_name: str
    version: str
    advisory: str
    reason: str


def _add(pins: dict[tuple[str, str, str], Pin], pin: Pin) -> None:
    key = (pin.kind, pin.name, pin.version)
    previous = pins.get(key)
    if previous:
        pins[key] = Pin(
            pin.kind,
            pin.name,
            pin.version,
            pin.ecosystem,
            pin.package,
            tuple(sorted(set(previous.sources) | set(pin.sources))),
        )
    else:
        pins[key] = pin


def _record_unmapped(
    source: str, name: str, version: str, unchecked: list[UncheckedPin]
) -> None:
    reason = NO_ADVISORY_SOURCE.get((source, name))
    if not reason:
        raise ValueError(
            f"{source}: no OSV mapping for {name}; "
            "add a mapping or a NO_ADVISORY_SOURCE reason"
        )
    unchecked.append(UncheckedPin(source, name, version, reason))


def discover_mise(
    root: Path,
    pins: dict[tuple[str, str, str], Pin],
    unchecked: list[UncheckedPin],
    manifest: dict[str, str],
) -> None:
    source = SOURCE_BY_KIND["runtime"]
    path = root / source
    tools = tomllib.loads(path.read_text()).get("tools", {})
    runtimes = {
        "go": ("Go", "stdlib"),
        "python": ("Bitnami", "python"),
        "java": ("Bitnami", "java"),
        "node": ("Bitnami", "node"),
        "ruby": ("Bitnami", "ruby"),
    }
    git_tools = {
        "neovim": "github.com/neovim/neovim",
        "git-lfs": "github.com/git-lfs/git-lfs",
    }
    pypi_tools = {"ruff", "ty"}
    for name, value in tools.items():
        version = value.get("version") if isinstance(value, dict) else value
        if not isinstance(version, str):
            raise TypeError(f"{path}: mise tool {name} has no fixed version")
        if name.startswith("npm:"):
            package = name.removeprefix("npm:")
            _add(
                pins,
                Pin(
                    "npm",
                    package,
                    version,
                    "npm",
                    package,
                    ("config/mise/config.toml",),
                ),
            )
        elif name in runtimes:
            ecosystem, package = runtimes[name]
            if name == "go" and re.fullmatch(r"\d+\.\d+", version):
                # Scan the channel using the checked-in patch, not whatever a
                # particular host happens to have installed. Merge both sources.
                exact = manifest.get("GO_VERSION", "")
                if not re.fullmatch(rf"{re.escape(version)}\.\d+", exact):
                    raise ValueError(
                        f"{path}: Go channel {version} needs a matching GO_VERSION patch"
                    )
                _add(pins, Pin("artifact", name, exact, ecosystem, package, (source,)))
            else:
                if name == "java":
                    temurin = re.fullmatch(
                        r"temurin-(\d+\.\d+\.\d+(?:\.\d+)?)\+\d+\.\d+\.LTS", version
                    )
                    if temurin:
                        version = temurin[1]  # OSV's Java version omits vendor and build.
                _add(pins, Pin("runtime", name, version, ecosystem, package))
        elif name in git_tools:
            _add(
                pins,
                Pin(
                    "git",
                    name,
                    version,
                    "GIT",
                    git_tools[name],
                    ("config/mise/config.toml",),
                ),
            )
        elif name in pypi_tools:
            _add(
                pins,
                Pin("pypi", name, version, "PyPI", name, ("config/mise/config.toml",)),
            )
        else:
            _record_unmapped(source, name, version, unchecked)


def manifest_values(root: Path) -> dict[str, str]:
    path = root / SOURCE_BY_KIND["artifact"]
    values: dict[str, str] = {}
    for raw in path.read_text().splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        values[key.strip()] = value.strip().strip("\"'")
    return values


def discover_manifest(
    values: dict[str, str],
    pins: dict[tuple[str, str, str], Pin],
    unchecked: list[UncheckedPin],
) -> None:
    source = SOURCE_BY_KIND["artifact"]
    packages = {
        "MISE_VERSION": ("GIT", "github.com/jdx/mise"),
        "KREW_VERSION": ("Go", "sigs.k8s.io/krew"),
        "YQ_VERSION": ("GIT", "github.com/mikefarah/yq"),
        "FISH_VERSION": ("GIT", "github.com/fish-shell/fish-shell"),
        "STARSHIP_VERSION": ("GIT", "github.com/starship/starship"),
        "UV_VERSION": ("PyPI", "uv"),
        "REX_RUNE_VERSION": ("GIT", "github.com/shuv1337/rex-rune"),
        "CODEX_VERSION": ("GIT", "github.com/openai/codex"),
        "PI_VERSION": ("npm", "@earendil-works/pi-coding-agent"),
        "CLAUDE_CODE_VERSION": ("npm", "@anthropic-ai/claude-code"),
        "COPILOT_CLI_VERSION": ("npm", "@github/copilot"),
        "CODERABBIT_CLI_VERSION": ("GIT", "github.com/coderabbitai/coderabbit"),
        "JQ_VERSION": ("GIT", "github.com/jqlang/jq"),
        "GIT_LFS_VERSION": ("GIT", "github.com/git-lfs/git-lfs"),
        "KIND_VERSION": ("Go", "sigs.k8s.io/kind"),
        "HOME_ASSISTANT_VERSION": ("PyPI", "homeassistant"),
        "NTFY_VERSION": ("Go", "heckel.io/ntfy/v2"),
        "SHELLCHECK_VERSION": ("GIT", "github.com/koalaman/shellcheck"),
        "SHFMT_VERSION": ("Go", "mvdan.cc/sh/v3"),
        "KUBECTL_VERSION": ("Go", "k8s.io/kubernetes"),
        "AZURE_CLI_VERSION": ("PyPI", "azure-cli"),
        "GO_VERSION": ("Go", "stdlib"),
        "NERD_FONTS_VERSION": ("GIT", "github.com/ryanoasis/nerd-fonts"),
    }
    for key, value in values.items():
        if key in packages:
            ecosystem, package = packages[key]
            kind = "pypi" if ecosystem == "PyPI" else "artifact"
            name = "go" if key == "GO_VERSION" else package.rsplit("/", 1)[-1]
            _add(pins, Pin(kind, name, value, ecosystem, package))
        elif key.endswith("_VERSION"):
            _record_unmapped(source, key, value, unchecked)
    channel = values.get("KUBERNETES_CHANNEL")
    if channel:
        _add(
            pins,
            Pin(
                "artifact", "kubernetes", channel.lstrip("v"), "Go", "k8s.io/kubernetes"
            ),
        )


def discover_pi(root: Path, pins: dict[tuple[str, str, str], Pin]) -> None:
    path = root / "ai/pi/settings.json"
    settings = json.loads(path.read_text())
    for item in settings.get("packages", []):
        source = item if isinstance(item, str) else item.get("source", "")
        if source.startswith("npm:"):
            specifier = source.removeprefix("npm:")
            match = re.fullmatch(r"(@[^/]+/[^@]+|[^@]+)@([^@]+)", specifier)
            if match:
                package, version = match.groups()
                _add(
                    pins,
                    Pin(
                        "npm",
                        package,
                        version,
                        "npm",
                        package,
                        ("ai/pi/settings.json",),
                    ),
                )
        elif source.startswith("git:github.com/"):
            match = re.fullmatch(r"git:(github\.com/[^@]+)@([^@]+)", source)
            if match:
                repository, version = match.groups()
                _add(
                    pins,
                    Pin(
                        "git",
                        repository.removeprefix("github.com/"),
                        version,
                        "GIT",
                        repository,
                        ("ai/pi/settings.json",),
                    ),
                )


def discover_actions(root: Path, pins: dict[tuple[str, str, str], Pin]) -> None:
    pattern = re.compile(r"\buses:\s*([^\s#]+)@([^\s#]+)")
    for path in sorted((root / ".github/workflows").glob("*.y*ml")):
        relative = str(path.relative_to(root))
        for action, version in pattern.findall(path.read_text()):
            if action.startswith(("./", "docker://")):
                continue
            _add(
                pins,
                Pin(
                    "github-actions",
                    action,
                    version,
                    "GitHub Actions",
                    action,
                    (relative,),
                ),
            )


def discover_pins(root: Path = ROOT) -> tuple[list[Pin], list[UncheckedPin]]:
    pins: dict[tuple[str, str, str], Pin] = {}
    unchecked: list[UncheckedPin] = []
    manifest = manifest_values(root)
    discover_manifest(manifest, pins, unchecked)
    discover_mise(root, pins, unchecked, manifest)
    discover_pi(root, pins)
    discover_actions(root, pins)
    return (
        sorted(pins.values(), key=lambda pin: (pin.kind, pin.name, pin.version)),
        sorted(unchecked, key=lambda pin: (pin.source, pin.name)),
    )


def post_json(url: str, payload: dict[str, Any], token: str | None = None) -> Any:
    headers = {
        "Content-Type": "application/json",
        "User-Agent": "dotfiles-pinned-advisories",
    }
    if token:
        headers["Authorization"] = f"Bearer {token}"
    request = urllib.request.Request(
        url, data=json.dumps(payload).encode(), headers=headers, method="POST"
    )
    with urllib.request.urlopen(request, timeout=20) as response:
        return json.load(response)


def request_json(
    method: str, url: str, *, token: str, payload: dict[str, Any] | None = None
) -> Any:
    headers = {
        "Accept": "application/vnd.github+json",
        "Authorization": f"Bearer {token}",
        "User-Agent": "dotfiles-pinned-advisories",
        "X-GitHub-Api-Version": "2022-11-28",
    }
    data = json.dumps(payload).encode() if payload is not None else None
    if data is not None:
        headers["Content-Type"] = "application/json"
    request = urllib.request.Request(url, data=data, headers=headers, method=method)
    with urllib.request.urlopen(request, timeout=20) as response:
        return json.load(response)


def _version_key(value: str) -> tuple[int, ...]:
    return tuple(int(piece) for piece in re.findall(r"\d+", value))


def _fixed_version(advisory: dict[str, Any], pin: Pin) -> str:
    current = _version_key(pin.version)
    candidates: list[str] = []
    for affected in advisory.get("affected", []):
        package = affected.get("package", {})
        if (
            package.get("ecosystem") != pin.ecosystem
            or package.get("name") != pin.package
        ):
            continue
        for version_range in affected.get("ranges", []):
            introduced = "0"
            for event in version_range.get("events", []):
                if "introduced" in event:
                    introduced = event["introduced"]
                fixed = event.get("fixed")
                if fixed and _version_key(introduced) <= current < _version_key(fixed):
                    candidates.append(fixed)
                    break
    return min(candidates, key=_version_key) if candidates else "not listed"


def _advisory_id(advisory: dict[str, Any]) -> str:
    aliases = advisory.get("aliases", [])
    for prefix in ("CVE-", "GHSA-"):
        match = next((item for item in aliases if item.startswith(prefix)), None)
        if match:
            return match
    return str(advisory.get("id", "unknown"))


def python_release_published(version: str) -> bool:
    name = f"Python {version}"
    query = urllib.parse.urlencode({"name": name})
    url = f"https://www.python.org/api/v2/downloads/release/?{query}"
    with urllib.request.urlopen(url, timeout=20) as response:
        releases = json.load(response)
    if not isinstance(releases, list) or any(
        not isinstance(release, dict)
        or not isinstance(release.get("name"), str)
        or not isinstance(release.get("is_published"), bool)
        or not isinstance(release.get("pre_release"), bool)
        for release in releases
    ):
        raise ValueError(
            "unexpected Python release API response; cannot verify advisory expiry"
        )
    return any(
        release["name"] == name
        and release["is_published"]
        and not release["pre_release"]
        for release in releases
    )


def scan_pins(pins: Iterable[Pin]) -> tuple[list[Finding], list[AdvisoryException]]:
    findings: dict[tuple[str, str, str], Finding] = {}
    exceptions: dict[tuple[str, str, str], AdvisoryException] = {}
    python_exception_expired = None
    for pin in pins:
        query: dict[str, Any] = {
            "package": {"ecosystem": pin.ecosystem, "name": pin.package},
            "version": pin.version,
        }
        response = post_json(OSV_QUERY, query)
        for advisory in response.get("vulns", []):
            advisory_id = _advisory_id(advisory)
            key = (pin.name, pin.version, advisory_id)
            if reason := ADVISORY_EXCEPTIONS.get(key):
                exceptions[key] = AdvisoryException(*key, reason)
                continue
            fixed = _fixed_version(advisory, pin)
            if (
                pin.kind == "runtime"
                and pin.name == "python"
                and pin.version == PYTHON_EXCEPTION_PIN
                and PYTHON_EXCEPTION_FIXES.get(advisory_id) == fixed
            ):
                # Query once, only if an actual finding is eligible for the waiver.
                if python_exception_expired is None:
                    python_exception_expired = python_release_published(
                        PYTHON_EXCEPTION_EXPIRY
                    )
                if not python_exception_expired:
                    status = (
                        "OSV lists no fixed version"
                        if fixed == "not listed"
                        else f"OSV lists {fixed} as fixed"
                    )
                    reason = (
                        f"Python {PYTHON_EXCEPTION_PIN} was the latest stable release when approved; "
                        f"{status}. Expires when Python {PYTHON_EXCEPTION_EXPIRY} is published."
                    )
                    exceptions[key] = AdvisoryException(*key, reason)
                    continue
            findings[key] = Finding(
                pin.name,
                pin.version,
                advisory_id,
                str(advisory.get("summary") or advisory.get("details") or "No summary"),
                fixed,
                list(pin.sources),
            )
    return (
        sorted(findings.values(), key=lambda item: (item.pin_name, item.advisory)),
        [exceptions[key] for key in sorted(exceptions)],
    )


def issue_row_key(finding: Finding) -> str:
    return f"| `{finding.pin_name}` | `{finding.version}` | [{finding.advisory}]"


def issue_body(findings: list[Finding]) -> str:
    lines = [
        ISSUE_MARKER,
        "",
        "The weekly pin scan found one or more advisories in repository-owned versions.",
        "",
        "| Pin | Version | Advisory | Fixed | Source |",
        "| --- | --- | --- | --- | --- |",
    ]
    for finding in findings:
        sources = "<br>".join(f"`{source}`" for source in finding.sources)
        summary = finding.summary.replace("|", "\\|").splitlines()[0]
        lines.append(
            f"{issue_row_key(finding)}(https://osv.dev/vulnerability/{finding.advisory}) — {summary} | "
            f"`{finding.fixed}` | {sources} |"
        )
    lines.extend(
        [
            "",
            "This issue is maintained by `.github/workflows/pinned-advisories.yml`.",
            "Review the affected pins before changing them; the workflow does not open pull requests.",
        ]
    )
    return "\n".join(lines) + "\n"


def find_open_issue(issues_url: str, token: str, title: str, marker: str) -> dict | None:
    owned = []
    for page in count(1):
        issues = request_json(
            "GET", f"{issues_url}?state=open&per_page=100&page={page}", token=token
        )
        if not isinstance(issues, list):
            raise ValueError("GitHub issue response is not a list")
        owned.extend(
            item
            for item in issues
            if item.get("title") == title
            and "pull_request" not in item
            and (item.get("user") or {}).get("login") == ISSUE_AUTHOR
            and (item.get("body") or "").splitlines()[:1] == [marker]
        )
        if len(owned) > 1:
            raise ValueError(f"multiple open issues carry the ownership marker {marker}")
        if len(issues) < 100:
            return owned[0] if owned else None


def publish_issue(findings: list[Finding], repository: str, token: str) -> list[Finding]:
    """Match the open issue to the findings; return those it didn't list before."""
    issues_url = f"{GITHUB_API}/repos/{repository}/issues"
    owned = find_open_issue(issues_url, token, ISSUE_TITLE, ISSUE_MARKER)
    if not owned:
        if findings:
            request_json(
                "POST",
                issues_url,
                token=token,
                payload={"title": ISSUE_TITLE, "body": issue_body(findings)},
            )
        return findings
    request_json(
        "PATCH",
        f"{issues_url}/{owned['number']}",
        token=token,
        payload={"body": issue_body(findings)} if findings else {"state": "closed"},
    )
    listed = owned.get("body") or ""
    return [finding for finding in findings if issue_row_key(finding) not in listed]


def main(arguments: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--github-issue",
        action="store_true",
        help="keep the one security issue in step; fail only on findings it didn't list",
    )
    parser.add_argument(
        "--probe",
        metavar="NAME=VERSION",
        help="scan one supported runtime without publishing an issue",
    )
    args = parser.parse_args(arguments)
    if args.probe and args.github_issue:
        parser.error("--probe scans one version, so it can't update the issue")
    try:
        if args.probe:
            name, separator, version = args.probe.partition("=")
            if separator != "=" or name != "node" or not version:
                parser.error("--probe currently supports node=VERSION")
            pins = [Pin("runtime", "node", version, "Bitnami", "node", ("probe",))]
            unchecked = []
        else:
            pins, unchecked = discover_pins()
        findings, exceptions = scan_pins(pins)
        failing = findings
        if args.github_issue:
            token = os.environ.get("GITHUB_TOKEN", "")
            repository = os.environ.get("GITHUB_REPOSITORY", "")
            if not token or not repository:
                raise ValueError(
                    "--github-issue requires GITHUB_TOKEN and GITHUB_REPOSITORY"
                )
            failing = publish_issue(findings, repository, token)
        print(
            json.dumps(
                {
                    "pins": len(pins),
                    "findings": [finding.report() for finding in findings],
                    "exceptions": [exception.__dict__ for exception in exceptions],
                    "unchecked": [pin.__dict__ for pin in unchecked],
                },
                indent=2,
                sort_keys=True,
            )
        )
        return 1 if failing else 0
    except (
        OSError,
        TypeError,
        UnicodeError,
        ValueError,
        urllib.error.URLError,
    ) as error:
        print(f"error: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())

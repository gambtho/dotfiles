#!/usr/bin/env python3
"""Report agent CLI pins behind stable releases published at least seven days ago."""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
import urllib.request
from datetime import datetime, timedelta, timezone
from itertools import count
from urllib.parse import quote

from check_pinned_advisories import (
    GITHUB_API,
    ROOT,
    find_open_issue,
    manifest_values,
    request_json,
)

TITLE = "Agent CLI pins behind"
MARKER = "<!-- dotfiles:agent-cli-pin-drift -->"
NPM = {
    "PI_VERSION": ("Pi", "@earendil-works/pi-coding-agent"),
    "CLAUDE_CODE_VERSION": ("Claude Code", "@anthropic-ai/claude-code"),
    "COPILOT_CLI_VERSION": ("Copilot CLI", "@github/copilot"),
}
AGY_REPO = "google-antigravity/antigravity-cli"
STABLE = re.compile(r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\Z")


def version(value):
    if not STABLE.fullmatch(value):
        raise ValueError(f"not a stable release version: {value!r}")
    return tuple(map(int, value.split(".")))


def fetch(url, token=""):
    headers = {"User-Agent": "dotfiles-agent-cli-pin-drift"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    with urllib.request.urlopen(urllib.request.Request(url, headers=headers), timeout=20) as response:
        return json.load(response)


def npm_releases(package):
    data = fetch(f"https://registry.npmjs.org/{quote(package, safe='@')}")
    latest = version(data["dist-tags"]["latest"])
    return {
        tag: data["time"][tag]
        for tag, metadata in data["versions"].items()
        if STABLE.fullmatch(tag) and version(tag) <= latest
        and not metadata.get("deprecated")
    }


def agy_releases(token):
    releases = {}
    for page in count(1):
        items = fetch(f"{GITHUB_API}/repos/{AGY_REPO}/releases?per_page=100&page={page}", token)
        if not isinstance(items, list):
            raise ValueError("Antigravity release response is not a list")
        for item in items:
            tag = item["tag_name"].removeprefix("v")
            if not item["draft"] and not item["prerelease"] and STABLE.fullmatch(tag):
                releases[tag] = item["published_at"]
        if len(items) < 100:
            return releases


def newest_eligible(releases, cutoff):
    if not releases:
        raise ValueError("upstream returned no stable releases")
    candidates = []
    for tag, published in releases.items():
        timestamp = datetime.fromisoformat(published)
        if timestamp <= cutoff:
            candidates.append(tag)
    return max(candidates, key=version, default=None)


def scan(pins, now, token=""):
    cutoff = now - timedelta(days=7)
    findings = []

    def check(key, name, link, releases):
        pin = pins[key]
        latest = newest_eligible(releases, cutoff)
        if latest is not None and version(latest) > version(pin):
            findings.append((name, pin, latest, releases[latest][:10], link))
        else:
            version(pin)  # A malformed manifest must not close an issue.

    for key, (name, package) in NPM.items():
        check(key, name, f"https://www.npmjs.com/package/{package}", npm_releases(package))
    check("AGY_VERSION", "Antigravity", f"https://github.com/{AGY_REPO}/releases", agy_releases(token))
    return findings


def sync_issue(findings, repository, token):
    url = f"{GITHUB_API}/repos/{repository}/issues"
    owned = find_open_issue(url, token, TITLE, MARKER)
    if not findings:
        if owned:
            request_json("PATCH", f"{url}/{owned['number']}", token=token,
                         payload={"state": "closed", "state_reason": "completed"})
        return
    lines = [MARKER, "", "These agent CLI pins are behind releases published at least seven days ago.",
             "", "| CLI | Pin | Eligible release | Published (UTC) |", "| --- | --- | --- | --- |"]
    lines.extend(f"| [{name}]({link}) | `{pin}` | `{latest}` | {published} |"
                 for name, pin, latest, published, link in findings)
    lines.extend(["", "Review `config/versions.env` before updating the pins. This check does not open pull requests.", ""])
    body = "\n".join(lines)
    if not owned:
        request_json("POST", url, token=token, payload={"title": TITLE, "body": body})
    elif owned.get("body") != body:
        request_json("PATCH", f"{url}/{owned['number']}", token=token, payload={"body": body})


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--github-issue", action="store_true", help="reconcile the weekly drift issue")
    args = parser.parse_args()
    token = os.environ.get("GITHUB_TOKEN", "") if args.github_issue else ""
    repository = os.environ.get("GITHUB_REPOSITORY", "")
    try:
        if args.github_issue and not (token and repository):
            raise ValueError("--github-issue requires GITHUB_TOKEN and GITHUB_REPOSITORY")
        findings = scan(manifest_values(ROOT), datetime.now(timezone.utc), token)
        if args.github_issue:
            sync_issue(findings, repository, token)
        if findings:
            for name, pin, latest, published, _ in findings:
                print(f"outdated agent CLI {name}: {pin} -> {latest} (published {published})")
        else:
            print("No agent CLI pin is behind a stable release published at least seven days ago.")
        return 0
    except (OSError, TypeError, AttributeError, ValueError, KeyError) as error:
        print(f"Agent CLI pin check failed: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())

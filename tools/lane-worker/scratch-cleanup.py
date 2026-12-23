#!/usr/bin/env python3
"""Reclaim stale scratch on a Linux lane worker (standard library only)."""

import argparse
from contextlib import ExitStack, contextmanager
from dataclasses import dataclass
from datetime import datetime
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import sys
import time

DAY_NS = 86400 * 10**9
NUMBER = r"[1-9][0-9]*"
PROJECT = r"[a-z0-9][a-z0-9-]*"
HOME_NAME = re.compile(r"(?:^|-)([0-9]+)(?=-|$)")
TMP_NAME = re.compile(rf"lanes-({NUMBER})(?:-{NUMBER})?")
TASK_FILE = re.compile(rf"({NUMBER})(?:-[a-z0-9-]+)?\.(?:md|json)")
STATE_HEADER = ["Lane", "Goal", "Status", "Report", "Launch"]
DIR_FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW


class Keep(Exception):
    """A safety check could not be established."""


@contextmanager
def directory(name, parent=None):
    fd = os.open(name, DIR_FLAGS, dir_fd=parent)
    try:
        yield fd
    finally:
        os.close(fd)


def state_bytes(path):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as stream:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise Keep(f"not a regular state file: {str(path)!r}")
        return stream.read()


def unique_keys(pairs):
    obj = dict(pairs)
    if len(obj) != len(pairs):
        raise ValueError("duplicate JSON keys")
    return obj


def state_json(data):
    obj = json.loads(data, object_pairs_hook=unique_keys)
    if not isinstance(obj, dict):
        raise ValueError("expected a lane state object")
    return obj


def state_rows(data, slug):
    lines = iter(data.decode().splitlines())
    for line in lines:
        if line.startswith("|") and [cell.strip() for cell in line.split("|")[1:-1]] == STATE_HEADER:
            break
    else:
        raise ValueError("missing lane task table")
    if not re.fullmatch(r"\|(?:\s*:?-+:?\s*\|){5}", next(lines, "")):
        raise ValueError("invalid lane task table separator")
    numbers = set()
    for line in lines:
        if not line.strip():
            continue
        match = re.fullmatch(rf"\|\s*{re.escape(slug)}-({NUMBER})\s*\|(?:[^|]*\|){{4}}", line)
        if not match or match[1] in numbers:
            raise ValueError("invalid or duplicate lane task row")
        numbers.add(match[1])
    return numbers


def closed_task(folder, files, slug, number):
    marker = f"{number}-retired.json"
    if marker not in files:
        return False
    saved = state_json(state_bytes(folder / marker))
    # Explicit close journals, not reports, set-aside markers or legacy done
    # receipts. Unknown retirement versions intentionally protect the lane.
    if type(saved.get("version")) is not int or saved["version"] not in (4, 6):
        return False
    launch = f"{number}-launch.json"
    journal = f"{number}-close-apply.json"
    if not {launch, journal} <= files:
        return False
    launch_data = state_bytes(folder / launch)
    receipt_hash = hashlib.sha256(launch_data).hexdigest()
    receipt = state_json(launch_data)
    recorded = state_json(state_bytes(folder / journal))
    body = recorded["body"]
    plan = body["plan"]
    digest = hashlib.sha256(json.dumps(body, sort_keys=True, separators=(",", ":"),
                                       ensure_ascii=False).encode()).hexdigest()
    task = f"{slug}-{number}"
    return (type(receipt["version"]) is int and receipt["version"] == 1
            and receipt["project"] == slug and receipt["name"] == task
            and type(receipt["lane"]) is int and str(receipt["lane"]) == number
            and type(recorded["version"]) is int and recorded["version"] == 1
            and recorded["sha256"] == digest and saved["task"] == plan["lane"] == task
            and saved["receipt_sha256"] == body["receipt_sha256"] == receipt_hash
            and body["retirement"] == saved and plan["outcome"] == "close"
            and isinstance(plan["effects"], list) and type(body["done"]) is int
            and body["done"] == len(plan["effects"]) > 0
            and datetime.fromisoformat(saved["completed_at"]).tzinfo is not None)


def lane_tasks(registry_home, scratch, temp):
    """Return known and protected tasks, using only the worker's local files."""
    def outside_scratch(location):
        if not location.is_absolute():
            raise ValueError("lane state path must be absolute")
        for path in (location, location.resolve(strict=True)):
            if path == scratch or scratch in path.parents or any(
                parent.parent == temp and TMP_NAME.fullmatch(parent.name)
                for parent in (path, *path.parents)
            ):
                raise ValueError("lane state is inside the cleanup scope")

    outside_scratch(registry_home)
    registry = state_json(state_bytes(registry_home / "projects.json"))
    projects = registry["projects"]
    if (set(registry) != {"version", "projects"} or type(registry["version"]) is not int
            or registry["version"] != 1 or not isinstance(projects, dict) or not projects
            or len(set(projects.values())) != len(projects)):
        raise ValueError("unsupported or empty lane registry")
    known, protected = set(), set()
    for slug, location in projects.items():
        project = Path(location)
        if (not re.fullmatch(PROJECT, slug) or not project.is_absolute()
                or project == Path("/") or ".." in project.parts):
            raise ValueError("unsafe project entry in lane registry")
        outside_scratch(project)
        config = state_json(state_bytes(project / "config.json"))
        if (config.get("project") != slug or type(config.get("version")) is not int
                or config["version"] != 1):
            raise ValueError("lane project identity mismatch")
        numbers = state_rows(state_bytes(project / "STATE.md"), slug)
        folder = project / "lanes"
        with directory(folder) as fd:
            files = set(os.listdir(fd))
        numbers.update(match[1] for name in files if (match := TASK_FILE.fullmatch(name)))
        for number in numbers:
            known.add(number)
            if not closed_task(folder, files, slug, number):
                protected.add(number)
    return known, protected


def thread_identity(thread):
    # comm can contain spaces, ')' and even newlines; the last ')' ends it.
    fields = (thread / "stat").read_bytes().rsplit(b")", 1)[1].split()
    return fields[19], fields[0]  # starttime, state


def file_key(st):
    return st.st_dev, st.st_ino


def use_link(link, paths, files):
    try:
        target = os.readlink(link)
    except FileNotFoundError:
        return False
    if target.startswith("/"):
        paths.add(target.removesuffix(" (deleted)"))
        paths.add(target)  # a real filename can also end in " (deleted)"
        try:
            files.add(file_key(link.stat()))
        except FileNotFoundError:
            pass  # The handle was closed after readlink; its path is still tracked.
    return True


def process_use(proc, uid):
    """Snapshot worker-UID cwd, handles and maps; never hide opaque live tasks."""
    paths, files = set(), set()
    for pid in proc.iterdir():
        if not pid.name.isascii() or not pid.name.isdecimal():
            continue
        try:
            threads = list((pid / "task").iterdir())
        except FileNotFoundError:
            if pid.exists():
                raise Keep(f"process {pid.name} has no readable task directory")
            continue
        for thread in threads:
            try:
                start, state = thread_identity(thread)
            except FileNotFoundError:
                if thread.exists():
                    raise Keep(f"thread {thread.name} has no readable stat")
                continue
            if state in (b"Z", b"X", b"x"):
                continue
            try:
                uids = re.findall(rb"^Uid:\s*(\d+)\s+(\d+)\s+(\d+)\s+(\d+)$",
                                   (thread / "status").read_bytes(), re.M)
                if len(uids) != 1:
                    raise Keep(f"thread {thread.name} has invalid UID data")
                if uid not in map(int, uids[0]):
                    continue
                if not use_link(thread / "cwd", paths, files):
                    raise FileNotFoundError(thread / "cwd")
                for link in (thread / "fd").iterdir():
                    use_link(link, paths, files)
                with (thread / "maps").open("rb") as maps:
                    for line in maps:
                        fields = line.rstrip(b"\n").split(None, 5)
                        if len(fields) < 5:
                            raise Keep(f"thread {thread.name} has invalid maps data")
                        if len(fields) == 6 and fields[5].startswith(b"/"):
                            target = os.fsdecode(fields[5])
                            for spelling in (target, target.replace(r"\012", "\n")):
                                paths.update((spelling, spelling.removesuffix(" (deleted)")))
                            if inode := int(fields[4]):
                                major, minor = fields[3].split(b":")
                                files.add((os.makedev(int(major, 16), int(minor, 16)), inode))
                if thread_identity(thread)[0] != start:
                    raise Keep(f"thread {thread.name} was replaced during inspection")
            except FileNotFoundError:
                try:
                    after, state = thread_identity(thread)
                except FileNotFoundError:
                    if not thread.exists():
                        continue
                    raise
                if after == start and state in (b"Z", b"X", b"x"):
                    continue
                raise Keep(f"thread {thread.name} changed or has an unreadable process view") from None
    return paths, files


def info(parent, name):
    return os.stat(name, dir_fd=parent, follow_symlinks=False)


def identity(st):
    return st.st_ino, st.st_uid, st.st_mode


def fingerprint(st):
    return identity(st), st.st_mtime_ns, st.st_ctime_ns, st.st_nlink, st.st_size


@dataclass
class Entry:
    name: str
    st: os.stat_result
    children: tuple
    size: int


def mount_id(fd):
    # Linux reports the mount of the opened object, including same-device
    # bind mounts. Never infer a mount boundary from st_dev.
    with open(f"/proc/self/fdinfo/{fd}", "rb") as stream:
        for line in stream:
            if line.startswith(b"mnt_id:\t"):
                return int(line.split()[1])
    raise Keep("could not determine scratch mount identity")


def check_mount(fd, root_mount):
    if mount_id(fd) != root_mount:
        raise Keep("mount point below a scratch root")


def check_leaf_mount(parent, name, root_mount):
    fd = os.open(name, os.O_PATH | os.O_NOFOLLOW, dir_fd=parent)
    try:
        check_mount(fd, root_mount)
    finally:
        os.close(fd)


def inspect(parent, name, cutoff, uid, root_mount, *, top=False):
    st = info(parent, name)
    if st.st_uid != uid or st.st_mtime_ns >= cutoff:
        raise Keep("recent or not owned by the worker")
    # /proc fd links for bound Unix sockets do not show the pathname.
    # Keep even stale socket entries rather than guessing whether one is bound.
    if stat.S_ISSOCK(st.st_mode):
        raise Keep("entry contains a Unix socket")
    children = ()
    is_dir = stat.S_ISDIR(st.st_mode)
    if is_dir:
        if st.st_mode & 0o002:
            raise Keep("world-writable directory")
        with directory(name, parent) as fd:
            check_mount(fd, root_mount)
            if fingerprint(os.fstat(fd)) != fingerprint(st):
                raise Keep("directory changed during inspection")
            names = os.listdir(fd)
            if top and ".active" in names:
                raise Keep("explicitly active scratch")
            children = tuple(inspect(fd, child, cutoff, uid, root_mount) for child in names)
            if fingerprint(os.fstat(fd)) != fingerprint(st):
                raise Keep("directory changed during inspection")
    else:
        check_leaf_mount(parent, name, root_mount)
    size = st.st_blocks * 512 if is_dir or st.st_nlink == 1 else 0
    return Entry(name, st, children, size + sum(c.size for c in children))


def in_use(path, entry, paths, files):
    if any(Path(target) == path or path in Path(target).parents for target in paths):
        return True
    todo = [entry]
    while todo:
        item = todo.pop()
        if file_key(item.st) in files:
            return True
        todo.extend(item.children)
    return False


def remove(parent, entry, verify_parent, root_mount):
    # Recheck each ancestor by identity, not by timestamps: removing a child
    # changes its own parent's mtime/ctime, but must not permit a replacement.
    def verify():
        verify_parent()
        if identity(info(parent, entry.name)) != identity(entry.st):
            raise Keep("entry was moved or replaced")

    verify()
    if fingerprint(info(parent, entry.name)) != fingerprint(entry.st):
        raise Keep("entry metadata changed before deletion")
    if stat.S_ISDIR(entry.st.st_mode):
        with directory(entry.name, parent) as fd:
            check_mount(fd, root_mount)
            if (fingerprint(os.fstat(fd)) != fingerprint(entry.st)
                    or set(os.listdir(fd)) != {child.name for child in entry.children}):
                raise Keep("directory changed before deletion")
            for child in entry.children:
                remove(fd, child, verify, root_mount)
            verify()
            os.rmdir(entry.name, dir_fd=parent)
    else:
        check_leaf_mount(parent, entry.name, root_mount)
        os.unlink(entry.name, dir_fd=parent)


def cleanup(home, temp, proc, registry, days, dry_run):
    cutoff = time.time_ns() - days * DAY_NS
    uid = os.getuid()
    scratch = home / "lanes-test"
    try:
        known, protected = lane_tasks(registry, scratch, temp)
    except (OSError, ValueError, TypeError, KeyError, IndexError, Keep) as exc:
        print(f"Keeping everything: worker lane state is unavailable or invalid: {exc}", file=sys.stderr)
        return 2
    total, failed = 0, False
    try:
        if home == Path("/") or not home.is_absolute() or home.resolve(strict=True) != home:
            raise Keep("home must be an absolute, canonical, non-root directory")
        with ExitStack() as stack:
            home_fd = stack.enter_context(directory(home))
            home_st = os.fstat(home_fd)
            if home_st.st_uid != uid:
                raise Keep("home is not owned by the worker")
            roots = []
            for root in (scratch, temp):
                try:
                    anchor = directory(root.name, home_fd) if root == scratch else directory(root)
                    fd = stack.enter_context(anchor)
                except FileNotFoundError:
                    if root == temp:
                        raise
                    continue
                st = os.fstat(fd)
                if root != temp and (st.st_uid != uid or st.st_mode & 0o002):
                    raise Keep("lanes-test must be worker-owned and not world-writable")
                # A bind mount at the root itself is valid; pin that mount as
                # the boundary for the candidate and all its descendants.
                roots.append((root, fd, st, mount_id(fd)))
            paths, files = process_use(proc, uid)
            if lane_tasks(registry, scratch, temp) != (known, protected):
                raise Keep("worker lane state changed during inspection")
            for root, fd, st, root_mount in roots:
                def verify_root():
                    if (root == scratch and identity(home.lstat()) != identity(home_st)
                            or identity(root.lstat()) != identity(st)):
                        raise Keep("scratch root was moved or replaced")

                for name in sorted(os.listdir(fd)):
                    if root == temp:
                        match = TMP_NAME.fullmatch(name)
                        if not match or match[1] not in known or match[1] in protected:
                            continue
                    else:
                        # Also retain conventional project-prefixed scratch (some
                        # project slugs have numeric parts; err toward keeping).
                        if protected.intersection(part.lstrip("0") for part in HOME_NAME.findall(name)):
                            continue
                    path = root / name
                    try:
                        verify_root()
                        entry = inspect(fd, name, cutoff, uid, root_mount, top=True)
                    except (Keep, FileNotFoundError):
                        continue
                    except (OSError, RecursionError) as exc:
                        print(f"Could not inspect {str(path)!r}: {exc}", file=sys.stderr)
                        failed = True
                        continue
                    if not dry_run:
                        if lane_tasks(registry, scratch, temp) != (known, protected):
                            raise Keep("worker lane state changed before deletion")
                        paths, files = process_use(proc, uid)
                    if in_use(path, entry, paths, files):
                        continue
                    if not dry_run:
                        try:
                            remove(fd, entry, verify_root, root_mount)
                        except (Keep, OSError, RecursionError) as exc:
                            print(f"Stopped removing {str(path)!r}: {exc}", file=sys.stderr)
                            failed = True
                            continue
                    print(f"{'Would remove' if dry_run else 'Removed'} {str(path)!r}: {entry.size} allocated bytes")
                    total += entry.size
    except (OSError, ValueError, TypeError, KeyError, IndexError, Keep) as exc:
        print(f"Keeping remaining entries: could not verify cleanup safety: {exc}", file=sys.stderr)
        return 2
    print(f"Estimated {'reclaimable' if dry_run else 'removed'}: {total} allocated bytes")
    return 2 if failed else 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--dry-run", action="store_true")
    mode.add_argument("--apply", action="store_true")
    parser.add_argument("--days", type=int, default=os.environ.get("LANE_SCRATCH_DAYS", "7"),
                        help="minimum age in days (default: 7 or LANE_SCRATCH_DAYS)")
    args = parser.parse_args()
    if args.days <= 0:
        parser.error("--days must be positive")
    if sys.platform != "linux" or os.getuid() == 0 or os.getuid() != os.geteuid():
        parser.error("requires Linux and an unprivileged worker account")
    home = Path.home()
    registry = Path(os.environ.get("LANES_HOME") or home / ".developerlanes")
    return cleanup(home, Path("/tmp"), Path("/proc"), registry, args.days, args.dry_run)


if __name__ == "__main__":
    sys.exit(main())

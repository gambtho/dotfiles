#!/usr/bin/env python3
"""Publish an agy launcher for either repository installer on Linux or macOS."""

import fcntl
import os
import stat
import sys
import tempfile
from pathlib import Path


def snapshot(path):
    try:
        st = path.lstat()
    except FileNotFoundError:
        return "missing"
    if not stat.S_ISLNK(st.st_mode):
        return "not-a-link"
    return f"{st.st_dev}:{st.st_ino}:{st.st_ctime_ns}"


def publish(path, expected, target, worker_release=None):
    # Both installers lock this stable inode regardless of XDG settings.
    # Do not unlink it: another process may already be waiting on it.
    lock_path = path.with_name(".dotfiles-agy-launcher.lock")
    fd = os.open(lock_path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            sys.exit(f"Not a regular lock file: {lock_path}")
        fcntl.flock(fd, fcntl.LOCK_EX)
        if worker_release is not None:
            # Worker releases use a shared version directory, unlike the host's
            # unique release directories. Publish that directory under the same lock.
            if snapshot(path) != expected or expected == "not-a-link":
                changed(path)
            incoming, release, repair = worker_release
            release = Path(release)
            if release.is_dir() and repair == "yes":
                broken = Path(incoming).with_name("broken")
                os.rename(release, broken)
                try:
                    os.rename(incoming, release)
                except OSError:
                    os.rename(broken, release)
                    raise
            elif not release.is_dir():
                os.rename(incoming, release)

        if expected == "missing":
            try:
                path.symlink_to(target)
            except FileExistsError:
                return 17
        else:
            with tempfile.TemporaryDirectory(prefix=".agy-", dir=path.parent) as tmp:
                staged = Path(tmp) / "agy"
                staged.symlink_to(target)
                if expected == "not-a-link" or snapshot(path) != expected:
                    changed(path)
                os.replace(staged, path)
    finally:
        os.close(fd)
    return 0


def changed(path):
    sys.exit(f"Antigravity CLI destination changed during install: {path}; rerun to reconcile.")


if __name__ == "__main__":
    command, destination, *args = sys.argv[1:]
    path = Path(destination)
    if command == "snapshot" and not args:
        print(snapshot(path))
    elif command == "publish" and len(args) in (2, 5):
        sys.exit(publish(path, *args[:2], worker_release=args[2:] or None))
    else:
        sys.exit("Expected snapshot PATH or publish PATH SNAPSHOT TARGET [INCOMING RELEASE REPAIR]")

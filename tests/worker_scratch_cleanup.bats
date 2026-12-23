#!/usr/bin/env bats

load test_helper

setup() {
  [[ $(uname -s) == Linux ]] || skip 'Linux scratch cleaner'
  setup_dotfiles_test
  export SCRATCH_SCRIPT="$REPO_ROOT/tools/lane-worker/scratch-cleanup.py"
  export FIXTURE_TMP="$TEST_ROOT/tmp" FIXTURE_PROC="$TEST_ROOT/proc" FIXTURE_STATE="$TEST_ROOT/registry"
  export SCRATCH="$HOME/lanes-test"
  mkdir -p "$SCRATCH" "$FIXTURE_TMP" "$FIXTURE_PROC" "$FIXTURE_STATE/demo/lanes"
  printf '{"version":1,"projects":{"demo":"%s/demo"}}\n' "$FIXTURE_STATE" >"$FIXTURE_STATE/projects.json"
  printf '{"version":1,"project":"demo"}\n' >"$FIXTURE_STATE/demo/config.json"
  printf '| Lane | Goal | Status | Report | Launch |\n| --- | --- | --- | --- | --- |\n| demo-10 | test | prepared | | Manual |\n' \
    >"$FIXTURE_STATE/demo/STATE.md"
}

# No production entry point is invoked: all four roots are fixture paths.
cleanup() {
  python3 -B - "$@" <<'PY'
import importlib.util
import os
from pathlib import Path
import sys
from types import SimpleNamespace

spec = importlib.util.spec_from_file_location('cleanup', os.environ['SCRATCH_SCRIPT'])
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
if os.environ.get('FAKE_OTHER_OWNER'):
    info = m.info
    def patched_info(parent, name):
        st = info(parent, name)
        if name != 'foreign':
            return st
        values = {key: getattr(st, key) for key in dir(st) if key.startswith('st_')}
        values['st_uid'] = os.getuid() + 1
        return SimpleNamespace(**values)
    m.info = patched_info
if os.environ.get('FAKE_REPLACEMENT'):
    use = m.process_use
    calls = 0
    def patched_use(proc, uid):
        global calls
        calls += 1
        if calls == 2:
            path = Path.home() / 'lanes-test' / 'old'
            path.rename(Path.home() / 'moved')
            path.symlink_to(Path.home() / 'moved', target_is_directory=True)
        return use(proc, uid)
    m.process_use = patched_use
if mount_fixture := os.environ.get('FAKE_NESTED_MOUNTS'):
    mount_id = m.mount_id
    if mount_fixture == 'late':
        use = m.process_use
        calls = 0
        def patched_use(proc, uid):
            global calls
            calls += 1
            return use(proc, uid)
        m.process_use = patched_use
    def patched_mount_id(fd):
        name = Path(os.readlink(f'/proc/self/fd/{fd}')).name
        mounted = mount_fixture != 'late' or calls == 2
        return -1 if mounted and name in ('mounted-dir', 'mounted-file') else mount_id(fd)
    m.mount_id = patched_mount_id
args = [Path(os.environ[key]) for key in ('HOME', 'FIXTURE_TMP', 'FIXTURE_PROC', 'FIXTURE_STATE')]
sys.exit(m.cleanup(*args, int(sys.argv[2]) if len(sys.argv) == 3 else 7, sys.argv[1] == '--dry-run'))
PY
}

old_tree() {
  mkdir -p "$1"
  printf 'fixture data\n' >"$1/file"
  touch -d '10 days ago' -- "$1/file" "$1"
}

close_demo_task() {
  python3 - "$FIXTURE_STATE/demo/lanes" <<'PY'
import hashlib
import json
from pathlib import Path
import sys
p = Path(sys.argv[1])
launch = p/'20-launch.json'
launch.write_text('{"lane": 20, "project": "demo", "name": "demo-20", "version": 1}')
h = hashlib.sha256(launch.read_bytes()).hexdigest()
marker = dict(version=6, task='demo-20', receipt_sha256=h, completed_at='2020-01-01T00:00:00+00:00')
body = dict(receipt_sha256=h, retirement=marker, done=1,
            plan=dict(lane='demo-20', outcome='close', effects=[{}]))
s = hashlib.sha256(json.dumps(body, sort_keys=True, separators=(',', ':')).encode()).hexdigest()
(p/'20-retired.json').write_text(json.dumps(marker))
(p/'20-close-apply.json').write_text(json.dumps(dict(version=1, sha256=s, body=body)))
PY
}

thread_fixture() {
  local thread="$FIXTURE_PROC/500/task/$1"
  mkdir -p "$thread/fd"
  printf '%s (fake thread) S' "$1" >"$thread/stat"
  printf ' 1%.0s' {1..21} >>"$thread/stat"
  printf '\nUid:\t%s\t%s\t%s\t%s\n' "$2" "$2" "$2" "$2" >"$thread/status"
  ln -s "$HOME" "$thread/cwd"
  : >"$thread/maps"
}

@test 'dry run estimates space without writes, and apply uses newest descendant mtime' {
  old_tree "$SCRATCH/old"
  old_tree "$SCRATCH/recent"
  old_tree "$SCRATCH/marker"
  mkdir -p "$SCRATCH/recent-dir/nested"
  touch -d '10 days ago' "$SCRATCH/recent-dir"
  touch -d '6 days ago' "$SCRATCH/recent/file" "$SCRATCH/recent-dir/nested"
  touch -d '10 days ago' "$SCRATCH/marker/.active" "$SCRATCH/marker"
  touch -d '10 days ago' "$SCRATCH"
  run cleanup --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *'Would remove'*old*'allocated bytes'* ]]
  [[ "$output" != *recent* ]]
  [ -f "$SCRATCH/old/file" ]
  run cleanup --apply
  [ "$status" -eq 0 ]
  [ ! -e "$SCRATCH/old" ]
  [ -f "$SCRATCH/recent/file" ]
  [ -d "$SCRATCH/recent-dir/nested" ]
  [ -e "$SCRATCH/marker/.active" ]
  [ -d "$SCRATCH" ]
  run cleanup --apply 3
  [ "$status" -eq 0 ]
  [ ! -e "$SCRATCH/recent" ]
}

@test 'open lane IDs are protected across projects and tmp scope needs a known closed ID' {
  close_demo_task
  old_tree "$FIXTURE_TMP/lanes-20-1234"
  old_tree "$FIXTURE_TMP/lanes-20"
  old_tree "$FIXTURE_TMP/lanes-10"
  old_tree "$FIXTURE_TMP/lanes-30"
  old_tree "$FIXTURE_TMP/lanes-20-cache"
  old_tree "$FIXTURE_TMP/other-20"
  old_tree "$SCRATCH/10-open"
  old_tree "$SCRATCH/demo-10-venv"
  old_tree "$SCRATCH/0010-alias"
  old_tree "$SCRATCH/20-closed"
  mkdir -p "$FIXTURE_STATE/other/lanes"
  printf '{"version":1,"projects":{"demo":"%s/demo","other":"%s/other"}}\n' \
    "$FIXTURE_STATE" "$FIXTURE_STATE" >"$FIXTURE_STATE/projects.json"
  printf '{"version":1,"project":"other"}\n' >"$FIXTURE_STATE/other/config.json"
  printf '| Lane | Goal | Status | Report | Launch |\n| --- | --- | --- | --- | --- |\n' >"$FIXTURE_STATE/other/STATE.md"
  # A worker-local detached launch need not appear in the human task table.
  touch "$FIXTURE_STATE/other/lanes/20-launch.json"
  run cleanup --apply
  [ "$status" -eq 0 ]
  [ -d "$FIXTURE_TMP/lanes-20" ]
  [ -d "$SCRATCH/20-closed" ]
  rm "$FIXTURE_STATE/other/lanes/20-launch.json"
  run cleanup --apply
  [ "$status" -eq 0 ]
  [ ! -e "$FIXTURE_TMP/lanes-20-1234" ]
  [ ! -e "$FIXTURE_TMP/lanes-20" ]
  [ ! -e "$SCRATCH/20-closed" ]
  [ -d "$FIXTURE_TMP/lanes-10" ]
  [ -d "$FIXTURE_TMP/lanes-30" ]
  [ -d "$FIXTURE_TMP/lanes-20-cache" ]
  [ -d "$FIXTURE_TMP/other-20" ]
  [ -d "$SCRATCH/10-open" ]
  [ -d "$SCRATCH/demo-10-venv" ]
  [ -d "$SCRATCH/0010-alias" ]
}

@test 'changed launch proof and unknown retirement version retain their tasks' {
  close_demo_task
  printf '\n' >>"$FIXTURE_STATE/demo/lanes/20-launch.json"
  printf '{"version":99}\n' >"$FIXTURE_STATE/demo/lanes/30-retired.json"
  old_tree "$SCRATCH/20-has-stale-close"
  old_tree "$SCRATCH/30-unknown-close"
  run cleanup --apply
  [ "$status" -eq 0 ]
  [ -d "$SCRATCH/20-has-stale-close" ]
  [ -d "$SCRATCH/30-unknown-close" ]
  close_demo_task
  python3 - "$FIXTURE_STATE/demo/lanes/20-close-apply.json" <<'PY'
import json
from pathlib import Path
import sys
p = Path(sys.argv[1])
record = json.loads(p.read_text())
record['version'] = True
p.write_text(json.dumps(record))
PY
  run cleanup --apply
  [ "$status" -eq 0 ]
  [ -d "$SCRATCH/20-has-stale-close" ]
}

@test 'cwd, open files in another thread, and deleted mmap paths all protect scratch' {
  old_tree "$SCRATCH/cwd"
  old_tree "$SCRATCH/fd"
  old_tree "$SCRATCH/maps"
  old_tree "$SCRATCH/alias"
  ln "$SCRATCH/alias/file" "$TEST_ROOT/hardlink"
  old_tree "$SCRATCH/idle"
  thread_fixture 500 "$(id -u)"
  thread_fixture 501 "$(id -u)"
  ln -sfn "$SCRATCH/cwd" "$FIXTURE_PROC/500/task/500/cwd"
  ln -s "$SCRATCH/fd/file" "$FIXTURE_PROC/500/task/501/fd/7"
  ln -s "$TEST_ROOT/hardlink" "$FIXTURE_PROC/500/task/501/fd/8"
  printf '1-2 r--p 00000000 00:00 0 %s/maps/gone (deleted)\n' "$SCRATCH" >"$FIXTURE_PROC/500/task/500/maps"
  run cleanup --apply
  [ "$status" -eq 0 ]
  [ ! -e "$SCRATCH/idle" ]
  [ -f "$SCRATCH/cwd/file" ]
  [ -f "$SCRATCH/fd/file" ]
  [ -f "$SCRATCH/maps/file" ]
  [ -f "$SCRATCH/alias/file" ]
}

@test 'mapped aliases protect only a matching device and inode pair' {
  old_tree "$SCRATCH/mapped"
  old_tree "$SCRATCH/other-device"
  ln "$SCRATCH/mapped/file" "$TEST_ROOT/mapped-alias"
  thread_fixture 500 "$(id -u)"
  python3 - "$FIXTURE_PROC/500/task/500/maps" <<'PY'
import os
from pathlib import Path
import sys
root = Path(os.environ['TEST_ROOT'])
mapped = (root / 'mapped-alias').stat()
other = (Path(os.environ['SCRATCH']) / 'other-device/file').stat()
Path(sys.argv[1]).write_text(
    f'1-2 r--p 00000000 {os.major(mapped.st_dev):x}:{os.minor(mapped.st_dev):x} '
    f'{mapped.st_ino} {root}/mapped-alias\n'
    f'2-3 r--p 00000000 {os.major(other.st_dev):x}:{os.minor(other.st_dev) ^ 1:x} '
    f'{other.st_ino} {root}/unrelated\n'
)
PY
  run cleanup --apply
  [ "$status" -eq 0 ]
  [ -f "$SCRATCH/mapped/file" ]
  [ ! -e "$SCRATCH/other-device" ]
}

@test 'a bound Unix socket protects its entire entry without a pathname in proc fd' {
  old_tree "$SCRATCH/server/nested"
  old_tree "$SCRATCH/idle"
  export -f cleanup
  run python3 - <<'PY'
import os
from pathlib import Path
import socket
import subprocess
scratch = Path(os.environ['SCRATCH'])
os.chdir(scratch / 'server/nested')
with socket.socket(socket.AF_UNIX) as server:
    server.bind('sock')
    server.listen()
    target = os.readlink(f'/proc/self/fd/{server.fileno()}')
    assert target.startswith('socket:['), target
    os.chdir(Path.home())
    subprocess.run(['touch', '-d', '10 days ago', scratch / 'server/nested/sock',
                    scratch / 'server/nested', scratch / 'server'], check=True)
    subprocess.run(['bash', '-ec', 'cleanup --dry-run; cleanup --apply'], check=True)
PY
  [ "$status" -eq 0 ]
  [[ "$output" != *server* ]]
  [ -S "$SCRATCH/server/nested/sock" ]
  [ -f "$SCRATCH/server/nested/file" ]
  [ ! -e "$SCRATCH/idle" ]
}

@test 'an opaque worker thread stops deletion, but a foreign UID is out of scope' {
  old_tree "$SCRATCH/old"
  thread_fixture 500 "$(id -u)"
  rm "$FIXTURE_PROC/500/task/500/maps"
  run cleanup --apply
  [ "$status" -eq 2 ]
  [[ "$output" == *'unreadable process view'* ]]
  [ -f "$SCRATCH/old/file" ]
  printf 'Uid: %s %s %s %s\n' "$((UID + 1))" "$((UID + 1))" "$((UID + 1))" "$((UID + 1))" \
    >"$FIXTURE_PROC/500/task/500/status"
  run cleanup --apply
  [ "$status" -eq 0 ]
  [ ! -e "$SCRATCH/old" ]
}

@test 'old symlinks are unlinked without traversal; an unowned descendant protects its entry' {
  old_tree "$TEST_ROOT/outside"
  old_tree "$SCRATCH/link-tree"
  ln -s "$TEST_ROOT/outside" "$SCRATCH/out-link"
  ln -s "$TEST_ROOT/outside" "$SCRATCH/link-tree/link"
  touch -h -d '10 days ago' "$SCRATCH/out-link" "$SCRATCH/link-tree/link" "$SCRATCH/link-tree"
  old_tree "$SCRATCH/mixed-owner"
  mv "$SCRATCH/mixed-owner/file" "$SCRATCH/mixed-owner/foreign"
  touch -d '10 days ago' "$SCRATCH/mixed-owner"
  export FAKE_OTHER_OWNER=1
  run cleanup --apply
  [ "$status" -eq 0 ]
  [ ! -L "$SCRATCH/out-link" ]
  [ ! -e "$SCRATCH/link-tree" ]
  [ -f "$SCRATCH/mixed-owner/foreign" ]
  [ -f "$TEST_ROOT/outside/file" ]
}

@test 'absent or malformed worker state prevents all deletion' {
  old_tree "$SCRATCH/old"
  close_demo_task
  old_tree "$FIXTURE_TMP/lanes-20"
  mv "$FIXTURE_STATE/demo/STATE.md" "$FIXTURE_STATE/backup"
  run cleanup --apply
  [ "$status" -eq 2 ]
  [[ "$output" == *'Keeping everything'* ]]
  [ -f "$SCRATCH/old/file" ]
  [ -f "$FIXTURE_TMP/lanes-20/file" ]
  printf 'corrupt\n' >"$FIXTURE_STATE/demo/STATE.md"
  run cleanup --apply
  [ "$status" -eq 2 ]
  [ -f "$SCRATCH/old/file" ]
  [ -f "$FIXTURE_TMP/lanes-20/file" ]
}

@test 'a symlink scratch root is refused and a replaced candidate is not followed' {
  rmdir "$SCRATCH"
  old_tree "$TEST_ROOT/outside"
  ln -s "$TEST_ROOT/outside" "$SCRATCH"
  run cleanup --apply
  [ "$status" -eq 2 ]
  [ -f "$TEST_ROOT/outside/file" ]
  unlink "$SCRATCH"
  old_tree "$SCRATCH/old"
  export FAKE_REPLACEMENT=1
  run cleanup --apply
  [ "$status" -eq 2 ]
  [ -L "$SCRATCH/old" ]
  [ -f "$HOME/moved/file" ]
}

@test 'a bind-mounted scratch root is traversed without removing the root' {
  unshare -Urnm true 2>/dev/null || skip 'user and mount namespaces unavailable'
  old_tree "$TEST_ROOT/backing/old"
  export -f cleanup
  run unshare -Urnm bash -ec 'mount --bind "$TEST_ROOT/backing" "$SCRATCH"; cleanup --apply; [ -d "$SCRATCH" ]'
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_ROOT/backing/old" ]
}

@test 'a different mount ID protects entries even when the device is unchanged' {
  old_tree "$SCRATCH/tree/mounted-dir"
  old_tree "$SCRATCH/file-tree"
  old_tree "$SCRATCH/idle"
  mv "$SCRATCH/file-tree/file" "$SCRATCH/file-tree/mounted-file"
  touch -d '10 days ago' "$SCRATCH/tree" "$SCRATCH/file-tree"
  export FAKE_NESTED_MOUNTS=1
  run cleanup --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *idle* ]]
  [[ "$output" != *tree* ]]
  run cleanup --apply
  [ "$status" -eq 0 ]
  [ -f "$SCRATCH/tree/mounted-dir/file" ]
  [ -f "$SCRATCH/file-tree/mounted-file" ]
  [ ! -e "$SCRATCH/idle" ]
}

@test 'a mount boundary is checked again before descending during removal' {
  old_tree "$SCRATCH/tree/mounted-dir"
  touch -d '10 days ago' "$SCRATCH/tree"
  export FAKE_NESTED_MOUNTS=late
  run cleanup --apply
  [ "$status" -eq 2 ]
  [[ "$output" == *'mount point below a scratch root'* ]]
  [ -f "$SCRATCH/tree/mounted-dir/file" ]
}

@test 'nested directory and file bind mounts retain whole entries and backing data' {
  unshare -Urnm true 2>/dev/null || skip 'user and mount namespaces unavailable'
  old_tree "$TEST_ROOT/backing"
  old_tree "$SCRATCH/tree/mount-dir"
  old_tree "$SCRATCH/file-tree"
  old_tree "$SCRATCH/idle"
  touch -d '10 days ago' "$SCRATCH/tree"
  export -f cleanup
  run unshare -Urnm bash -ec '
    mount --bind "$TEST_ROOT/backing" "$SCRATCH/tree/mount-dir"
    mount --bind "$TEST_ROOT/backing/file" "$SCRATCH/file-tree/file"
    cleanup --apply
    [ -f "$SCRATCH/tree/mount-dir/file" ]
    [ -f "$SCRATCH/file-tree/file" ]
    [ ! -e "$SCRATCH/idle" ]
  '
  [ "$status" -eq 0 ]
  [ -f "$TEST_ROOT/backing/file" ]
}

@test 'installer check is read-only, apply installs only daily systemd user units' {
  local checkout="$HOME/.dotfiles" script
  mkdir -p "$checkout/tools/lane-worker"
  cp -R "$REPO_ROOT/tools/lane-worker/systemd" "$checkout/tools/lane-worker/"
  script="$checkout/tools/lane-worker/scratch-cleanup-timer.sh"
  cp "$REPO_ROOT/tools/lane-worker/scratch-cleanup-timer.sh" "$script"
  git init -q "$checkout"
  stub_command systemctl 'printf "%s\n" "$*" >> "$TEST_ROOT/systemctl-calls"'
  stub_command id 'echo 1000'
  run bash "$script" --check
  [ "$status" -eq 0 ]
  [ ! -e "$XDG_CONFIG_HOME/systemd" ]
  [ ! -e "$TEST_ROOT/systemctl-calls" ]
  run bash "$script" --apply
  [ "$status" -eq 0 ]
  grep -Fx 'OnCalendar=daily' "$XDG_CONFIG_HOME/systemd/user/dotfiles-worker-scratch.timer"
  grep -F 'scratch-cleanup.py --apply' "$XDG_CONFIG_HOME/systemd/user/dotfiles-worker-scratch.service"
  grep -Fx -- '--user enable --now dotfiles-worker-scratch.timer' "$TEST_ROOT/systemctl-calls"
  stub_command uname 'echo Darwin'
  run bash "$script" --check
  [ "$status" -eq 0 ]
  [[ "$output" == *'unsupported platform'* ]]
}

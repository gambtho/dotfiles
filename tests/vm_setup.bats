#!/usr/bin/env bats
# The steps both VMs run from libexec/lib/vm-setup.sh.

load test_helper

setup() {
  setup_dotfiles_test
  ROOT="$TEST_ROOT/checkout"
  export CALLS="$TEST_ROOT/calls"
  : >"$CALLS"
  mkdir -p "$ROOT/libexec/lib" "$ROOT/ai/claude" "$ROOT/tools"
  cp "$REPO_ROOT/libexec/lib/"{artifacts,vm-setup}.sh "$ROOT/libexec/lib/"
  printf 'echo claude-installer >>"$CALLS"\n' >"$ROOT/ai/claude/install.sh"
  ln -s "$REPO_ROOT/tools/coordinator-vm" "$REPO_ROOT/tools/worker-vm" "$ROOT/tools/"
}

vm_setup() {
  run bash -c 'set -euo pipefail; source "$1/libexec/lib/vm-setup.sh"; shift; "$@"' _ "$ROOT" "$@"
}

@test "Claude Code is downloaded only when missing, then converged" {
  stub_command curl '
    echo curl >>"$CALLS"
    printf "%s\n" "mkdir -p \"\$HOME/.local/bin\"" "touch \"\$HOME/.local/bin/claude\"" \
      "chmod +x \"\$HOME/.local/bin/claude\"" >"${!#}"'
  vm_setup install_claude_code
  [ "$status" -eq 0 ]
  vm_setup install_claude_code
  [ "$status" -eq 0 ]
  [ "$(cat "$CALLS")" = $'curl\nclaude-installer\nclaude-installer' ]
}

@test "a Claude Code installer that fails or leaves nothing behind stops the setup" {
  stub_command curl 'echo "exit 3" >"${!#}"'
  vm_setup install_claude_code
  [ "$status" -eq 3 ]
  stub_command curl ': >"${!#}"'
  vm_setup install_claude_code
  [ "$status" -eq 1 ]
  [[ "$output" == *"did not create $HOME/.local/bin/claude"* ]]
  [ ! -s "$CALLS" ]
}

@test "each VM role gets its own Rex drop-in, and an unknown role gets none" {
  local role name units="$TEST_ROOT/config/systemd/user/rex.service.d"
  export XDG_CONFIG_HOME="$TEST_ROOT/config"
  while read -r role name; do
    vm_setup rex_drop_in_is_current "$role"
    [ "$status" -ne 0 ]
    vm_setup install_rex_drop_in "$role"
    [ "$status" -eq 0 ]
    cmp "$REPO_ROOT/tools/$role/rex.service.conf" "$units/$name"
    [ "$(stat -c %a "$units/$name")" = 644 ]
    vm_setup rex_drop_in_is_current "$role"
    [ "$status" -eq 0 ]
  done <<<$'coordinator-vm 50-coordinator-vm.conf\nworker-vm tailnet.conf'
  vm_setup install_rex_drop_in lane-worker
  [ "$status" -ne 0 ]
  [ "$(find "$units" -type f | wc -l)" -eq 2 ]
}

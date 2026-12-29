#!/usr/bin/env bats
# One PATH order for bash, fish, the installers and the systemd units; see
# libexec/lib/tool-path.sh.

load test_helper

setup() {
  FISH_BIN="$(resolve_host_tool fish)" || FISH_BIN=""
  setup_dotfiles_test
  mkdir -p "$HOME/.dotfiles" "$HOME/.pi/agent/bin" "$HOME/.local/bin" "$HOME/.local/share/mise/shims"
  ln -s "$REPO_ROOT"/{bin,core,libexec} "$HOME/.dotfiles/"
}

# Fail unless the managed directories in PATH value $1 appear in the shared
# order, ahead of the system's. The gh shim and Pi share no command names, so
# either may come first. $2 is the home prefix.
assert_shared_order() {
  local dir rank last=0
  local -a dirs
  IFS=: read -r -a dirs <<<"$1"
  for dir in "${dirs[@]}"; do
    case "$dir" in
      "$2/.dotfiles/bin" | "$2/.pi/agent/bin") rank=1 ;;
      "$2/.local/bin") rank=2 ;;
      "$2/.local/share/mise/shims") rank=3 ;;
      *) rank=4 ;;
    esac
    ((rank >= last)) || {
      printf 'out of order at %s: %s\n' "$dir" "$1"
      return 1
    }
    last=$rank
  done
}

@test "bash, fish and the installers put the managed directories in the shared order" {
  local system=/usr/local/bin:/usr/bin:/bin
  ln -s "$REPO_ROOT/core/shell/bash_profile.symlink" "$HOME/.bash_profile"
  run env -i HOME="$HOME" PATH="$system" bash -lc 'printf "%s\n" "$PATH"; declare -F'
  [ "$status" -eq 0 ]
  # /etc/profile may add its own directories after these.
  [[ "${lines[0]}" == "$HOME/.pi/agent/bin:$HOME/.dotfiles/bin:$HOME/.local/bin:$HOME/.local/share/mise/shims:"* ]]
  assert_shared_order "${lines[0]}" "$HOME"
  [[ "$output" != *managed_tool_path* ]]

  run env -i HOME="$HOME" PATH="$HOME/.dotfiles/bin:$system" bash -c '
    . "$HOME/.dotfiles/libexec/lib/tool-path.sh"; prepend_managed_tool_path; printf "%s\n" "$PATH"'
  assert_shared_order "$output" "$HOME"

  [[ -n "$FISH_BIN" ]] || skip "fish is not installed"
  mkdir -p "$HOME/.config/fish"
  ln -s "$REPO_ROOT/core/fish/config.fish" "$HOME/.config/fish/config.fish"
  run env -i HOME="$HOME" TERM=dumb PATH="$system" "$FISH_BIN" -l -c 'string join : $PATH'
  [ "$status" -eq 0 ]
  [[ "$output" == *"$HOME/.local/bin:$HOME/.local/share/mise/shims:"* ]]
  assert_shared_order "$output" "$HOME"
}

@test "every systemd unit's PATH uses the shared order" {
  local file line count=0
  while IFS=: read -r file line; do
    line=${line#*PATH=}
    assert_shared_order "${line%\"}" %h || {
      printf 'in %s\n' "$file"
      return 1
    }
    count=$((count + 1))
  done < <(cd "$REPO_ROOT" && grep -rE '^Environment="?PATH=' tools)
  [ "$count" -ge 5 ]
}

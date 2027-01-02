#!/usr/bin/env bash
# Find the managed tools without a login shell, and refuse to go on when a tool
# a configured AI harness needs is missing. Sourced, never executed; must not
# change the caller's shell options.
#
# With a Bash login shell, a plain `ssh host cmd` starts a non-login, non-interactive shell that never
# reads ~/.bash_profile, so mise shims, ~/.local/bin (mise,
# claude, copilot) and ~/.pi/agent/bin are not on PATH. This adds the ones that
# exist without reading any rc file.
#
# This is also the shared PATH order: ~/.pi/agent/bin and ~/.dotfiles/bin (the
# gh identity shim), then ~/.local/bin, then mise's shims, then the system.
# bash_profile calls it. fish (core/fish/path.fish) and the systemd units keep
# their own copies, which tests/path_order.bats checks.

# Put each existing managed tool directory on PATH. mise's shims and
# ~/.local/bin go in front unless already there, and ~/.local/bin moves just
# ahead of the shims if it was behind them; anything else, such as a virtualenv,
# keeps its place. Then a ~/.dotfiles/bin already on PATH moves to the front, so
# its gh identity shim wins over them, and ~/.pi/agent/bin (only Pi's launcher)
# goes first. Every call gives the same order.
prepend_managed_tool_path() {
  local shims="${MISE_DATA_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/mise}/shims"
  local user_bin="$HOME/.local/bin" pi_bin="${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}/bin" dir
  for dir in "$shims" "$user_bin"; do
    [[ -d "$dir" && ":$PATH:" != *":$dir:"* ]] || continue
    PATH="$dir${PATH:+:$PATH}"
  done
  if [[ -d "$user_bin" ]]; then
    _move_ahead_on_path "$user_bin" "$shims"
    # macOS's path_helper can list ~/.local/bin after the system directories.
    [[ "$OSTYPE" != darwin* ]] || move_to_path_front "$user_bin"
  fi
  [[ ":$PATH:" != *":$HOME/.dotfiles/bin:"* ]] || move_to_path_front "$HOME/.dotfiles/bin"
  [[ ! -d "$pi_bin" ]] || move_to_path_front "$pi_bin"
  export PATH
}

_remove_from_path() {
  PATH=":$PATH:"
  PATH=${PATH//":$1:"/:}
  PATH=${PATH#:}
  PATH=${PATH%:}
}

move_to_path_front() {
  _remove_from_path "$1"
  PATH="$1${PATH:+:$PATH}"
}

# Move $1, which is on PATH, to just before $2 unless it already comes earlier.
_move_ahead_on_path() {
  local before=":$PATH:" after
  before=${before%%":$2:"*}
  [[ "$before:" != *":$1:"* ]] || return 0
  _remove_from_path "$1"
  after=":$PATH:"
  after=${after#"$before"}
  PATH="$before:$1${after%:}"
  PATH=${PATH#:}
}

# A harness counts as set up on this machine when its config exists. There,
# a missing tool is an error with a fix; elsewhere the installers may skip.
claude_was_set_up() {
  [[ -d "${CLAUDE_CONFIG_DIR:-$HOME/.claude}" ]]
}

pi_was_set_up() {
  [[ -f "${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}/settings.json" ]]
}

# Each check prints an error with the command that fixes it, and fails, when
# the harness was set up here but its tool is missing. Call them after
# prepend_managed_tool_path.
check_claude_tool() {
  claude_was_set_up || return 0
  command -v claude >/dev/null 2>&1 && return 0
  printf '%s\n' \
    "ERROR: Claude Code is set up here (${CLAUDE_CONFIG_DIR:-$HOME/.claude} exists), but no claude command was found on PATH or in ~/.local/bin." \
    "  Fix: reinstall Claude Code into ~/.local/bin with its native installer (https://claude.ai/install.sh), then rerun." \
    "  If this machine no longer uses Claude Code, move ${CLAUDE_CONFIG_DIR:-$HOME/.claude} aside instead." >&2
  return 1
}

check_pi_tool() {
  pi_was_set_up || return 0
  # Run it: a mise shim exists even when mise cannot resolve a node to run.
  node --version >/dev/null 2>&1 && return 0
  printf '%s\n' \
    "ERROR: Pi is set up here (${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}/settings.json exists), but no working node was found on PATH or in mise's shims." \
    "  Fix: run 'mise install node' (mise is usually ~/.local/bin/mise), then rerun." >&2
  return 1
}

check_ai_tools() {
  local missing=0
  check_claude_tool || missing=1
  check_pi_tool || missing=1
  return "$missing"
}

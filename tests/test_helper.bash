# Print the executable a host tool really runs. Call this before HOME changes: a
# mise shim re-resolves its tool on every run, and under a sandboxed HOME it
# dies with "Config files ... are not trusted" because mise walks up from a cwd
# under the real home while its trust state now lives in the sandbox. A shim mise
# cannot resolve falls through to the next PATH entry, as the shim itself would.
resolve_host_tool() {
  local tool="$1" candidate target resolved
  while IFS= read -r candidate; do
    target="$(readlink "$candidate" 2>/dev/null)" || target=""
    if [[ "${target##*/}" != mise ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
    [[ "$target" == /* ]] || target="${candidate%/*}/$target"
    if resolved="$("$target" which "$tool" 2>/dev/null)" && [[ -x "$resolved" ]]; then
      printf '%s\n' "$resolved"
      return 0
    fi
  done < <(type -aP "$tool")
  return 1
}

setup_dotfiles_test() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd -P)"
  export REPO_ROOT
  export TEST_ROOT="$BATS_TEST_TMPDIR/test-root"

  # Resolve tools the sandbox needs but cannot assume are in a system
  # directory while the ambient PATH is still intact. A tool installed through
  # mise, Homebrew, or another user-level manager may otherwise disappear when
  # tests sanitize PATH.
  #
  # Symlink each tool into a dedicated directory rather than appending its
  # containing directory. The symlink farm exposes exactly the named tools and
  # nothing installed beside them.
  export SANDBOX_TOOL_BIN="$TEST_ROOT/tool-bin"
  mkdir -p "$SANDBOX_TOOL_BIN"
  export SANDBOX_TOOL_NAMES=""
  local tool tool_path
  for tool in yq node jq rg sha256sum shasum; do
    tool_path="$(resolve_host_tool "$tool")" || continue
    if [[ "$tool_path" != "$SANDBOX_TOOL_BIN/$tool" ]]; then
      ln -sf "$tool_path" "$SANDBOX_TOOL_BIN/$tool"
    fi
    SANDBOX_TOOL_NAMES="$SANDBOX_TOOL_NAMES $tool"
  done
  if ! resolve_host_tool sha256sum >/dev/null 2>&1 && resolve_host_tool shasum >/dev/null 2>&1; then
    cat >"$SANDBOX_TOOL_BIN/sha256sum" <<'SCRIPT'
#!/bin/sh
exec shasum -a 256 "$@"
SCRIPT
    chmod +x "$SANDBOX_TOOL_BIN/sha256sum"
    SANDBOX_TOOL_NAMES="$SANDBOX_TOOL_NAMES sha256sum"
  fi
  SANDBOX_TOOL_NAMES="${SANDBOX_TOOL_NAMES# }"

  # The host may have an interrupted package install; tests must not see it.
  export DPKG_UPDATES_DIR="$TEST_ROOT/dpkg-updates"
  export HOME="$TEST_ROOT/home"
  export XDG_CONFIG_HOME="$HOME/.config"
  export XDG_DATA_HOME="$HOME/.local/share"
  export XDG_STATE_HOME="$HOME/.local/state"
  export STUB_BIN="$TEST_ROOT/bin"
  mkdir -p "$HOME" "$STUB_BIN"

  # Stubs win, followed by explicitly selected tools: a system namesake must
  # not replace the runtime, yq, or jq implementation selected before sandboxing.
  export PATH="$STUB_BIN:$SANDBOX_TOOL_BIN:/usr/bin:/bin"
  # Sanitizing PATH is not enough on a machine where the interactive shell ran
  # `mise activate` (languages/mise/env.zsh). That exports mise's session state,
  # including __MISE_ORIG_PATH -- the real login PATH. Tests that source zshrc
  # re-enter `mise activate`, which sees a live session and restores that PATH
  # *ahead* of $STUB_BIN, so stubs lose to the real binaries they shadow.
  # Clearing the session state makes the sandbox PATH authoritative. This list
  # mirrors the teardown in mise's own activate output; __MISE_ORIG_PATH is the
  # load-bearing one, the rest keep mise from reconstructing the session.
  unset MISE_SHELL __MISE_SESSION __MISE_ORIG_PATH __MISE_DIFF \
    __MISE_ZSH_PRECMD_RUN __MISE_ZSH_CHPWD_RAN \
    __MISE_ZSH_ACTIVATE_PATH __MISE_ZSH_ACTIVATE_ENV
  # The installers look for Claude Code, Pi, Antigravity CLI, and mise through
  # these; the host's values would point a sandboxed run at real configuration.
  unset CLAUDE_CONFIG_DIR PI_CODING_AGENT_DIR MISE_DATA_DIR AGY_CONFIG_DIR GEMINI_CONFIG_DIR
  # An interactive shell exports these, and the startup files would then use the
  # real checkout instead of the one under the sandboxed HOME.
  unset DOTFILES ZSH
}

stub_command() {
  local name="$1"
  shift
  cat >"$STUB_BIN/$name" <<EOF
#!/usr/bin/env bash
$*
EOF
  chmod +x "$STUB_BIN/$name"
}

# Hide a system copy of a command, so a test can model a machine without it.
# Package managers put tools such as Claude Code in /usr/bin, which the sandbox
# PATH keeps. Swap those directories for links to everything in them but the
# command. Does nothing on a host without a system copy.
hide_host_tool() {
  local tool="$1" farm="$BATS_FILE_TMPDIR/without-$1" staged
  [[ -x "/usr/bin/$tool" || -x "/bin/$tool" ]] || return 0
  if [[ ! -d "$farm" ]]; then
    staged="$(mktemp -d "$BATS_FILE_TMPDIR/staged.XXXXXX")"
    [[ /bin -ef /usr/bin ]] || ln -s /bin/* "$staged"
    ln -sf /usr/bin/* "$staged"
    rm -f "$staged/$tool"
    # Tests in one file run in parallel: the first finished copy wins.
    mv -T "$staged" "$farm" 2>/dev/null || rm -rf -- "$staged"
  fi
  export PATH="$STUB_BIN:$SANDBOX_TOOL_BIN:$farm"
}

assert_file_absent() {
  [ ! -e "$1" ]
}

assert_symlink_target() {
  [ -L "$1" ]
  [ "$(readlink "$1")" = "$2" ]
}

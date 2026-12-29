#!/usr/bin/env bats

load test_helper

setup() {
  # Before the sandbox PATH, which has no Homebrew or ~/.local/bin fish.
  FISH_BIN="$(resolve_host_tool fish)" || FISH_BIN=""
  setup_dotfiles_test
}

# Run fish as a new session would: no inherited fish state, a minimal PATH.
run_fish() {
  [[ -n "$FISH_BIN" ]] || skip "fish is not installed"
  mkdir -p "$HOME/.config/fish"
  ln -sfn "$REPO_ROOT/core/fish/config.fish" "$HOME/.config/fish/config.fish"
  run env -i HOME="$HOME" DOTFILES="${FISH_DOTFILES-$REPO_ROOT}" BROWSER="${FISH_BROWSER-}" TERM=dumb \
    PATH="${FISH_PATH:-$STUB_BIN:/usr/bin:/bin}" "$FISH_BIN" "$@"
}

@test "fish puts the gh shim first, then managed Pi, user bins and mise shims" {
  local dir
  for dir in .pi/agent/bin .local/bin bin .local/share/mise/shims .bun/bin; do
    mkdir -p "$HOME/$dir"
  done
  FISH_PATH="/usr/bin:/bin:$HOME/bin:." run_fish -l -c 'string join : $PATH'
  [ "$status" -eq 0 ]
  # Distros append their own directories afterwards.
  [[ "$output:" == "$REPO_ROOT/bin:$HOME/.pi/agent/bin:$HOME/.local/bin:$HOME/bin:$HOME/.local/share/mise/shims:$HOME/.bun/bin:/usr/bin:/bin:"* ]]
  [[ ":$output:" != *":.:"* ]]
}

@test "a child fish keeps the PATH order it inherits and adds only what is missing" {
  local pi="$HOME/.pi/agent/bin" bin="$HOME/.local/bin" shims="$HOME/.local/share/mise/shims" venv="$HOME/venv/bin"
  local given expected dir
  mkdir -p "$pi" "$bin" "$shims" "$venv"
  printf '#!/bin/sh\n' | tee "$pi/pi" >"$shims/node"
  chmod +x "$pi/pi" "$shims/node"
  while read -r given expected; do
    FISH_PATH="$given" run_fish -c 'string join : $PATH; command -s pi node'
    [ "$status" -eq 0 ]
    [[ "${lines[0]}:" == "$expected:"* ]] || {
      printf 'from %s: %s\n' "$given" "$output"
      return 1
    }
    [ "${lines[1]}" = "$pi/pi" ]
    [ "${lines[2]}" = "$shims/node" ]
    # Only existing directories, each once.
    for dir in /usr/local/bin /usr/local/sbin; do
      [[ ! -d "$dir" || ":${lines[0]}:" == *":$dir:"* ]]
    done
    [ -z "$(tr : '\n' <<<"${lines[0]}" | sort | uniq -d)" ]
  done <<CASES
$REPO_ROOT/bin:/usr/bin:/bin $REPO_ROOT/bin:$pi:$bin:$shims:/usr/bin:/bin
$REPO_ROOT/bin $REPO_ROOT/bin:$pi:$bin:$shims
$REPO_ROOT/bin:/snap/bin $REPO_ROOT/bin:$pi:$bin:$shims:/snap/bin
$venv:$REPO_ROOT/bin:/usr/bin:/bin $venv:$REPO_ROOT/bin:$pi:$bin:$shims:/usr/bin:/bin
$REPO_ROOT/bin:$bin:/usr/bin:/bin $REPO_ROOT/bin:$pi:$bin:$shims:/usr/bin:/bin
$REPO_ROOT/bin:$venv:$bin:/usr/bin $REPO_ROOT/bin:$venv:$pi:$bin:$shims:/usr/bin
$venv:$REPO_ROOT/bin:$pi:$bin:$shims:/usr/bin:/bin $venv:$REPO_ROOT/bin:$pi:$bin:$shims:/usr/bin:/bin
CASES
}

# An SSH command runs `fish -c`, with neither a login shell nor a prompt.
@test "a command over SSH finds managed tools, and gh is the shim in child shells too" {
  local dir shims="$HOME/.local/share/mise/shims"
  mkdir -p "$HOME/.pi/agent/bin" "$HOME/.local/bin" "$shims"
  for dir in "$HOME/.pi/agent/bin" "$HOME/.local/bin" "$shims"; do
    printf '#!/bin/sh\n' | tee "$dir/pi" >"$dir/gh"
    chmod +x "$dir/pi" "$dir/gh"
  done
  printf '#!/bin/sh\n' >"$shims/node"
  chmod +x "$shims/node"
  stub_command gh 'exit 99'
  run_fish -c 'command -s pi node; sh -c "command -v gh; command -v install"; bash -c "command -v gh"'
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "$HOME/.pi/agent/bin/pi" ]
  [ "${lines[1]}" = "$shims/node" ]
  [ "${lines[2]}" = "$REPO_ROOT/bin/gh" ]
  [ "${lines[3]}" = "$(PATH=/usr/bin:/bin command -v install)" ]
  [ "${lines[4]}" = "$REPO_ROOT/bin/gh" ]
}

# Any output here would corrupt scp, rsync and git over SSH.
@test "a non-interactive fish prints nothing, whatever the tools at startup print" {
  local profile args tool
  mkdir -p "$HOME/.local/bin"
  for tool in mise starship nvim kubectl; do
    printf '#!/bin/sh\necho "echo noise from %s"\n' "$tool" >"$HOME/.local/bin/$tool"
    chmod +x "$HOME/.local/bin/$tool"
  done
  for profile in personal work server worker; do
    printf '%s\n' "$profile" >"$HOME/.dotfiles-profile"
    for args in "-c" "-l -c"; do
      # shellcheck disable=SC2086 # two flags
      run_fish $args true
      [ "$status" -eq 0 ]
      [ -z "$output" ]
    done
  done
}

@test "fish adds optional tool directories only when they exist" {
  local dir script='echo "$BUN_INSTALL|$FLYCTL_INSTALL|$PNPM_HOME|:"(string join : $PATH)":"'
  run_fish -l -c "$script"
  [ "$status" -eq 0 ]
  [[ "$output" == "|||:"* ]]
  [[ "$output" != *":$HOME/"* ]]

  for dir in .bun/bin .opencode/bin .fly/bin .cargo/bin .local/share/pnpm go/bin; do
    mkdir -p "$HOME/$dir"
  done
  run_fish -l -c "$script"
  [ "$status" -eq 0 ]
  [[ "$output" == "$HOME/.bun|$HOME/.fly|$HOME/.local/share/pnpm|:"* ]]
  for dir in .bun/bin .opencode/bin .fly/bin .cargo/bin .local/share/pnpm go/bin; do
    [[ "$output" == *":$HOME/$dir:"* ]]
  done
  if [[ -d /usr/local/sbin ]]; then [[ "$output" == *":/usr/local/sbin:"* ]]; fi
}

@test "fish adds the Krew and Agency directories only on the work profile" {
  mkdir -p "$HOME/.krew/bin" "$HOME/.config/agency/CurrentVersion"
  run_fish -l -c 'string join : $PATH'
  [[ "$output" != *"$HOME/.krew/bin"* && "$output" != *agency* ]]

  printf 'work\n' >"$HOME/.dotfiles-profile"
  run_fish -l -c 'source $DOTFILES/core/fish/config.fish; string join : $PATH'
  [ "$status" -eq 0 ]
  [ "$(tr : '\n' <<<"$output" | grep -cx "$HOME/.krew/bin")" -eq 1 ]
  [ "$(tr : '\n' <<<"$output" | grep -cx "$HOME/.config/agency/CurrentVersion")" -eq 1 ]
}

@test "fish exports Pi hyperlinks by default and keeps an explicit choice" {
  local value
  run_fish -c 'sh -c "echo \$PI_HYPERLINKS"'
  [ "$output" = 1 ]
  for value in 0 auto; do
    run_fish -c "set -gx PI_HYPERLINKS $value; source \$DOTFILES/core/fish/config.fish; sh -c 'echo \$PI_HYPERLINKS'"
    [ "$output" = "$value" ]
  done
}

@test "interactive fish startup performs no network or git operations" {
  local name
  for name in git curl wget; do
    stub_command "$name" "echo $name-called >&2; exit 99"
  done
  run_fish -i -c true
  [ "$status" -eq 0 ]
  [[ "$output" != *called* ]]
}

@test "fish loads work settings only on the work profile, and local.fish last" {
  mkdir -p "$HOME/.config/fish"
  printf 'set -gx EDITOR local-editor\n' >"$HOME/.config/fish/local.fish"
  local script='echo "work=$WORK_PROFILE server=$SERVER_PROFILE editor=$EDITOR"; abbr --query aks; and echo work-abbr; abbr --query gco; and echo git-abbr'

  run_fish -i -c "$script"
  [ "$status" -eq 0 ]
  [[ "$output" == *"work= server= editor=local-editor"* ]]
  [[ "$output" == *git-abbr* ]]
  [[ "$output" != *work-abbr* ]]

  printf 'work\n' >"$HOME/.dotfiles-profile"
  run_fish -i -c "$script"
  [ "$status" -eq 0 ]
  [[ "$output" == *"work=1 server= editor=local-editor"* ]]
  [[ "$output" == *work-abbr* ]]

  printf 'server\n' >"$HOME/.dotfiles-profile"
  run_fish -i -c "$script"
  [[ "$output" == *"work= server=1"* ]]
  [[ "$output" != *work-abbr* ]]
}

@test "an empty DOTFILES or BROWSER counts as unset" {
  ln -s "$REPO_ROOT" "$HOME/.dotfiles"
  FISH_DOTFILES="" run_fish -c 'echo "$DOTFILES"; type -q git_main_branch; or echo "$EDITOR"'
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "$HOME/.dotfiles" ]

  # env.fish with its two fixed WSL paths moved into the sandbox.
  local windows="$TEST_ROOT/windows"
  mkdir -p "$windows"
  printf '#!/bin/sh\n' >"$windows/rundll32.exe"
  chmod +x "$windows/rundll32.exe"
  printf 'enabled\n' >"$windows/WSLInterop"
  sed -e "s#/mnt/c/Windows/System32#$windows#g" -e "s#/proc/sys/fs/binfmt_misc#$windows#g" \
    "$REPO_ROOT/core/fish/env.fish" >"$TEST_ROOT/env.fish"
  run_fish --no-config -c "source $TEST_ROOT/env.fish; echo \$BROWSER"
  [[ "$output" == "$windows/rundll32.exe url.dll"* ]]
  FISH_BROWSER=mine run_fish --no-config -c "source $TEST_ROOT/env.fish; echo \$BROWSER"
  [ "$output" = mine ]
}

@test "fish names the current and main branch" {
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
  local repo="$TEST_ROOT/names" expected
  local -a git=(git -C "$repo" -c user.name=t -c user.email=t@example.com)
  names() {
    run_fish -c "cd '$repo'; and source '$REPO_ROOT/core/fish/functions/git_current_branch.fish'
      source '$REPO_ROOT/core/fish/functions/git_main_branch.fish'; git_current_branch; git_main_branch"
  }
  git init -q -b trunk "$repo"
  "${git[@]}" commit -q --allow-empty -m first
  "${git[@]}" update-ref refs/remotes/origin/main HEAD
  "${git[@]}" tag trunk
  names
  # The tag must not turn this into heads/trunk, nor origin/main win over it.
  [ "$output" = $'trunk\ntrunk' ]
  "${git[@]}" switch -q --detach
  "${git[@]}" branch -q -D trunk
  names
  expected="$(git -C "$repo" rev-parse --short HEAD)"
  [ "$output" = "$expected"$'\nmain' ]
}

@test "fish Git helpers pass their arguments to Git" {
  [[ -n "$FISH_BIN" ]] || skip "fish is not installed"
  stub_command git '
    if [[ "$1" == symbolic-ref ]]; then echo refs/heads/current; exit; fi
    printf "<%s>" "$@"
    printf "\n"
  '

  local helper prefix argc expected args script
  for argc in 0 1 3; do
    case "$argc" in
      0)
        args=
        expected='<current>'
        ;;
      1)
        args='topic'
        expected='<topic>'
        ;;
      3)
        args='topic "arg with spaces" --dry-run'
        expected='<topic><arg with spaces><--dry-run>'
        ;;
    esac
    while read -r helper prefix; do
      script="$helper $args"
      case "$helper" in
        ggpnp) prefix="<pull><origin>$expected"$'\n'"<push><origin>$expected" ;;
        *) prefix="$prefix$expected" ;;
      esac
      run_fish -c "set -p fish_function_path '$REPO_ROOT/core/fish/functions'; $script"
      [ "$status" -eq 0 ]
      [ "$output" = "$prefix" ]
    done <<'HELPERS'
ggl <pull><origin>
ggu <pull><--rebase><origin>
ggp <push><origin>
ggf <push><--force><origin>
ggfl <push><--force-with-lease><origin>
ggpnp
HELPERS
  done
}

setup_gclean_repo() {
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
  export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com
  export GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
  GCLEAN_REPO="$TEST_ROOT/gclean"
  git init -q -b main "$GCLEAN_REPO"
  git -C "$GCLEAN_REPO" commit -q --allow-empty -m first
  git -C "$GCLEAN_REPO" branch merged
  git -C "$GCLEAN_REPO" branch master-notes
  git -C "$GCLEAN_REPO" worktree add -q "$TEST_ROOT/linked" -b linked
  git -C "$GCLEAN_REPO" switch -q -c unmerged
  git -C "$GCLEAN_REPO" commit -q --allow-empty -m second
  git -C "$GCLEAN_REPO" switch -q -c current main
}

run_gclean() {
  run_fish -i -c "cd '$GCLEAN_REPO'; and gclean"
}

gclean_branches() {
  git -C "$GCLEAN_REPO" for-each-ref --format='%(refname:lstrip=2)' refs/heads
}

@test "gclean deletes merged branches and keeps main, unmerged and checked-out ones" {
  setup_gclean_repo
  run_gclean
  [ "$status" -eq 0 ]
  [ "$(gclean_branches)" = $'current\nlinked\nmain\nunmerged' ]
  [ -n "$(git -C "$GCLEAN_REPO" reflog show unmerged)" ]
}

@test "gclean measures against the remote when there is no local main branch" {
  setup_gclean_repo
  local source="$GCLEAN_REPO" remote
  for remote in origin upstream; do
    GCLEAN_REPO="$TEST_ROOT/clone-$remote"
    git clone -q -o "$remote" "$source" "$GCLEAN_REPO"
    git -C "$GCLEAN_REPO" branch merged "$remote/main"
    git -C "$GCLEAN_REPO" branch --no-track kept "$remote/unmerged"
    run_gclean
    [ "$status" -eq 0 ]
    [ "$(gclean_branches)" = $'current\nkept' ]
  done
}

@test "gclean ignores a tag named main and spares a branch that moves after the check" {
  setup_gclean_repo
  git -C "$GCLEAN_REPO" config branch.merged.remote origin
  git -C "$GCLEAN_REPO" tag main unmerged
  # Move master-notes to unmerged work just before its deletion.
  local real_git
  real_git=$(command -v git)
  # run_fish starts with a clean environment, so the stub sets its own.
  stub_command git "
    export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
    if [[ \"\$1 \$4\" == 'rev-parse refs/heads/master-notes' ]]; then
      '$real_git' update-ref refs/heads/master-notes refs/heads/unmerged
    fi
    exec '$real_git' \"\$@\"
  "
  run_gclean
  [ "$status" -eq 0 ]
  [ "$(gclean_branches)" = $'current\nlinked\nmain\nmaster-notes\nunmerged' ]
  run "$real_git" -C "$GCLEAN_REPO" config branch.merged.remote
  [ "$status" -ne 0 ]
}

@test "gclean keeps a branch being bisected in a worktree and main behind an alias" {
  setup_gclean_repo
  local first
  first=$(git -C "$GCLEAN_REPO" rev-parse main)
  git -C "$GCLEAN_REPO" worktree add -q "$TEST_ROOT/bisecting" -b bisecting
  git -C "$TEST_ROOT/bisecting" bisect start -q
  git -C "$TEST_ROOT/bisecting" checkout -q --detach
  git -C "$GCLEAN_REPO" symbolic-ref refs/heads/alias refs/heads/main
  run_gclean
  [ "$(git -C "$GCLEAN_REPO" rev-parse main)" = "$first" ]
  git -C "$GCLEAN_REPO" show-ref -q --verify refs/heads/bisecting
}

link_fish() {
  run env HOME="$HOME" FISH_SKEL_CONFIG="$TEST_ROOT/skel.fish" bash -c '
    source "$1/libexec/common.sh"
    SKIPPED_DESTINATIONS=()
    link_fish_config "$1" "$HOME" || exit
    printf "skipped=%s\n" "${#SKIPPED_DESTINATIONS[@]}"
  ' _ "$REPO_ROOT"
}

@test "linking the fish config keeps fish state and turns an existing config into local.fish" {
  mkdir -p "$HOME/.config/fish"
  printf 'state\n' >"$HOME/.config/fish/fish_variables"
  printf 'set -g mine 1\n' >"$HOME/.config/fish/config.fish"

  link_fish
  [ "$status" -eq 0 ]
  assert_symlink_target "$HOME/.config/fish/config.fish" "$REPO_ROOT/core/fish/config.fish"
  [ "$(cat "$HOME/.config/fish/local.fish")" = 'set -g mine 1' ]
  [ "$(cat "$HOME/.config/fish/fish_variables")" = state ]

  link_fish
  [ "$status" -eq 0 ]
  [ "$(cat "$HOME/.config/fish/local.fish")" = 'set -g mine 1' ]
}

@test "linking the fish config only backs up an untouched distro default" {
  mkdir -p "$HOME/.config/fish"
  printf 'source distro\n' | tee "$TEST_ROOT/skel.fish" >"$HOME/.config/fish/config.fish"

  link_fish
  [ "$status" -eq 0 ]
  assert_symlink_target "$HOME/.config/fish/config.fish" "$REPO_ROOT/core/fish/config.fish"
  [ ! -e "$HOME/.config/fish/local.fish" ]
  cat "$HOME"/.config/fish/config.fish.backup* | grep -qx 'source distro'
}

@test "linking the fish config never overwrites when config.fish and local.fish both exist" {
  mkdir -p "$HOME/.config/fish"
  printf 'one\n' >"$HOME/.config/fish/config.fish"
  printf 'two\n' >"$HOME/.config/fish/local.fish"

  link_fish
  [ "$status" -eq 0 ]
  [[ "$output" == *"skipped=1"* ]]
  [ "$(cat "$HOME/.config/fish/config.fish")" = one ]
  [ "$(cat "$HOME/.config/fish/local.fish")" = two ]
}

@test "a fish config that is a symlink is kept, unless it is managed or dangling" {
  local directory="$HOME/.config/fish"
  mkdir -p "$directory" "$TEST_ROOT/other/core/fish"
  printf 'set -g mine 1\n' >"$HOME/mine.fish"
  ln -s ../../mine.fish "$directory/config.fish"
  link_fish
  [[ "$output" == *"skipped=0"* ]]
  assert_symlink_target "$directory/config.fish" "$REPO_ROOT/core/fish/config.fish"
  assert_symlink_target "$directory/local.fish" ../../mine.fish
  [ "$(cat "$directory/local.fish")" = 'set -g mine 1' ]

  # Another checkout's managed link, or one to local.fish, has nothing to keep.
  local target
  for target in "$TEST_ROOT/other/core/fish/config.fish" local.fish; do
    ln -sfn "$target" "$directory/config.fish"
    link_fish
    [[ "$output" == *"skipped=0"* ]]
    assert_symlink_target "$directory/config.fish" "$REPO_ROOT/core/fish/config.fish"
    assert_symlink_target "$directory/local.fish" ../../mine.fish
  done

  ln -sfn /nonexistent/config.fish "$directory/config.fish"
  link_fish
  [[ "$output" == *"skipped=0"* ]]
  [ "$(readlink "$directory"/config.fish.backup*)" = /nonexistent/config.fish ]
}

@test "two overlapping runs never lose the existing fish config" {
  local directory="$HOME/.config/fish"
  mkdir -p "$directory"
  printf 'set -g mine 1\n' >"$directory/config.fish"
  # The other run finishes just before this one moves the file.
  run env HOME="$HOME" bash -c '
    source "$1/libexec/common.sh"
    SKIPPED_DESTINATIONS=()
    mv() {
      if [[ -z "${raced:-}" ]]; then
        raced=1
        (link_fish_config "$root" "$home")
      fi
      command mv "$@"
    }
    link_fish_config "$1" "$HOME"
  ' _ "$REPO_ROOT"
  [ "$status" -eq 0 ]
  assert_symlink_target "$directory/config.fish" "$REPO_ROOT/core/fish/config.fish"
  [ ! -L "$directory/local.fish" ]
  [ "$(cat "$directory/local.fish")" = 'set -g mine 1' ]
}

@test "a managed link made by an overlapping run never becomes local.fish" {
  local directory="$HOME/.config/fish"
  mkdir -p "$directory"
  printf 'source distro\n' | tee "$TEST_ROOT/skel.fish" >"$directory/config.fish"
  # The other run finishes after this one saw the distro default.
  run env HOME="$HOME" FISH_SKEL_CONFIG="$TEST_ROOT/skel.fish" bash -c '
    source "$1/libexec/common.sh"
    SKIPPED_DESTINATIONS=()
    cmp() {
      if [[ -z "${raced:-}" ]]; then
        raced=1
        (link_fish_config "$root" "$home")
      fi
      command cmp "$@"
    }
    link_fish_config "$1" "$HOME"
  ' _ "$REPO_ROOT"
  [ "$status" -eq 0 ]
  assert_symlink_target "$directory/config.fish" "$REPO_ROOT/core/fish/config.fish"
  [ ! -L "$directory/local.fish" ]
  [ ! -e "$directory/local.fish" ]
  cat "$directory"/config.fish.backup* | grep -qx 'source distro'
}

# Args: OS, current login shell, profile, installer arguments.
run_login_shell() {
  local system="$TEST_ROOT/shells"
  mkdir -p "$system"
  printf '#!/bin/sh\n' | tee "$system/fish" >"$system/zsh"
  chmod +x "$system/fish" "$system/zsh"
  printf '/bin/bash\n' >"$TEST_ROOT/etc-shells"
  run env HOME="$HOME" USER=tester SHELL=/bin/stale DOTFILES_PROFILE="$3" SHELLS_FILE="$TEST_ROOT/etc-shells" \
    PATH="$system:$PATH" bash -c '
      SHELL_INSTALL_SOURCE_ONLY=1 source "$1/core/shell/install.sh"
      os=$2 login=$3
      shift 3
      detect_os() { OS=$os; }
      getent() { printf "tester:x:1:1::/home/tester:%s\n" "$login"; }
      dscl() { printf "UserShell: %s\n" "$login"; }
      sudo() { "$@"; }
      [[ -z "${NO_FISH:-}" ]] || find_shell() { [[ "$1" != fish ]] && command -v "$1"; }
      chsh() { printf "chsh %s\n" "$*"; }
      main "$@"
    ' _ "$REPO_ROOT" "$1" "$2" "${@:4}"
}

@test "dot-install never changes the login shell, and fails until it is fish" {
  local os login
  for os in macOS Ubuntu Arch WSL AzureLinux; do
    run_login_shell "$os" /opt/homebrew/bin/fish work
    [ "$status" -eq 0 ]
    [[ "$output" != *chsh* ]]

    for login in /bin/zsh /bin/bash; do
      run_login_shell "$os" "$login" work
      [ "$status" -ne 0 ]
      [[ "$output" == *"Your login shell is $login"*"make -C \"$REPO_ROOT\" fish-shell"* ]]
      [[ "$output" != *chsh* ]]
      [ "$(cat "$TEST_ROOT/etc-shells")" = /bin/bash ]
    done
  done
}

@test "the shell step fails on a fish login while the managed config isn't linked" {
  local directory="$HOME/.config/fish"
  mkdir -p "$directory"
  printf 'one\n' >"$directory/config.fish"
  printf 'two\n' >"$directory/local.fish"
  run_login_shell Arch /usr/bin/fish work
  [ "$status" -ne 0 ]
  [[ "$output" == *"config.fish isn't linked to the managed config"* && "$output" != *XDG_CONFIG_HOME* ]]
  [ "$(cat "$directory/config.fish")" = one ]
  [ "$(cat "$directory/local.fish")" = two ]

  # On its own, an existing config.fish becomes local.fish and the link is made.
  rm "$directory/local.fish"
  run_login_shell Arch /usr/bin/fish work
  [ "$status" -eq 0 ]
  assert_symlink_target "$directory/config.fish" "$REPO_ROOT/core/fish/config.fish"
  [ "$(cat "$directory/local.fish")" = one ]

}

@test "the shell step judges the config fish loads, however XDG_CONFIG_HOME spells its directory" {
  local root arguments
  ln -s "$HOME/.config" "$TEST_ROOT/same"
  for root in "$HOME/.config/" "$HOME/./.config" "$TEST_ROOT/same"; do
    XDG_CONFIG_HOME="$root" run_login_shell Arch /usr/bin/fish work
    [ "$status" -eq 0 ]
    [[ "$output" != *"XDG_CONFIG_HOME is"* ]]
    XDG_CONFIG_HOME="$root" run_login_shell Arch /bin/zsh work --use-fish
    [ "$status" -eq 0 ]
    XDG_CONFIG_HOME="$root" DOTFILES_SET_LOGIN_SHELL=1 run_login_shell Arch /bin/bash server
    [ "$status" -eq 0 ]
    [[ "$output" == *"chsh -s"* ]]
  done

  # A different directory is refused, whether or not it exists, and the message
  # doesn't blame the linked file.
  for root in "$HOME/elsewhere" "$HOME/elsewhere/"; do
    for arguments in "" --use-fish; do
      XDG_CONFIG_HOME="$root" DOTFILES_SET_LOGIN_SHELL=1 run_login_shell Arch /bin/bash work $arguments
      [ "$status" -ne 0 ]
      [[ "$output" == *"XDG_CONFIG_HOME is $root"* && "$output" != *"local.fish"* && "$output" != *chsh* ]]
    done
    XDG_CONFIG_HOME="$root" run_login_shell Arch /usr/bin/fish work
    [ "$status" -ne 0 ]
    [[ "$output" == *"XDG_CONFIG_HOME is $root"* && "$output" != *"local.fish"* ]]
    mkdir -p "$HOME/elsewhere/fish"
  done
}

@test "relink names leftover zsh files too, since it removes the same dead links" {
  ln -s "$REPO_ROOT/core/shell/zshrc.symlink" "$HOME/.zshrc"
  printf 'export MINE=1\n' >"$HOME/.localrc"
  run env HOME="$HOME" bash "$REPO_ROOT/libexec/relink"
  [ "$status" -eq 0 ]
  [ ! -L "$HOME/.zshrc" ]
  [[ "$output" == *"no longer read $HOME/.localrc."* ]]
  [ "$(cat "$HOME/.localrc")" = 'export MINE=1' ]
}

@test "the shell step removes dead links to the zsh files and names local files it no longer reads" {
  local name
  for name in zshrc zshenv zprofile; do
    ln -s "$REPO_ROOT/core/shell/$name.symlink" "$HOME/.$name"
  done
  printf 'export MINE=1\n' >"$HOME/.zprofile.local"
  run_login_shell Arch /usr/bin/fish work
  [ "$status" -eq 0 ]
  for name in zshrc zshenv zprofile; do
    [ ! -L "$HOME/.$name" ]
  done
  [[ "$output" == *"no longer read $HOME/.zprofile.local."* ]]
  [[ "$output" != *.localrc* ]]
  [ "$(cat "$HOME/.zprofile.local")" = 'export MINE=1' ]

  # The file is named even when the links are already gone, as after `make relink`.
  run_login_shell Arch /usr/bin/fish work
  [ "$status" -eq 0 ]
  [[ "$output" == *"no longer read $HOME/.zprofile.local."* ]]
  mv "$HOME/.zprofile.local" "$HOME/.zprofile.old"

  # Your own files and links stay, even a link that points at nothing.
  printf 'mine\n' >"$HOME/.zshrc"
  ln -s "$TEST_ROOT/elsewhere" "$HOME/.zshenv"
  run_login_shell Arch /usr/bin/fish work
  [ "$status" -eq 0 ]
  [ "$(cat "$HOME/.zshrc")" = mine ]
  assert_symlink_target "$HOME/.zshenv" "$TEST_ROOT/elsewhere"
  [[ "$output" != *"no longer read"* ]]
}

@test "an unattended VM setup makes fish the login shell, but never replaces zsh" {
  export DOTFILES_SET_LOGIN_SHELL=1
  run_login_shell Ubuntu /bin/bash server
  [ "$status" -eq 0 ]
  [[ "$output" == *"chsh -s $TEST_ROOT/shells/fish tester"* ]]
  grep -qxF "$TEST_ROOT/shells/fish" "$TEST_ROOT/etc-shells"

  run_login_shell Ubuntu /bin/zsh server
  [ "$status" -ne 0 ]
  [[ "$output" != *chsh* ]]

  # Nobody is there to run the command dot-install would print.
  grep -q 'DOTFILES_SET_LOGIN_SHELL=1 bash .*bin/dot-install' "$REPO_ROOT/tools/worker-vm/cloud-init.yaml"
  grep -q 'DOTFILES_SET_LOGIN_SHELL=1 bash .*bin/dot-install' "$REPO_ROOT/tools/coordinator-vm/provision.sh"
}

@test "the login shell stays put when fish or its managed config is missing" {
  local directory="$HOME/.config/fish" arguments
  mkdir -p "$directory"
  printf 'one\n' >"$directory/config.fish"
  printf 'two\n' >"$directory/local.fish"
  for arguments in "" --use-fish; do
    run_login_shell Arch /bin/bash work $arguments
    [ "$status" -ne 0 ]
    [[ "$output" == *"Your login shell is unchanged"* && "$output" != *chsh* ]]
  done
  [ "$(cat "$TEST_ROOT/etc-shells")" = /bin/bash ]

  NO_FISH=1 run_login_shell Arch /bin/bash personal
  [ "$status" -ne 0 ]
  [[ "$output" == *"fish isn't installed"* && "$output" != *chsh* ]]
}

@test "make fish-shell switches a zsh machine and leaves a fish one alone" {
  run_login_shell macOS /bin/zsh work --use-fish
  [ "$status" -eq 0 ]
  [[ "$output" == *"chsh -s $TEST_ROOT/shells/fish"* ]]
  assert_symlink_target "$HOME/.config/fish/config.fish" "$REPO_ROOT/core/fish/config.fish"

  run_login_shell Arch /usr/bin/fish work --use-fish
  [ "$status" -eq 0 ]
  [[ "$output" != *chsh* ]]
}

@test "pinned fish and Starship install the verified archive and skip a current copy" {
  source "$REPO_ROOT/config/versions.env"
  local payload="$TEST_ROOT/payload" name version digest_key url_part
  mkdir -p "$payload"
  for name in fish starship; do
    if [[ "$name" == fish ]]; then
      version="fish, version $FISH_VERSION" digest_key=FISH_LINUX_AARCH64_SHA256
      url_part="$FISH_RELEASE_BASE/fish-$FISH_VERSION-linux-aarch64.tar.xz"
    else
      version="starship ${STARSHIP_VERSION#v}" digest_key=STARSHIP_LINUX_AARCH64_SHA256
      url_part="$STARSHIP_RELEASE_BASE/starship-aarch64-unknown-linux-musl.tar.gz"
    fi
    printf '#!/bin/sh\necho "%s"\n' "$version" >"$payload/$name"
    chmod +x "$payload/$name"
    run env HOME="$HOME" ARTIFACT_ARCH=arm64 bash -c '
      source "$1/libexec/common.sh"
      payload=$2 name=$3
      download_verified_artifact() { printf "%s %s\n" "$1" "$2"; tar -cf "$3" -C "$payload" "$name"; }
      "install_pinned_$3" "$HOME/.local/bin/$3"
      echo again
      "install_pinned_$3" "$HOME/.local/bin/$3"
    ' _ "$REPO_ROOT" "$payload" "$name"
    [ "$status" -eq 0 ]
    [ "$output" = "$url_part ${!digest_key}"$'\nagain' ]
    [ "$("$HOME/.local/bin/$name")" = "$version" ]
    [ -z "$(find "$HOME/.local/bin" -name '*.staged.*')" ]
  done
}

@test "a failed fish download leaves the installed copy in place" {
  mkdir -p "$HOME/.local/bin"
  printf '#!/bin/sh\necho old\n' >"$HOME/.local/bin/fish"
  chmod +x "$HOME/.local/bin/fish"
  run env HOME="$HOME" ARTIFACT_ARCH=x86_64 bash -c '
    source "$1/libexec/common.sh"
    download_verified_artifact() { return 1; }
    install_pinned_fish "$HOME/.local/bin/fish"
  ' _ "$REPO_ROOT"
  [ "$status" -ne 0 ]
  [ "$("$HOME/.local/bin/fish")" = old ]
}

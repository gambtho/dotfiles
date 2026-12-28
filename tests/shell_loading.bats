#!/usr/bin/env bats

load test_helper

setup() {
  setup_dotfiles_test
}

run_loader() {
  local profile="$1"
  printf '%s\n' "$profile" >"$HOME/.dotfiles-profile"
  run env HOME="$HOME" DOTFILES="$REPO_ROOT" zsh -fc '
    source "$DOTFILES/core/shell/load-custom.zsh" || exit 1
    print "WORK_PROFILE=${WORK_PROFILE:-}"
    print "SERVER_PROFILE=${SERVER_PROFILE:-}"
    if alias aks >/dev/null 2>&1; then
      print WORK_ALIAS_PRESENT
    fi
  '
}

@test "personal profile does not load work or server configuration" {
  run_loader personal
  [ "$status" -eq 0 ]
  [[ "$output" == *"WORK_PROFILE="* ]]
  [[ "$output" == *"SERVER_PROFILE="* ]]
  [[ "$output" != *"WORK_ALIAS_PRESENT"* ]]
}

@test "work profile loads work configuration" {
  run_loader work
  [ "$status" -eq 0 ]
  [[ "$output" == *"WORK_PROFILE=1"* ]]
  [[ "$output" == *"WORK_ALIAS_PRESENT"* ]]
}

@test "server profile does not load work configuration" {
  run_loader server
  [ "$status" -eq 0 ]
  [[ "$output" == *"SERVER_PROFILE=1"* ]]
  [[ "$output" != *"WORK_ALIAS_PRESENT"* ]]
}

@test "archived zsh files are never loaded" {
  run env HOME="$HOME" DOTFILES="$REPO_ROOT" zsh -fc '
    source "$DOTFILES/core/shell/load-custom.zsh" || exit 1
    print "${GOPRIVATE:-}"
  '
  [ "$status" -eq 0 ]
  [[ "$output" != *"goms.io"* ]]
}

@test "zshrc adds Bun, OpenCode and Fly paths only when they are installed" {
  stub_command mise 'exit 0'
  local dir script='
    source "$DOTFILES/core/shell/zshrc.symlink" || exit 1
    print -r -- "RESULT|${BUN_INSTALL-unset}|${FLYCTL_INSTALL-unset}|:$PATH:"
  '
  run env -u BUN_INSTALL -u FLYCTL_INSTALL DOTFILES="$REPO_ROOT" zsh -dfc "$script"
  [ "$status" -eq 0 ]
  [[ "$output" == *"RESULT|unset|unset|"* ]]
  for dir in .bun .opencode .fly; do
    [[ "$output" != *":$HOME/$dir/bin:"* ]]
    mkdir -p "$HOME/$dir/bin"
  done

  run env -u BUN_INSTALL -u FLYCTL_INSTALL DOTFILES="$REPO_ROOT" zsh -dfc "$script"
  [ "$status" -eq 0 ]
  [[ "$output" == *"RESULT|$HOME/.bun|$HOME/.fly|"* ]]
  for dir in .bun .opencode .fly; do
    [[ "$output" == *":$HOME/$dir/bin:"* ]]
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
  run zsh -dfc '
    autoload -Uz is-at-least
    compdef() { :; }
    source "$1/tools/git.plugin.zsh"
    cd "$2" && gclean
  ' _ "$REPO_ROOT" "$GCLEAN_REPO"
}

@test "gclean deletes merged branches and keeps main, unmerged and checked-out ones" {
  setup_gclean_repo
  run_gclean
  [ "$status" -eq 0 ]
  [ "$(git -C "$GCLEAN_REPO" for-each-ref --format='%(refname:short)' refs/heads)" = \
    $'current\nlinked\nmain\nunmerged' ]
  [ -n "$(git -C "$GCLEAN_REPO" reflog show unmerged)" ]
}

@test "gclean measures against origin when there is no local main branch" {
  setup_gclean_repo
  git clone -q "$GCLEAN_REPO" "$TEST_ROOT/clone"
  GCLEAN_REPO="$TEST_ROOT/clone"
  git -C "$GCLEAN_REPO" branch merged origin/main
  git -C "$GCLEAN_REPO" branch --no-track kept origin/unmerged
  run_gclean
  [ "$status" -eq 0 ]
  [ "$(git -C "$GCLEAN_REPO" for-each-ref --format='%(refname:short)' refs/heads)" = $'current\nkept' ]
}

@test "gclean ignores a tag named main and spares a branch that moves after the check" {
  setup_gclean_repo
  git -C "$GCLEAN_REPO" config branch.merged.remote origin
  git -C "$GCLEAN_REPO" tag main unmerged
  # Move master-notes to unmerged work just before its deletion.
  local real_git
  real_git=$(command -v git)
  stub_command git "
    if [[ \"\$1 \$4\" == 'rev-parse refs/heads/master-notes' ]]; then
      '$real_git' update-ref refs/heads/master-notes refs/heads/unmerged
    fi
    exec '$real_git' \"\$@\"
  "
  run_gclean
  [ "$status" -eq 0 ]
  [ "$("$real_git" -C "$GCLEAN_REPO" for-each-ref --format='%(refname:lstrip=2)' refs/heads)" = \
    $'current\nlinked\nmain\nmaster-notes\nunmerged' ]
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

@test "gclean measures against upstream when only upstream has main" {
  setup_gclean_repo
  git clone -q -o upstream "$GCLEAN_REPO" "$TEST_ROOT/clone"
  GCLEAN_REPO="$TEST_ROOT/clone"
  git -C "$GCLEAN_REPO" branch merged upstream/main
  git -C "$GCLEAN_REPO" branch --no-track kept upstream/unmerged
  run_gclean
  [ "$status" -eq 0 ]
  [ "$(git -C "$GCLEAN_REPO" for-each-ref --format='%(refname:short)' refs/heads)" = $'current\nkept' ]
}

@test "shell customizations export Pi hyperlinks by default" {
  run zsh -dfc '
    unset PI_HYPERLINKS
    export DOTFILES="$1"
    source "$DOTFILES/core/shell/load-custom.zsh" || exit 1
    /bin/sh -c '\''test "$PI_HYPERLINKS" = 1'\''
  ' _ "$REPO_ROOT"
  [ "$status" -eq 0 ]
}

@test "shell customizations preserve explicit Pi hyperlink overrides" {
  local value
  for value in 0 auto 1; do
    run zsh -dfc '
      export DOTFILES="$1" PI_HYPERLINKS="$2"
      source "$DOTFILES/core/shell/load-custom.zsh" || exit 1
      /bin/sh -c '\''test "$PI_HYPERLINKS" = "$1"'\'' _ "$2"
    ' _ "$REPO_ROOT" "$value"
    [ "$status" -eq 0 ]
  done
}

@test "non-login zsh finds user commands with minimal PATH" {
  mkdir -p "$HOME/.local/bin" "$HOME/bin"
  printf '#!/bin/sh\n' >"$HOME/.local/bin/pi"
  chmod +x "$HOME/.local/bin/pi"
  ln -s "$REPO_ROOT/core/shell/zshenv.symlink" "$HOME/.zshenv"

  run env -i HOME="$HOME" PATH="/usr/bin:/bin" \
    zsh -c 'command -v pi; print -r -- "$PATH"; source "$HOME/.zshenv"; print -r -- "$PATH"'

  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "$HOME/.local/bin/pi" ]
  [ "${lines[1]}" = "$HOME/.local/bin:$HOME/bin:/usr/bin:/bin" ]
  [ "${lines[2]}" = "${lines[1]}" ]
}

@test "non-login zsh preserves managed command precedence from an inherited PATH" {
  mkdir -p "$HOME/.local/bin" "$HOME/bin" "$HOME/.pi/agent/bin" "$HOME/.dotfiles/bin"
  for command in "$HOME/.local/bin/pi" "$HOME/.pi/agent/bin/pi" \
    "$HOME/.local/bin/gh" "$HOME/.dotfiles/bin/gh"; do
    printf '#!/bin/sh\n' >"$command"
    chmod +x "$command"
  done
  ln -s "$REPO_ROOT/core/shell/zshenv.symlink" "$HOME/.zshenv"

  run env -i HOME="$HOME" \
    PATH="$HOME/.dotfiles/bin:$HOME/.pi/agent/bin:/usr/bin:/bin:$HOME/.local/bin:$HOME/bin" \
    zsh -c 'command -v pi; command -v gh; print -r -- "$PATH"'

  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "$HOME/.pi/agent/bin/pi" ]
  [ "${lines[1]}" = "$HOME/.dotfiles/bin/gh" ]
  [ "${lines[2]}" = "$HOME/.dotfiles/bin:$HOME/.pi/agent/bin:/usr/bin:/bin:$HOME/.local/bin:$HOME/bin" ]
}

@test "login zsh keeps preferring local mise over home bin mise" {
  mkdir -p "$HOME/.local/bin" "$HOME/bin"
  printf '%s\n' '#!/bin/sh' 'printf "printf local"' >"$HOME/.local/bin/mise"
  printf '%s\n' '#!/bin/sh' 'printf "printf bin"' >"$HOME/bin/mise"
  chmod +x "$HOME/.local/bin/mise" "$HOME/bin/mise"
  ln -s "$REPO_ROOT/core/shell/zshenv.symlink" "$HOME/.zshenv"
  ln -s "$REPO_ROOT/core/shell/zprofile.symlink" "$HOME/.zprofile"

  run env -i HOME="$HOME" PATH="/usr/bin:/bin" zsh -lc ':'

  [ "$status" -eq 0 ]
  [ "$output" = local ]
}

@test "shell installer links zshenv for existing installations" {
  run env HOME="$HOME" SHELL_INSTALL_SOURCE_ONLY=1 bash -c '
    source "$1/core/shell/install.sh"
    install_zshenv
  ' _ "$REPO_ROOT"

  [ "$status" -eq 0 ]
  assert_symlink_target "$HOME/.zshenv" "$REPO_ROOT/core/shell/zshenv.symlink"
}

@test "shell installer preserves an existing zshenv as local startup content" {
  printf '%s\n' 'export EXISTING_ZSHENV=preserved' >"$HOME/.zshenv"

  run env HOME="$HOME" SHELL_INSTALL_SOURCE_ONLY=1 bash -c '
    source "$1/core/shell/install.sh"
    install_zshenv
  ' _ "$REPO_ROOT"

  [ "$status" -eq 0 ]
  assert_symlink_target "$HOME/.zshenv" "$REPO_ROOT/core/shell/zshenv.symlink"
  [ "$(cat "$HOME/.zshenv.local")" = 'export EXISTING_ZSHENV=preserved' ]

  run env -i HOME="$HOME" PATH="/usr/bin:/bin" zsh -c 'print -r -- "$EXISTING_ZSHENV"'
  [ "$status" -eq 0 ]
  [ "$output" = preserved ]
}

@test "bootstrap preserves an existing zshenv as local startup content" {
  printf '%s\n' 'export EXISTING_ZSHENV=preserved' >"$HOME/.zshenv"

  run env HOME="$HOME" BOOTSTRAP_SOURCE_ONLY=1 bash -c '
    source "$1/libexec/bootstrap"
    install_dotfiles
  ' _ "$REPO_ROOT"

  [ "$status" -eq 0 ]
  assert_symlink_target "$HOME/.zshenv" "$REPO_ROOT/core/shell/zshenv.symlink"
  [ "$(cat "$HOME/.zshenv.local")" = 'export EXISTING_ZSHENV=preserved' ]
}

@test "bootstrap fails when zshenv linking fails on a fresh home" {
  stub_command ln '
    for argument in "$@"; do
      [[ "$argument" == */core/shell/zshenv.symlink ]] && exit 73
    done
    exec /usr/bin/ln "$@"
  '

  run env HOME="$HOME" BOOTSTRAP_SOURCE_ONLY=1 bash -c '
    source "$1/libexec/bootstrap"
    install_dotfiles
  ' _ "$REPO_ROOT"

  [ "$status" -ne 0 ]
  [ ! -e "$HOME/.zshenv" ]
  [ ! -L "$HOME/.zshenv" ]
  [[ "$output" != *"Symlinks installed"* ]]
}

@test "shell installer restores zshenv when managed link creation fails" {
  printf '%s\n' 'export EXISTING_ZSHENV=preserved' >"$HOME/.zshenv"
  stub_command ln 'exit 73'

  run env HOME="$HOME" SHELL_INSTALL_SOURCE_ONLY=1 bash -c '
    source "$1/core/shell/install.sh"
    install_zshenv
  ' _ "$REPO_ROOT"

  [ "$status" -ne 0 ]
  [ -f "$HOME/.zshenv" ]
  [ ! -L "$HOME/.zshenv" ]
  [ "$(cat "$HOME/.zshenv")" = 'export EXISTING_ZSHENV=preserved' ]
  [ ! -e "$HOME/.zshenv.local" ]
}

@test "core path never places the current directory on PATH" {
  run zsh -fc 'PATH=./bin:/usr/bin:/bin; ZSH="$1"; HOME="$2"; source "$1/core/path.zsh"; print -r -- "$PATH"' _ "$REPO_ROOT" "$HOME"
  [ "$status" -eq 0 ]
  [[ ":$output:" != *":./bin:"* ]]
  [[ ":$output:" == *":$REPO_ROOT/bin:"* ]]
}

@test "shell startup prefers managed Pi over npm and mise copies" {
  mkdir -p "$HOME/.pi/agent/bin" "$HOME/.local/bin"
  printf '#!/bin/sh\n' >"$HOME/.pi/agent/bin/pi"
  printf '#!/bin/sh\n' >"$HOME/.local/bin/pi"
  chmod +x "$HOME/.pi/agent/bin/pi" "$HOME/.local/bin/pi"
  local shell config
  for config in core/path.zsh core/shell/zprofile.symlink core/shell/bash_profile.symlink; do
    shell=zsh
    [[ "$config" == *bash_profile* ]] && shell=bash
    run env HOME="$HOME" PATH="$STUB_BIN:/usr/bin:/bin:$HOME/.local/bin:$HOME/.pi/agent/bin" ZSH="$REPO_ROOT" \
      "$shell" -c 'source "$1"; command -v pi' _ "$REPO_ROOT/$config"
    [ "$status" -eq 0 ]
    [ "${output##*$'\n'}" = "$HOME/.pi/agent/bin/pi" ]
  done
}

@test "core path changes persist after function-scoped loading" {
  run env HOME="$HOME" PATH="/usr/bin:/bin" zsh -dfc '
    load_path() {
      ZSH="$1"
      source "$1/core/path.zsh"
    }
    load_path "$1"
    print -r -- "$PATH"
  ' _ "$REPO_ROOT"
  [ "$status" -eq 0 ]
  [[ ":$output:" == *":$REPO_ROOT/bin:"* ]]
  [[ ":$output:" == *":/usr/bin:"* ]]
}

# Exercise the real exported bin directory without executing any of its tools.
# Moving bin later in PATH would fix install but break the intentional gh shim.
assert_install_lookup() {
  local shell="$1" config="$2"
  shift 2
  ln -s "$REPO_ROOT" "$HOME/.dotfiles"
  # Guarantee a competing gh even when the host installs it outside /usr/bin.
  stub_command gh 'exit 99'
  run "$shell" "$@" -c '
    PATH="$STUB_BIN:/usr/bin:/bin"
    export PATH
    SYSTEM_INSTALL=$(command -v install) || exit 1
    export SYSTEM_INSTALL
    test "$(command -v gh)" = "$STUB_BIN/gh" || exit 1
    ZSH="$HOME/.dotfiles"
    . "$1"
    case ":$PATH:" in
      *":$HOME/.dotfiles/libexec:"* | *":$REPO_ROOT/libexec:"*) exit 1 ;;
    esac
    printf "install: %s\n" "$(command -v install)"
    test "$(command -v install)" = "$SYSTEM_INSTALL" || exit 1
    test "$(command -v gh)" = "$HOME/.dotfiles/bin/gh" || exit 1
    for child in /bin/sh /bin/bash; do
      "$child" -c '\''
        test "$(command -v install)" = "$SYSTEM_INSTALL" &&
        test "$(command -v gh)" = "$HOME/.dotfiles/bin/gh"
      '\'' || exit 1
    done
  ' _ "$REPO_ROOT/$config"
  [ "$status" -eq 0 ]
}

@test "core PATH preserves system install and the gh shim in child shells" {
  assert_install_lookup zsh core/path.zsh -df
}

@test "zsh login PATH preserves system install and the gh shim in child shells" {
  assert_install_lookup zsh core/shell/zprofile.symlink -df
}

@test "bash login PATH preserves system install and the gh shim in child shells" {
  assert_install_lookup bash core/shell/bash_profile.symlink --noprofile --norc
}

@test "zshrc loads customizations from configured DOTFILES root" {
  local custom_root="$TEST_ROOT/custom-dotfiles"
  mkdir -p "$custom_root/core/shell"
  printf 'print CUSTOM_DOTFILES_LOADED\n' >"$custom_root/core/shell/load-custom.zsh"

  run env HOME="$HOME" DOTFILES="$custom_root" PATH="$PATH" zsh -dfc 'source "$1/core/shell/zshrc.symlink"' _ "$REPO_ROOT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"CUSTOM_DOTFILES_LOADED"* ]]
}

# Prezto is installed separately, not available in CI. Model its registration
# without loading its prompt/completion stack; keep make/diff dispatch real.
setup_utility_autoloads() {
  export ZDOTDIR="${1:-$HOME/zsh config}" DOTFILES="$HOME/custom-dotfiles"
  local utility="$ZDOTDIR/.zprezto/modules/utility/functions" name
  mkdir -p "$utility" "$DOTFILES/core/shell"
  printf ':\n' >"$DOTFILES/core/shell/load-custom.zsh"
  printf '%s\n' \
    'ZPREZTODIR=${0:h}' \
    'fpath=("$ZPREZTODIR/modules/utility/functions" $fpath)' \
    'autoload -Uz diff dut make prep psub wdiff zsh-help' >"$ZDOTDIR/.zprezto/init.zsh"
  for name in diff dut make prep psub wdiff zsh-help; do
    printf 'print -r -- %s\n' "$name" >"$utility/$name"
  done
  printf 'command make "$@"\n' >"$utility/make"
  printf 'command diff "$@"\n' >"$utility/diff"
  printf 'snapshot_target:\n\t@echo MAKE_OK\n' >"$HOME/snapshot.mk"
  printf 'different\n' >"$HOME/different"
  stub_command kubectl 'exit 0'
}

@test "zshrc keeps interactive utility wrappers lazy and FPATH unexported" {
  setup_utility_autoloads

  run zsh -dfi -c '
    typeset +x FPATH
    source "$REPO_ROOT/core/shell/zshrc.symlink" || exit 1
    [[ ${(t)FPATH} != *export* ]] || exit 1
    for name in diff dut make prep psub wdiff zsh-help; do
      [[ $functions[$name] == *"autoload -X"* ]] || exit 1
    done
    make -f "$HOME/snapshot.mk" snapshot_target || exit 1
    diff /dev/null /dev/null || exit 1
    diff /dev/null "$HOME/different" >/dev/null
    (( $? == 1 )) || exit 1
    # Re-sourcing must not discard an already loaded wrapper body.
    body=$functions[make]
    source "$REPO_ROOT/core/shell/zshrc.symlink" || exit 1
    [[ $functions[make] == "$body" ]] || exit 1
    print INTERACTIVE_OK
  '

  [ "$status" -eq 0 ]
  [[ "$output" == *"MAKE_OK"* ]]
  [[ "$output" == *"INTERACTIVE_OK"* ]]
}

@test "zshrc utility snapshots run without Prezto on fpath or inherited FPATH" {
  # zsh 5.9 emits stored autoload paths unquoted; use a space-free path for
  # serialization, matching the standard installation. Interactive use above
  # separately exercises a ZDOTDIR containing spaces.
  setup_utility_autoloads "$HOME/zsh"

  run zsh -dfi -c '
    typeset +x FPATH
    source "$REPO_ROOT/core/shell/zshrc.symlink" || exit 1
    # The real snapshot saves function definitions, not fpath/FPATH.
    functions diff dut make prep psub wdiff zsh-help >"$HOME/snapshot.zsh"
    zsh -dfc '\''
      fpath=()
      source "$HOME/snapshot.zsh" || exit 1
      make -f "$HOME/snapshot.mk" snapshot_target || exit 1
      diff /dev/null /dev/null || exit 1
      diff /dev/null "$HOME/different" >/dev/null
      (( $? == 1 )) || exit 1
      for name in dut prep psub wdiff zsh-help; do
        "$name" || exit 1
      done
      (( $#fpath == 0 )) || exit 1
      [[ ${(t)FPATH} != *export* ]] || exit 1
    '\''
  '

  [ "$status" -eq 0 ]
  [[ "$output" == *"MAKE_OK"* ]]
  [[ "$output" != *"function definition file not found"* ]]
  local name
  for name in dut prep psub wdiff zsh-help; do
    [[ "$output" == *"$name"* ]]
  done
}

@test "zshrc performs no network or git operations" {
  stub_command git 'echo git-called >&2; exit 99'
  stub_command curl 'echo curl-called >&2; exit 99'
  ln -s "$REPO_ROOT" "$HOME/.dotfiles"

  run env HOME="$HOME" PATH="$PATH" zsh -dfc 'source "$1/core/shell/zshrc.symlink"' _ "$REPO_ROOT"
  [ "$status" -eq 0 ]
  [[ "$output" != *"called"* ]]
}

@test "personal zshrc does not load Agency" {
  printf 'personal\n' >"$HOME/.dotfiles-profile"
  stub_command mise 'exit 0'

  run env HOME="$HOME" DOTFILES="$REPO_ROOT" PATH="/usr/bin:/bin" zsh -dfc '
    path=("$STUB_BIN" /usr/bin /bin)
    export PATH
    source "$DOTFILES/core/shell/zshrc.symlink"
    print -r -- "$PATH"
  '

  [ "$status" -eq 0 ]
  [[ ":$output:" != *":$HOME/.config/agency/CurrentVersion:"* ]]
  [[ "$output" != *"/home/tng/.config/agency/CurrentVersion"* ]]
}

@test "work zshrc loads the HOME-relative Agency path exactly once" {
  printf 'work\n' >"$HOME/.dotfiles-profile"
  stub_command mise 'exit 0'

  run env HOME="$HOME" DOTFILES="$REPO_ROOT" PATH="/usr/bin:/bin" zsh -dfc '
    path=("$STUB_BIN" /usr/bin /bin)
    export PATH
    source "$DOTFILES/core/shell/zshrc.symlink"
    source "$DOTFILES/core/shell/zshrc.symlink"
    paths=("${(@s/:/)PATH}")
    count=0
    for path in $paths; do
      [[ $path == "$HOME/.config/agency/CurrentVersion" ]] && (( count += 1 ))
    done
    print -r -- "$count|$PATH"
  '

  [ "$status" -eq 0 ]
  [[ "$output" == *"1|"* ]]
}

# A fresh server has mise only in ~/.local/bin, which login files add to PATH
# themselves. Model that install: a mise that emits shim activation and records
# which shell asked, a node shim, and a competing gh shim. Then start real login
# shells with a minimal PATH that already holds the dotfiles bin.
@test "fresh-HOME login shells find mise shims installed under ~/.local/bin" {
  local shims="$HOME/.local/share/mise/shims"
  mkdir -p "$HOME/.local/bin" "$HOME/.dotfiles/bin" "$shims"
  cat >"$HOME/.local/bin/mise" <<'MISE'
#!/bin/sh
[ "$1" = activate ] && [ "$3" = --shims ] || exit 1
printf '%s\n' "$2" >>"$HOME/mise-activations"
printf 'export PATH="%s:$PATH"\n' "$HOME/.local/share/mise/shims"
MISE
  printf '#!/bin/sh\necho node-shim\n' >"$shims/node"
  printf '#!/bin/sh\n' >"$shims/gh"
  printf '#!/bin/sh\n' >"$HOME/.dotfiles/bin/gh"
  chmod +x "$HOME/.local/bin/mise" "$shims/node" "$shims/gh" "$HOME/.dotfiles/bin/gh"
  ln -s "$REPO_ROOT/core/shell/zprofile.symlink" "$HOME/.zprofile"
  ln -s "$REPO_ROOT/core/shell/bash_profile.symlink" "$HOME/.bash_profile"

  local shell
  for shell in zsh bash; do
    rm -f "$HOME/mise-activations"
    run env -i HOME="$HOME" PATH="/usr/bin:/bin:$HOME/.dotfiles/bin" \
      "$shell" -lc 'command -v node && node && command -v gh'
    [ "$status" -eq 0 ]
    [ "${lines[0]}" = "$shims/node" ]
    [ "${lines[1]}" = node-shim ]
    [ "${lines[2]}" = "$HOME/.dotfiles/bin/gh" ]
    [ "$(cat "$HOME/mise-activations")" = "$shell" ]
  done
}

@test "shell files never hard-code a user's home directory" {
  # Comment lines may show example paths; code must use $HOME.
  run bash -c 'cd "$1" || exit 2
    files=()
    while IFS= read -r -d "" file; do files+=("$file"); done \
      < <(git ls-files -z -- "*.zsh" "*.sh" "*.bash" "*.symlink" bin)
    (( ${#files[@]} )) || exit 2
    grep -nE "(^|[^[:alnum:]._/-])/(home|Users)/[[:alnum:]._-]+" -- "${files[@]}" |
      grep -vE "^[^:]+:[0-9]+:[[:space:]]*#"' _ "$REPO_ROOT"
  [ "$status" -eq 1 ]
  [ -z "$output" ]
}

#!/usr/bin/env bats

load test_helper

setup() {
  setup_dotfiles_test
  FISH_BIN="$(resolve_host_tool fish)" || FISH_BIN=""
}

# Run fish as a new session would: no inherited fish state, a minimal PATH.
run_fish() {
  [[ -n "$FISH_BIN" ]] || skip "fish is not installed"
  mkdir -p "$HOME/.config/fish"
  ln -sfn "$REPO_ROOT/core/fish/config.fish" "$HOME/.config/fish/config.fish"
  run env -i HOME="$HOME" DOTFILES="${FISH_DOTFILES:-$REPO_ROOT}" TERM=dumb \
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

@test "a child fish keeps the PATH order it inherits" {
  mkdir -p "$HOME/.local/bin" "$HOME/venv/bin"
  FISH_PATH="$HOME/venv/bin:$REPO_ROOT/bin:/usr/bin:/bin" run_fish -c 'string join : $PATH'
  [ "$status" -eq 0 ]
  [[ "$output:" == "$HOME/venv/bin:$REPO_ROOT/bin:/usr/bin:/bin:"* ]]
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

@test "every zsh git and kubectl alias has a fish counterpart" {
  local name
  while IFS= read -r name; do
    # nocorrect and watch-alias expansion are zsh features.
    [[ "$name" != ssh && "$name" != watch ]] || continue
    if ! grep -qE "^(abbr -a -- |alias )$(printf '%s' "$name" | sed 's/[]!.[]/\\&/g')[ =]" \
      "$REPO_ROOT/core/fish/abbreviations.fish" "$REPO_ROOT/work/aliases.fish"; then
      printf 'missing in fish: %s\n' "$name"
      return 1
    fi
  done < <(sed -nE "s/^[[:space:]]*(\|\| |&& )?alias ([^=[:space:]]+)=.*/\2/p" \
    "$REPO_ROOT/tools/git.plugin.zsh" "$REPO_ROOT/tools/kubernetes/aliases.zsh" \
    "$REPO_ROOT/tools/kubernetes/k8s.plugin.zsh" "$REPO_ROOT/work/k8s-aliases.zsh")
}

@test "fish gclean deletes merged branches and keeps main, unmerged and checked-out ones" {
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
  local repo="$TEST_ROOT/gclean"
  local -a git=(git -C "$repo" -c user.name=t -c user.email=t@example.com)
  git init -q -b main "$repo"
  "${git[@]}" commit -q --allow-empty -m first
  "${git[@]}" branch merged
  "${git[@]}" branch master-notes
  "${git[@]}" worktree add -q "$TEST_ROOT/linked" -b linked
  "${git[@]}" switch -q -c unmerged
  "${git[@]}" commit -q --allow-empty -m second
  "${git[@]}" switch -q -c current main
  # A tag of the same name must not stand in for the branch.
  "${git[@]}" tag main unmerged

  run_fish -i -c "cd '$repo'; and gclean"
  [ "$status" -eq 0 ]
  [ "$(git -C "$repo" for-each-ref --format='%(refname:lstrip=2)' refs/heads)" = \
    $'current\nlinked\nmain\nunmerged' ]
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
      chsh() { printf "chsh %s\n" "$*"; }
      main "$@"
    ' _ "$REPO_ROOT" "$1" "$2" "${@:4}"
}

@test "dot-install never replaces a fish or zsh login shell" {
  local os current profile
  for os in macOS Arch WSL AzureLinux; do
    for current in /usr/bin/fish /opt/homebrew/bin/fish /bin/zsh; do
      for profile in work server; do
        run_login_shell "$os" "$current" "$profile"
        [ "$status" -eq 0 ]
        [[ "$output" != *chsh* ]]
      done
    done
  done
}

@test "a new machine gets fish, and a server or worker gets zsh" {
  local profile expected
  for profile in personal work server worker; do
    expected=fish
    [[ "$profile" != server && "$profile" != worker ]] || expected=zsh
    run_login_shell Ubuntu /bin/bash "$profile"
    [ "$status" -eq 0 ]
    [[ "$output" == *"chsh -s $TEST_ROOT/shells/$expected tester"* ]]
    grep -qxF "$TEST_ROOT/shells/$expected" "$TEST_ROOT/etc-shells"
  done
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

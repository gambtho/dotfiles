#!/usr/bin/env bats

load test_helper

setup() {
  setup_dotfiles_test
}

@test "macOS bash login PATH keeps local kubectl ahead of the system client" {
  local system_bin="$TEST_ROOT/usr/local/bin"
  mkdir -p "$system_bin" "$HOME/.local/bin" "$HOME/.dotfiles"
  ln -s "$REPO_ROOT/libexec" "$HOME/.dotfiles/libexec"
  touch "$system_bin/kubectl" "$HOME/.local/bin/kubectl"
  chmod +x "$system_bin/kubectl" "$HOME/.local/bin/kubectl"
  run bash --noprofile --norc -c '
    OSTYPE=darwin
    export PATH="/usr/local/bin:$2:/usr/bin:/bin:$HOME/.local/bin"
    source "$1/core/shell/bash_profile.symlink"
    command -v kubectl
  ' _ "$REPO_ROOT" "$system_bin"
  [ "$status" -eq 0 ]
  [ "$output" = "$HOME/.local/bin/kubectl" ]
}

@test "bash login prefers managed Pi over npm and mise copies" {
  mkdir -p "$HOME/.pi/agent/bin" "$HOME/.local/bin" "$HOME/.dotfiles"
  ln -s "$REPO_ROOT/libexec" "$HOME/.dotfiles/libexec"
  printf '#!/bin/sh\n' | tee "$HOME/.pi/agent/bin/pi" >"$HOME/.local/bin/pi"
  chmod +x "$HOME/.pi/agent/bin/pi" "$HOME/.local/bin/pi"
  run env PATH="$STUB_BIN:/usr/bin:/bin:$HOME/.local/bin:$HOME/.pi/agent/bin" \
    bash -c 'source "$1"; command -v pi' _ "$REPO_ROOT/core/shell/bash_profile.symlink"
  [ "$status" -eq 0 ]
  [ "${output##*$'\n'}" = "$HOME/.pi/agent/bin/pi" ]
}

# Exercise the real exported bin directory without executing any of its tools.
# Moving bin later in PATH would fix install but break the intentional gh shim.
@test "bash login PATH preserves system install and the gh shim in child shells" {
  ln -s "$REPO_ROOT" "$HOME/.dotfiles"
  # Guarantee a competing gh even when the host installs it outside /usr/bin.
  stub_command gh 'exit 99'
  run bash --noprofile --norc -c '
    PATH="$STUB_BIN:/usr/bin:/bin"
    export PATH
    SYSTEM_INSTALL=$(command -v install) || exit 1
    export SYSTEM_INSTALL
    test "$(command -v gh)" = "$STUB_BIN/gh" || exit 1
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
  ' _ "$REPO_ROOT/core/shell/bash_profile.symlink"
  [ "$status" -eq 0 ]
}

# A fresh server has mise only in ~/.local/bin, which the login profile adds to
# PATH itself. Model that install: a mise that emits shim activation, a node
# shim, and a competing gh shim. Then start a real login shell with a minimal
# PATH that already holds the dotfiles bin.
@test "a fresh-HOME bash login shell finds mise shims installed under ~/.local/bin" {
  local shims="$HOME/.local/share/mise/shims"
  mkdir -p "$HOME/.local/bin" "$HOME/.dotfiles/bin" "$shims"
  ln -s "$REPO_ROOT/libexec" "$HOME/.dotfiles/libexec"
  cat >"$HOME/.local/bin/mise" <<'MISE'
#!/bin/sh
[ "$1" = activate ] && [ "$3" = --shims ] || exit 1
printf 'export PATH="%s:$PATH"\n' "$HOME/.local/share/mise/shims"
MISE
  printf '#!/bin/sh\necho node-shim\n' >"$shims/node"
  printf '#!/bin/sh\n' >"$shims/gh"
  printf '#!/bin/sh\n' >"$HOME/.dotfiles/bin/gh"
  chmod +x "$HOME/.local/bin/mise" "$shims/node" "$shims/gh" "$HOME/.dotfiles/bin/gh"
  ln -s "$REPO_ROOT/core/shell/bash_profile.symlink" "$HOME/.bash_profile"

  run env -i HOME="$HOME" PATH="/usr/bin:/bin:$HOME/.dotfiles/bin" \
    bash -lc 'command -v node && node && command -v gh'
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "$shims/node" ]
  [ "${lines[1]}" = node-shim ]
  [ "${lines[2]}" = "$HOME/.dotfiles/bin/gh" ]
}

@test "the bash login profile loads local settings without letting them shadow the gh shim" {
  mkdir -p "$HOME/.dotfiles/bin" "$HOME/app/bin"
  ln -s "$REPO_ROOT/libexec" "$HOME/.dotfiles/libexec"
  ln -s "$REPO_ROOT/core/shell/bash_profile.symlink" "$HOME/.bash_profile"
  printf 'export APP_LOADED=yes\nexport PATH="$HOME/app/bin:$PATH"\n' >"$HOME/.bash_profile.local"
  run env -i HOME="$HOME" PATH=/usr/bin:/bin bash -lc 'printf "%s\n%s\n" "$APP_LOADED" "$PATH"'
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = yes ]
  [[ "${lines[1]}" == "$HOME/.dotfiles/bin:$HOME/app/bin:"* ]]
}

@test "bootstrap fails when a dotfile cannot be linked" {
  stub_command ln '
    for argument in "$@"; do
      [[ "$argument" == */core/shell/bash_profile.symlink ]] && exit 73
    done
    exec /usr/bin/ln "$@"
  '

  run env HOME="$HOME" BOOTSTRAP_SOURCE_ONLY=1 bash -c '
    source "$1/libexec/bootstrap"
    install_dotfiles
  ' _ "$REPO_ROOT"

  [ "$status" -ne 0 ]
  [ ! -L "$HOME/.bash_profile" ]
  [[ "$output" != *"Symlinks installed"* ]]
}

@test "shell files never hard-code a user's home directory" {
  # Comment lines may show example paths; code must use $HOME.
  run bash -c 'cd "$1" || exit 2
    files=()
    while IFS= read -r -d "" file; do files+=("$file"); done \
      < <(git ls-files -z -- "*.fish" "*.sh" "*.bash" "*.symlink" bin)
    (( ${#files[@]} )) || exit 2
    grep -nE "(^|[^[:alnum:]._/-])/(home|Users)/[[:alnum:]._-]+" -- "${files[@]}" |
      grep -vE "^[^:]+:[0-9]+:[[:space:]]*#"' _ "$REPO_ROOT"
  [ "$status" -eq 1 ]
  [ -z "$output" ]
}

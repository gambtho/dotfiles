#!/usr/bin/env bats

load test_helper

setup() {
  setup_dotfiles_test
  source "$REPO_ROOT/config/versions.env"
  export COPILOT_CLI_VERSION
  installer="$REPO_ROOT/ai/copilot/install.sh"
  target="$HOME/.local/bin/copilot"
  asset=copilot-linux-x64.tar.gz
  stub_command uname 'case "$1" in -s) echo Linux;; -m) echo x86_64;; *) exit 91;; esac'
  stub_command getconf '[[ "$1" == GNU_LIBC_VERSION ]]'
  fake_copilot "$TEST_ROOT/copilot" "$COPILOT_CLI_VERSION"
  tar -czf "$TEST_ROOT/archive" -C "$TEST_ROOT" copilot
  printf '%s  %s\n' "$(sha256sum "$TEST_ROOT/archive" | awk '{print $1}')" "$asset" >"$TEST_ROOT/checksums"
  stub_command curl '
    case "${@: -3:1}" in
      "https://github.com/github/copilot-cli/releases/download/v$COPILOT_CLI_VERSION/SHA256SUMS.txt") file=checksums ;;
      "https://github.com/github/copilot-cli/releases/download/v$COPILOT_CLI_VERSION/copilot-linux-x64.tar.gz") file=archive ;;
      *) exit 92 ;;
    esac
    echo "$file" >>"$TEST_ROOT/downloads"
    cp "$TEST_ROOT/$file" "${!#}"
  '
}

fake_copilot() {
  mkdir -p "$(dirname "$1")"
  cat >"$1" <<SCRIPT
#!/bin/sh
[ "\$COPILOT_AUTO_UPDATE" = false ] || exit 93
case "\$*" in
  --version) printf 'GitHub Copilot CLI %s.\\nRun copilot update to check for updates.\\n' '$2' ;;
  'config --global autoUpdate') cat "\$TEST_ROOT/auto-update" ;;
  'config --global autoUpdate false') echo false >"\$TEST_ROOT/auto-update" ;;
  *) exit 94 ;;
esac
SCRIPT
  chmod +x "$1"
}

@test "Copilot installs the verified, exact release and disables updates on a fresh install" {
  run bash "$installer"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Installed Copilot CLI $COPILOT_CLI_VERSION"* ]]
  [ "$(<"$TEST_ROOT/downloads")" = $'checksums\narchive' ]
  [ "$(<"$TEST_ROOT/auto-update")" = false ]
  cmp "$target" "$TEST_ROOT/copilot"
}

@test "Copilot upgrades older but leaves equal and newer copies alone" {
  fake_copilot "$target" 0.9.9
  run bash "$installer"
  [ "$status" -eq 0 ]
  [[ "$output" == *"previous: 0.9.9"* ]]
  rm "$TEST_ROOT/downloads"
  run bash "$installer"
  [ "$status" -eq 0 ]
  [[ "$output" == *"at the pin"* ]]
  fake_copilot "$TEST_ROOT/newer" 99.0.0
  rm "$target"
  ln -s "$TEST_ROOT/newer" "$target"
  run bash "$installer"
  [ "$status" -eq 0 ]
  [[ "$output" == *"not downgrading"* ]]
  [ "$(readlink "$target")" = "$TEST_ROOT/newer" ]
  [ ! -e "$TEST_ROOT/downloads" ]
}

@test "Copilot previews and repairs a dangling local symlink" {
  mkdir -p "${target%/*}"
  ln -s "$TEST_ROOT/missing" "$target"

  run bash "$installer" --check
  [ "$status" -eq 0 ]
  [[ "$output" == *"[dry-run] Would install Copilot CLI $COPILOT_CLI_VERSION"* ]]
  [ "$(readlink "$target")" = "$TEST_ROOT/missing" ]
  [ ! -e "$TEST_ROOT/downloads" ]

  run bash "$installer"
  [ "$status" -eq 0 ]
  [[ "$output" == *"previous: none"* ]]
  [ ! -L "$target" ]
  cmp "$target" "$TEST_ROOT/copilot"
  [ "$(<"$TEST_ROOT/auto-update")" = false ]
}

@test "Copilot refuses corrupt downloads without changing an existing binary" {
  fake_copilot "$target" 0.9.9
  cp "$target" "$TEST_ROOT/old"
  printf 'corrupt\n' >>"$TEST_ROOT/archive"
  run bash "$installer"
  [ "$status" -ne 0 ]
  [[ "$output" == *"checksum mismatch"* ]]
  cmp "$target" "$TEST_ROOT/old"
  [ -z "$(find "${target%/*}" -name '.copilot-install.*')" ]
}

@test "Copilot check and invalid arguments are nonmutating" {
  run bash "$installer" --check
  [ "$status" -eq 0 ]
  [[ "$output" == *"[dry-run] Would install Copilot CLI $COPILOT_CLI_VERSION"* ]]
  [ ! -e "$HOME/.local" ]
  [ ! -e "$TEST_ROOT/downloads" ]
  fake_copilot "$target" 0.9.9
  run bash "$installer" --check
  [ "$status" -eq 0 ]
  [[ "$output" == *"installed: 0.9.9"* ]]
  run bash "$installer" --check extra
  [ "$status" -eq 2 ]
  run bash "$installer" --chekc
  [ "$status" -eq 2 ]
  [ ! -e "$TEST_ROOT/downloads" ]
  [ ! -e "$TEST_ROOT/auto-update" ]
}

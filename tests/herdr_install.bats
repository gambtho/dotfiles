#!/usr/bin/env bats

load test_helper

setup() {
  setup_dotfiles_test
}

# Every test sources the installer instead of executing it, matching the
# pattern in tests/font_install.bats: sourcing lets a test override a single
# function (download_verified_artifact) without a PATH stub, and keeps the
# real main() from running.
source_installer() {
  run env HERDR_INSTALL_SOURCE_ONLY=1 \
    HERDR_INSTALL_DIR="$TEST_ROOT/bin" \
    HERDR_STATE_ROOT="$TEST_ROOT/state" \
    HERDR_CONFIG_ROOT="$TEST_ROOT/config/herdr" \
    "$@"
}

@test "require_platform refuses a non-Linux host" {
  source_installer HERDR_OS=Darwin bash -c '
    source "$1/tools/herdr/install.sh"
    require_platform
  ' _ "$REPO_ROOT"

  [ "$status" -ne 0 ]
  [[ "$output" == *"Linux only"* ]]
}

@test "an unsupported host is refused before anything is written" {
  # Goes through main (not herdr_asset_os directly) so the assertion below
  # exercises the ordering the test name claims: the platform gate runs before
  # install_pinned_binary and install_config, so neither published artifact
  # should exist afterward.
  source_installer HERDR_OS=FreeBSD bash -c '
    source "$1/tools/herdr/install.sh"
    main
  ' _ "$REPO_ROOT"

  [ "$status" -ne 0 ]
  [[ "$output" == *"Linux and macOS only"* ]]
  [ ! -e "$TEST_ROOT/bin/herdr" ]
  [ ! -e "$TEST_ROOT/config/herdr/config.toml" ]
}

@test "macOS installs the pinned macOS asset and the config" {
  local arch digest
  while read -r arch digest; do
    source_installer HERDR_OS=Darwin HERDR_ARCH="$arch" \
      HERDR_EXPECTED_URL="https://github.com/herdrdev/herdr/releases/download/v0.9.5/herdr-macos-$arch" \
      HERDR_EXPECTED_SHA256="$digest" bash -c '
      source "$1/tools/herdr/install.sh"
      download_verified_artifact() {
        [[ "$1" == "$HERDR_EXPECTED_URL" && "$2" == "$HERDR_EXPECTED_SHA256" && "$4" == 0755 ]] || {
          printf "Unexpected Herdr artifact request: %s %s %s\n" "$1" "$2" "$4" >&2
          return 1
        }
        printf "verified-asset\n" >"$3"
        chmod "$4" "$3"
      }
      main
    ' _ "$REPO_ROOT"

    [ "$status" -eq 0 ]
    [ "$(<"$TEST_ROOT/bin/herdr")" = verified-asset ]
    [ "$(<"$TEST_ROOT/state/installed-version")" = v0.9.5 ]
    [ -f "$TEST_ROOT/config/herdr/config.toml" ]
    rm -r "$TEST_ROOT/bin" "$TEST_ROOT/state" "$TEST_ROOT/config"
  done <<'ASSETS'
x86_64 5fb0a908ec7f6745e3e245738b06bfad56c46391c391ab3c0955fbead01f1369
aarch64 fb77c2232a05a8035421382c894392f4174e4e38a18e48af3dd0290157c3a7e2
ASSETS
}

@test "an unsupported architecture is refused" {
  source_installer HERDR_ARCH=riscv64 bash -c '
    source "$1/tools/herdr/install.sh"
    require_platform
  ' _ "$REPO_ROOT"

  [ "$status" -ne 0 ]
  [[ "$output" == *"Unsupported Herdr architecture: riscv64"* ]]
}

@test "architecture spellings map to upstream asset names" {
  # Upstream names assets by uname arch (x86_64/aarch64), not amd64/arm64, so
  # both spellings of each have to land on the uname form or the download 404s.
  local spelling expected
  for spelling in x86_64 amd64; do
    source_installer HERDR_ARCH="$spelling" bash -c '
      source "$1/tools/herdr/install.sh"
      require_platform
    ' _ "$REPO_ROOT"
    [ "$status" -eq 0 ]
    [[ "$output" == "x86_64" ]]
  done

  for spelling in aarch64 arm64; do
    source_installer HERDR_ARCH="$spelling" bash -c '
      source "$1/tools/herdr/install.sh"
      require_platform
    ' _ "$REPO_ROOT"
    [ "$status" -eq 0 ]
    [[ "$output" == "aarch64" ]]
  done
}

@test "the pinned install publishes the binary, then the marker" {
  source_installer bash -c '
    source "$1/tools/herdr/install.sh"
    download_verified_artifact() { printf "fake-herdr\n" >"$3"; chmod "$4" "$3"; }
    install_pinned_binary x86_64
  ' _ "$REPO_ROOT"

  [ "$status" -eq 0 ]
  [ -f "$TEST_ROOT/bin/herdr" ]
  [ -x "$TEST_ROOT/bin/herdr" ]
  [ ! -L "$TEST_ROOT/bin/herdr" ]
  run cat "$TEST_ROOT/state/installed-version"
  [[ "$output" == "v0.9.5" ]]
}

@test "the reviewed pin selects the verified Linux asset and checksum for each architecture" {
  local arch digest
  while read -r arch digest; do
    source_installer HERDR_EXPECTED_URL="https://github.com/herdrdev/herdr/releases/download/v0.9.5/herdr-linux-$arch" \
      HERDR_EXPECTED_SHA256="$digest" bash -c '
      source "$1/tools/herdr/install.sh"
      download_verified_artifact() {
        [[ "$1" == "$HERDR_EXPECTED_URL" && "$2" == "$HERDR_EXPECTED_SHA256" && "$4" == 0755 ]] || {
          printf "Unexpected Herdr artifact request: %s %s %s\n" "$1" "$2" "$4" >&2
          return 1
        }
        printf "verified-asset\n" >"$3"
        chmod "$4" "$3"
      }
      install_pinned_binary "$2"
    ' _ "$REPO_ROOT" "$arch"

    [ "$status" -eq 0 ]
    [ -x "$TEST_ROOT/bin/herdr" ]
    [ "$(<"$TEST_ROOT/bin/herdr")" = verified-asset ]
    [ "$(<"$TEST_ROOT/state/installed-version")" = v0.9.5 ]
    rm "$TEST_ROOT/bin/herdr" "$TEST_ROOT/state/installed-version"
  done <<'ASSETS'
x86_64 14d9e8bc8b4a9e0118d77c32266f76d461f09b40342eb23752960bd89f59929d
aarch64 17d7536f2da50859523680ef279dffcac8e4a235f4e46fe8da6c2ec44141897c
ASSETS
}

@test "a previous 0.8.0 marker does not skip the reviewed upgrade" {
  mkdir -p "$TEST_ROOT/bin" "$TEST_ROOT/state"
  printf 'old-herdr\n' >"$TEST_ROOT/bin/herdr"
  chmod +x "$TEST_ROOT/bin/herdr"
  printf 'v0.8.0\n' >"$TEST_ROOT/state/installed-version"

  source_installer bash -c '
    source "$1/tools/herdr/install.sh"
    download_verified_artifact() { printf "replacement-herdr\n" >"$3"; chmod "$4" "$3"; }
    install_pinned_binary x86_64
  ' _ "$REPO_ROOT"

  [ "$status" -eq 0 ]
  [ "$(<"$TEST_ROOT/bin/herdr")" = replacement-herdr ]
  [ "$(<"$TEST_ROOT/state/installed-version")" = v0.9.5 ]
}

@test "a second run with a matching marker does not re-download" {
  source_installer bash -c '
    source "$1/tools/herdr/install.sh"
    download_verified_artifact() { printf "fake-herdr\n" >"$3"; chmod "$4" "$3"; }
    install_pinned_binary x86_64
    # Any download on the second pass is a failure, not a no-op.
    download_verified_artifact() { printf "re-downloaded\n" >&2; return 1; }
    install_pinned_binary x86_64
  ' _ "$REPO_ROOT"

  [ "$status" -eq 0 ]
  [[ "$output" == *"already installed"* ]]
  [[ "$output" != *"re-downloaded"* ]]
}

@test "a symlinked binary with a matching marker is repaired, not trusted" {
  # The binary and the marker are published by two separate renames, so an
  # interrupted run can pair one with the other. The marker test alone would
  # skip the reinstall and leave the mismatch in place forever.
  mkdir -p "$TEST_ROOT/bin" "$TEST_ROOT/state"
  ln -s /nonexistent "$TEST_ROOT/bin/herdr"

  source_installer bash -c '
    source "$1/tools/herdr/install.sh"
    printf "%s\n" "$HERDR_VERSION" >"$HERDR_STATE_ROOT/installed-version"
    download_verified_artifact() { printf "fake-herdr\n" >"$3"; chmod "$4" "$3"; }
    install_pinned_binary x86_64
  ' _ "$REPO_ROOT"

  [ "$status" -eq 0 ]
  [ ! -L "$TEST_ROOT/bin/herdr" ]
  [ -f "$TEST_ROOT/bin/herdr" ]
}

@test "a symlinked marker is treated as absent rather than followed" {
  mkdir -p "$TEST_ROOT/state"
  printf 'v0.8.0\n' >"$TEST_ROOT/state/planted"
  ln -s "$TEST_ROOT/state/planted" "$TEST_ROOT/state/installed-version"

  source_installer bash -c '
    source "$1/tools/herdr/install.sh"
    installed_marker
  ' _ "$REPO_ROOT"

  [ "$status" -ne 0 ]
}

@test "the config is installed when absent" {
  source_installer bash -c '
    source "$1/tools/herdr/install.sh"
    install_config
  ' _ "$REPO_ROOT"

  [ "$status" -eq 0 ]
  [ -f "$TEST_ROOT/config/herdr/config.toml" ]
  run cat "$TEST_ROOT/config/herdr/config.toml"
  [[ "$output" == *'name = "tokyo-night"'* ]]
  [[ "$output" == *"version_check = false"* ]]
}

@test "new installs render lane attention defaults" {
  source_installer bash -c '
    source "$1/tools/herdr/install.sh"
    install_config
  ' _ "$REPO_ROOT"
  [ "$status" -eq 0 ]
  run python3 - "$TEST_ROOT/config/herdr/config.toml" <<'PY'
import sys, tomllib
with open(sys.argv[1], "rb") as source:
    config = tomllib.load(source)
ui = config["ui"]
assert ui["prompt_new_workspace_name"] is False
assert ui["agent_panel_sort"] == "priority"
assert ui["hide_tab_bar_when_single_tab"] is True
assert ui["toast"]["delivery"] == "herdr"
assert config["onboarding"] is False
assert ui["sidebar"]["agents"]["rows"] == [["state_icon"]]
spaces = ui["sidebar"]["spaces"]["rows"][0]
assert spaces[:2] == ["state_icon", "workspace"]
assert spaces[2]["token"] == "$needs"
assert spaces[2]["rules"] == [{"equals": "0", "hide": True}]
PY
  [ "$status" -eq 0 ]
}

@test "an edited config is left alone and reported as drift" {
  mkdir -p "$TEST_ROOT/config/herdr"
  printf '[theme]\nname = "kanagawa"\n' >"$TEST_ROOT/config/herdr/config.toml"

  source_installer bash -c '
    source "$1/tools/herdr/install.sh"
    install_config
  ' _ "$REPO_ROOT"

  [ "$status" -eq 0 ]
  [[ "$output" == *"differs from the shipped defaults"* ]]
  run cat "$TEST_ROOT/config/herdr/config.toml"
  [[ "$output" == *"kanagawa"* ]]
}

@test "install_config leaves no staging litter behind" {
  source_installer bash -c '
    source "$1/tools/herdr/install.sh"
    install_config
    install_config
  ' _ "$REPO_ROOT"

  [ "$status" -eq 0 ]
  run find "$TEST_ROOT/config/herdr" -name '.config.toml.*'
  [[ -z "$output" ]]
}

@test "a directory at the destination is refused rather than descended into" {
  mkdir -p "$TEST_ROOT/bin/herdr"

  source_installer bash -c '
    source "$1/tools/herdr/install.sh"
    validate_install_target "$2"
  ' _ "$REPO_ROOT" "$TEST_ROOT/bin/herdr"

  [ "$status" -ne 0 ]
  [[ "$output" == *"Refusing to replace directory"* ]]
}

@test "--check reports the plan without writing anything" {
  source_installer bash -c '
    source "$1/tools/herdr/install.sh"
    main --check
  ' _ "$REPO_ROOT"

  [ "$status" -eq 0 ]
  [[ "$output" == *"v0.9.5"* ]]
  [[ "$output" != *"plugin:"* ]]
  [[ "$output" == *"(none)"* ]]
  [ ! -e "$TEST_ROOT/bin/herdr" ]
  [ ! -e "$TEST_ROOT/config/herdr/config.toml" ]
}

@test "the shipped config disables the background updater" {
  # The pin in config/versions.env is only meaningful if Herdr does not update
  # itself out from under it.
  run cat "$REPO_ROOT/tools/herdr/config.toml.template"
  [ "$status" -eq 0 ]
  [[ "$output" == *"version_check = false"* ]]
}

@test "fresh config has no retired plugin actions" {
  source_installer bash -c '
    source "$1/tools/herdr/install.sh"
    install_config
  ' _ "$REPO_ROOT"
  [ "$status" -eq 0 ]
  run python3 - "$TEST_ROOT/config/herdr/config.toml" <<'PY'
import sys, tomllib
with open(sys.argv[1], "rb") as source:
    config = tomllib.load(source)
assert not any(command.get("command", "").startswith("devcontainer.")
               for command in config.get("keys", {}).get("command", []))
PY
  [ "$status" -eq 0 ]
}

@test "explicit config refresh backs up exact bytes without installing binary" {
  mkdir -p "$TEST_ROOT/config/herdr"
  printf '[theme]\nname = "kanagawa"\n' >"$TEST_ROOT/config/herdr/config.toml"
  cp "$TEST_ROOT/config/herdr/config.toml" "$TEST_ROOT/original"
  source_installer bash -c '
    source "$1/tools/herdr/install.sh"
    install_pinned_binary() { return 99; }
    main --refresh-config
    main --refresh-config
  ' _ "$REPO_ROOT"
  [ "$status" -eq 0 ]
  cmp "$REPO_ROOT/tools/herdr/config.toml.template" "$TEST_ROOT/config/herdr/config.toml"
  local -a backups=("$TEST_ROOT"/config/herdr/config.toml.backup.*)
  [ "${#backups[@]}" -eq 1 ]
  cmp "$TEST_ROOT/original" "${backups[0]}"
  [ "$(stat -c %a "${backups[0]}")" = 600 ]
  [ ! -e "$TEST_ROOT/bin/herdr" ]
}

@test "refresh publication failure preserves original config and backup" {
  mkdir -p "$TEST_ROOT/config/herdr"
  printf 'original\n' >"$TEST_ROOT/config/herdr/config.toml"
  source_installer bash -c '
    source "$1/tools/herdr/install.sh"
    publish_file() { return 77; }
    main --refresh-config
  ' _ "$REPO_ROOT"
  [ "$status" -ne 0 ]
  [ "$(<"$TEST_ROOT/config/herdr/config.toml")" = original ]
  local -a backups=("$TEST_ROOT"/config/herdr/config.toml.backup.*)
  [ "$(<"${backups[0]}")" = original ]
}

@test "refresh backup failure leaves existing config untouched" {
  mkdir -p "$TEST_ROOT/config/herdr"
  printf 'original\n' >"$TEST_ROOT/config/herdr/config.toml"
  source_installer bash -c '
    source "$1/tools/herdr/install.sh"
    mktemp() { case "$*" in *backup*) return 70;; *) command mktemp "$@";; esac; }
    main --refresh-config
  ' _ "$REPO_ROOT"
  [ "$status" -ne 0 ]
  [ "$(<"$TEST_ROOT/config/herdr/config.toml")" = original ]
}

@test "explicit refresh accepts a reviewed machine-local source" {
  printf 'onboarding = false\n' >"$TEST_ROOT/reviewed.toml"
  source_installer HERDR_CONFIG_TEMPLATE="$TEST_ROOT/reviewed.toml" bash -c '
    source "$1/tools/herdr/install.sh"
    main --refresh-config
  ' _ "$REPO_ROOT"
  [ "$status" -eq 0 ]
  cmp "$TEST_ROOT/reviewed.toml" "$TEST_ROOT/config/herdr/config.toml"
}

@test "unknown and combined modes refuse before writing" {
  for args in '--typo' '--check --refresh-config'; do
    source_installer bash -c 'source "$1/tools/herdr/install.sh"; shift; main "$@"' _ "$REPO_ROOT" $args
    [ "$status" -eq 2 ]
    [ ! -e "$TEST_ROOT/config/herdr/config.toml" ]
  done
}

@test "Projects dashboard and its binding are absent" {
  run make -n -C "$REPO_ROOT" herdr-dashboard
  [ "$status" -ne 0 ]
  run python3 - "$REPO_ROOT" <<'PY'
from pathlib import Path
import sys

root = Path(sys.argv[1])
config = (root / 'tools/herdr/config.toml.template').read_text()
assert 'prefix+shift+o' not in config
assert 'herdr-dashboard' not in config
assert 'Projects dashboard' not in (root / 'tools/herdr/README.md').read_text()
assert not (root / 'tools/herdr/dashboard').exists()
for name in ('Makefile', 'tools/herdr/install.sh'):
    assert '--install-dashboard' not in (root / name).read_text(), name
PY
  [ "$status" -eq 0 ]
}

@test "legacy Herdr lane launcher surfaces are absent" {
  run make -n -C "$REPO_ROOT" herdr-lanes
  [ "$status" -ne 0 ]
  run python3 - "$REPO_ROOT" <<'PY'
from pathlib import Path
import sys

root = Path(sys.argv[1])
config = (root / 'tools/herdr/config.toml.template').read_text()
assert 'prefix+shift+l' not in config
assert 'herdr-lane' not in config
assert 'herdr-lanes/dashboard-open.py' not in config
assert 'dashboard-open.py' not in config
for name in ('Makefile', 'tools/herdr/install.sh', 'tools/herdr/README.md'):
    assert 'herdr-lane' not in (root / name).read_text(), name
assert not (root / 'tools/herdr/lanes').exists()
PY
  [ "$status" -eq 0 ]
}

@test "normal convergence removes retired Herdr launcher and dashboard artifacts" {
  mkdir -p "$TEST_ROOT/bin" "$XDG_DATA_HOME/dotfiles/.herdr-lanes-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" \
    "$XDG_DATA_HOME/dotfiles/.herdr-dashboard-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
  printf 'old lane runtime\n' >"$XDG_DATA_HOME/dotfiles/.herdr-lanes-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/lane.py"
  printf 'old dashboard\n' >"$XDG_DATA_HOME/dotfiles/.herdr-dashboard-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb/dashboard.py"
  ln -s "$REPO_ROOT/tools/herdr/lanes/lane.py" "$TEST_ROOT/bin/herdr-lane"
  ln -s "$XDG_DATA_HOME/dotfiles/herdr-lanes/lane.py" "$TEST_ROOT/bin/lane"
  ln -s "$XDG_DATA_HOME/dotfiles/.herdr-lanes-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" \
    "$XDG_DATA_HOME/dotfiles/herdr-lanes"
  ln -s "$XDG_DATA_HOME/dotfiles/.herdr-dashboard-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" \
    "$XDG_DATA_HOME/dotfiles/herdr-dashboard"

  source_installer bash -c '
    source "$1/tools/herdr/install.sh"
    download_verified_artifact() { printf "fake-herdr\n" >"$3"; chmod "$4" "$3"; }
    main
    main
  ' _ "$REPO_ROOT"

  [ "$status" -eq 0 ]
  [ ! -L "$TEST_ROOT/bin/herdr-lane" ]
  [ ! -L "$TEST_ROOT/bin/lane" ]
  [ ! -e "$XDG_DATA_HOME/dotfiles/herdr-lanes" ]
  [ ! -e "$XDG_DATA_HOME/dotfiles/herdr-dashboard" ]
  [ ! -e "$XDG_DATA_HOME/dotfiles/.herdr-lanes-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" ]
  [ ! -e "$XDG_DATA_HOME/dotfiles/.herdr-dashboard-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" ]
  [ "$(printf '%s\n' "$output" | grep -c '^Removed retired Herdr')" -eq 6 ]
}

@test "normal convergence preserves user-owned Herdr launcher and dashboard paths" {
  mkdir -p "$XDG_DATA_HOME/dotfiles/herdr-dashboard" "$TEST_ROOT/foreign"
  printf 'user command\n' >"$TEST_ROOT/bin/herdr-lane"
  printf 'keep\n' >"$XDG_DATA_HOME/dotfiles/herdr-dashboard/sentinel"
  ln -s "$TEST_ROOT/foreign" "$TEST_ROOT/bin/lane"
  ln -s "$TEST_ROOT/foreign" "$XDG_DATA_HOME/dotfiles/herdr-lanes"
  mkdir -p "$XDG_DATA_HOME/dotfiles/.herdr-lanes-not-a-digest"
  printf 'keep\n' >"$XDG_DATA_HOME/dotfiles/.herdr-lanes-not-a-digest/sentinel"

  source_installer bash -c '
    source "$1/tools/herdr/install.sh"
    download_verified_artifact() { printf "fake-herdr\n" >"$3"; chmod "$4" "$3"; }
    main
  ' _ "$REPO_ROOT"

  [ "$status" -eq 0 ]
  [ "$(<"$TEST_ROOT/bin/herdr-lane")" = 'user command' ]
  [ -L "$TEST_ROOT/bin/lane" ]
  [ -L "$XDG_DATA_HOME/dotfiles/herdr-lanes" ]
  [ -f "$XDG_DATA_HOME/dotfiles/herdr-dashboard/sentinel" ]
  [ -f "$XDG_DATA_HOME/dotfiles/.herdr-lanes-not-a-digest/sentinel" ]
  [[ "$output" != *'Removed retired Herdr'* ]]
}

@test "normal convergence removes launcher links classified through another retired link" {
  ln -s "$REPO_ROOT/tools/herdr/lanes/lane.py" "$TEST_ROOT/bin/herdr-lane"
  ln -s herdr-lane "$TEST_ROOT/bin/lane"

  source_installer bash -c '
    source "$1/tools/herdr/install.sh"
    download_verified_artifact() { printf "fake-herdr\n" >"$3"; chmod "$4" "$3"; }
    main
  ' _ "$REPO_ROOT"

  [ "$status" -eq 0 ]
  [ ! -L "$TEST_ROOT/bin/herdr-lane" ]
  [ ! -L "$TEST_ROOT/bin/lane" ]
  [ "$(printf '%s\n' "$output" | grep -c '^Removed retired Herdr')" -eq 2 ]
}

@test "normal convergence preserves launchers through foreign runtime aliases" {
  mkdir -p "$TEST_ROOT/foreign-herdr-runtime" "$XDG_DATA_HOME/dotfiles"
  printf 'foreign command\n' >"$TEST_ROOT/foreign-herdr-runtime/lane.py"
  ln -s "$TEST_ROOT/foreign-herdr-runtime" "$XDG_DATA_HOME/dotfiles/herdr-lanes"
  ln -s "$XDG_DATA_HOME/dotfiles/herdr-lanes/lane.py" "$TEST_ROOT/bin/herdr-lane"
  ln -s "$REPO_ROOT/bin/dot-update" "$TEST_ROOT/bin/lane"

  source_installer bash -c '
    source "$1/tools/herdr/install.sh"
    download_verified_artifact() { printf "fake-herdr\n" >"$3"; chmod "$4" "$3"; }
    main
  ' _ "$REPO_ROOT"

  [ "$status" -eq 0 ]
  [ -L "$TEST_ROOT/bin/herdr-lane" ]
  [ -L "$TEST_ROOT/bin/lane" ]
  [ -L "$XDG_DATA_HOME/dotfiles/herdr-lanes" ]
  [[ "$output" != *'Removed retired Herdr'* ]]
}

@test "normal convergence preserves launchers through dangling foreign runtime aliases" {
  mkdir -p "$XDG_DATA_HOME/dotfiles"
  ln -s "$TEST_ROOT/missing-foreign-runtime" "$XDG_DATA_HOME/dotfiles/herdr-lanes"
  ln -s "$XDG_DATA_HOME/dotfiles/herdr-lanes/lane.py" "$TEST_ROOT/bin/lane"

  source_installer bash -c '
    source "$1/tools/herdr/install.sh"
    download_verified_artifact() { printf "fake-herdr\n" >"$3"; chmod "$4" "$3"; }
    main
  ' _ "$REPO_ROOT"

  [ "$status" -eq 0 ]
  [ -L "$TEST_ROOT/bin/lane" ]
  [ -L "$XDG_DATA_HOME/dotfiles/herdr-lanes" ]
  [[ "$output" != *'Removed retired Herdr'* ]]
}

@test "normal convergence resolves symlink parents before dot-dot traversal" {
  mkdir -p "$TEST_ROOT/source" "$TEST_ROOT/scratch/foreign" "$TEST_ROOT/scratch/tools/herdr/lanes"
  printf 'foreign command\n' >"$TEST_ROOT/scratch/tools/herdr/lanes/lane.py"
  ln -s "$TEST_ROOT/scratch/foreign" "$TEST_ROOT/source/alias"
  ln -s "$TEST_ROOT/source/alias/../tools/herdr/lanes/lane.py" "$TEST_ROOT/bin/lane"

  source_installer bash -c '
    source "$1/tools/herdr/install.sh"
    DOTFILES_ROOT="$TEST_ROOT/source"
    download_verified_artifact() { printf "fake-herdr\n" >"$3"; chmod "$4" "$3"; }
    main
  ' _ "$REPO_ROOT"

  [ "$status" -eq 0 ]
  [ -L "$TEST_ROOT/bin/lane" ]
  [[ "$output" != *'Removed retired Herdr'* ]]
}

@test "normal convergence removes managed data beneath a symlinked data directory" {
  local real_data="$TEST_ROOT/real-data/dotfiles"
  mkdir -p "$real_data/.herdr-lanes-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" "$XDG_DATA_HOME"
  printf 'old lane runtime\n' >"$real_data/.herdr-lanes-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/lane.py"
  ln -s "$real_data/.herdr-lanes-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" \
    "$real_data/herdr-lanes"
  ln -s "$real_data" "$XDG_DATA_HOME/dotfiles"

  source_installer bash -c '
    source "$1/tools/herdr/install.sh"
    download_verified_artifact() { printf "fake-herdr\n" >"$3"; chmod "$4" "$3"; }
    main
  ' _ "$REPO_ROOT"

  [ "$status" -eq 0 ]
  [ -L "$XDG_DATA_HOME/dotfiles" ]
  [ ! -e "$real_data/herdr-lanes" ]
  [ ! -L "$real_data/herdr-lanes" ]
  [ ! -e "$real_data/.herdr-lanes-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" ]
}

@test "normal convergence never invokes Herdr plugin commands" {
  source_installer bash -c '
    source "$1/tools/herdr/install.sh"
    download_verified_artifact() {
      printf "#!/bin/sh\nprintf called >>%s\nexit 0\n" "$TEST_ROOT/plugin-calls" >"$3"
      chmod "$4" "$3"
    }
    main
  ' _ "$REPO_ROOT"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_ROOT/plugin-calls" ]
  [ ! -e "$TEST_ROOT/bin/herdr-lane" ]
  [ ! -e "$XDG_DATA_HOME/dotfiles/herdr-lanes" ]
}

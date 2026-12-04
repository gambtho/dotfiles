#!/usr/bin/env bats

load test_helper

setup() {
  setup_dotfiles_test
}

@test "bootstrap accepts the worker profile non-interactively" {
  run env BOOTSTRAP_SOURCE_ONLY=1 bash -c '
    source "$1/libexec/bootstrap"
    parse_bootstrap_args --non-interactive --profile worker
    printf "%s\n" "$BOOTSTRAP_PROFILE"
  ' _ "$REPO_ROOT"

  [ "$status" -eq 0 ]
  [ "$output" = worker ]
}

@test "macOS package provisioning selects the worker Brewfile by profile" {
  run env INSTALL_SOURCE_ONLY=1 bash -c '
    source "$1/bin/dot-install"
    PROFILE=worker
    brew() { printf "%s\n" "$*"; }
    update_homebrew
  ' _ "$REPO_ROOT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"bundle --file=$REPO_ROOT/platforms/macos/brewfile.worker"* ]]
  [[ "$output" != *"bundle --file=$REPO_ROOT/platforms/macos/brewfile dump"* ]]

  run env INSTALL_SOURCE_ONLY=1 bash -c '
    source "$1/bin/dot-install"
    PROFILE=personal
    brew() { printf "%s\n" "$*"; }
    update_homebrew
  ' _ "$REPO_ROOT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"bundle --file=$REPO_ROOT/platforms/macos/brewfile"* ]]
  [[ "$output" != *brewfile.worker* ]]
}

@test "worker Brewfile is the reviewed Mac baseline" {
  run grep -E '^(brew|cask|vscode|mas) ' "$REPO_ROOT/platforms/macos/brewfile.worker"
  [ "$status" -eq 0 ]
  [ "$output" = $'brew "bash"\nbrew "git"\nbrew "gh"\nbrew "jq"\nbrew "ripgrep"\nbrew "kubernetes-cli"\nbrew "mise"\nbrew "zsh"\ncask "azure-cli"\ncask "docker-desktop"\ncask "google-chrome", args: { appdir: "/Applications" }\ncask "microsoft-edge"' ]

  run grep -Ein 'dropbox|HP Smart|Magnet|Microsoft Remote Desktop|Slack|Todoist|^tap "mas-cli|^brew "mas"' \
    "$REPO_ROOT/platforms/macos/brewfile" "$REPO_ROOT/platforms/macos/brewfile.worker"
  [ "$status" -eq 1 ]
  run grep -En 'visual-studio-code|^vscode |^mas ' "$REPO_ROOT/platforms/macos/brewfile.worker"
  [ "$status" -eq 1 ]
}

@test "worker mise profile installs only its runtimes and diagnostics" {
  printf '#!/bin/sh\nprintf "%%s|%%s\\n" "${MISE_PYTHON_DEFAULT_PACKAGES_FILE:-}" "$*" >"%s/mise-calls"\n' "$TEST_ROOT" >"$STUB_BIN/mise"
  chmod +x "$STUB_BIN/mise"

  run env DOTFILES_PROFILE=worker bash "$REPO_ROOT/languages/mise/install.sh"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_ROOT/mise-calls")" = "$REPO_ROOT/languages/python/worker-python-packages|install --yes node python git-lfs ruff ty npm:@biomejs/biome npm:bash-language-server npm:yaml-language-server" ]
  [ "$(cat "$REPO_ROOT/languages/python/worker-python-packages")" = jsonschema ]
}

@test "worker setup skips fonts, Neovim, and standalone Copilot" {
  run env INSTALL_SOURCE_ONLY=1 bash -c '
    source "$1/bin/dot-install"
    PROFILE=worker
    run_phase() { printf "%s\n" "$*"; }
    setup_ai
  ' _ "$REPO_ROOT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"ai-pi"* ]]
  [[ "$output" == *"ai-claude"* ]]
  [[ "$output" != *"ai-copilot"* ]]

  printf 'worker\n' >"$HOME/.dotfiles-profile"
  run env INSTALL_SOURCE_ONLY=1 HOME="$HOME" bash -c '
    source "$1/bin/dot-install"
    detect_os() { OS=macOS; }
    prepend_managed_tool_path() { :; }
    run_phase() { printf "%s\n" "$*"; }
    finish_phases() { :; }
    suggest_lane_worker() { :; }
    main
  ' _ "$REPO_ROOT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"required runtimes"* ]]
  [[ "$output" == *"required rex"* ]]
  [[ "$output" != *"neovim"* ]]
  [[ "$output" != *"fonts"* ]]
  [[ "$output" != *"ai-copilot"* ]]
}

@test "macOS defaults are exposed only as an explicit target" {
  run make -C "$REPO_ROOT" -n macos-defaults
  [ "$status" -eq 0 ]
  [[ "$output" == *"bash platforms/macos/set-defaults.sh"* ]]
  run grep -R -n 'set-defaults\.sh' "$REPO_ROOT/bin" "$REPO_ROOT/libexec"
  [ "$status" -eq 1 ]
}

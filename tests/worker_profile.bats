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

git_setup_fixture() {
  unset GIT_CONFIG GIT_CONFIG_GLOBAL GIT_CONFIG_SYSTEM GIT_CONFIG_COUNT \
    GIT_CONFIG_PARAMETERS GIT_DIR GIT_COMMON_DIR GIT_WORK_TREE
  export GIT_CONFIG_NOSYSTEM=1
  git init -q "$TEST_ROOT/project"
  git -C "$TEST_ROOT/project" remote add origin https://github.com/example/project.git
}

assert_no_github_helpers() {
  run git config --global --get-regexp '^credential\..*\.helper$'
  [ "$status" -eq 1 ]
  run git -C "$TEST_ROOT/project" config --get-regexp '^credential\..*\.helper$'
  [ "$status" -eq 1 ]
}

@test "bootstrap omits GitHub helpers on a fresh controller-forge worker" {
  git_setup_fixture
  touch "$HOME/.dotfiles-controller-forge"
  run env BOOTSTRAP_SOURCE_ONLY=1 bash -c '
    source "$1/libexec/bootstrap"
    DOTFILES_ROOT=$1
    NON_INTERACTIVE=true
    install_dotfiles
  ' _ "$REPO_ROOT"
  [ "$status" -eq 0 ]
  [ ! -L "$HOME/.gitconfig.github-credentials" ]
  [ "$(git -C "$TEST_ROOT/project" config --get core.hooksPath)" = '~/.git-hooks' ]
  assert_no_github_helpers
}

@test "dot-install keeps owner GitHub and gist helpers and drops them when switching modes" {
  git_setup_fixture
  ln -s "$REPO_ROOT/core/git/gitconfig.symlink" "$HOME/.gitconfig"
  run_git_phase() {
    env INSTALL_SOURCE_ONLY=1 bash -c '
      source "$1/bin/dot-install"
      # Skip the git package installer, not Git config convergence.
      bash() { [[ "$1" == "$DOTFILES_ROOT/core/git/install.sh" ]]; }
      setup_git
    ' _ "$REPO_ROOT"
  }

  run run_git_phase
  [ "$status" -eq 0 ]
  local host
  for host in github.com gist.github.com; do
    run git -C "$TEST_ROOT/project" config --get-all "credential.https://$host.helper"
    [ "$status" -eq 0 ]
    [ "$output" = $'\n!gh auth git-credential' ]
  done

  printf '[alias]\n  st = status\n' >"$HOME/.gitconfig.local"
  touch "$HOME/.dotfiles-controller-forge"
  run run_git_phase
  [ "$status" -eq 0 ]
  [ ! -L "$HOME/.gitconfig.github-credentials" ]
  assert_no_github_helpers
  [ "$(git -C "$TEST_ROOT/project" config --get alias.st)" = status ]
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

@test "macOS package provisioning warns instead of failing when brew cleanup fails" {
  run env INSTALL_SOURCE_ONLY=1 bash -c '
    source "$1/bin/dot-install"
    PROFILE=personal
    brew() {
      printf "%s NO_INSTALL_CLEANUP=%s\n" "$*" "${HOMEBREW_NO_INSTALL_CLEANUP:-}"
      [[ "$1" != cleanup ]]
    }
    update_homebrew
  ' _ "$REPO_ROOT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"upgrade NO_INSTALL_CLEANUP=1"* ]]
  [[ "$output" == *"bundle --file=$REPO_ROOT/platforms/macos/brewfile NO_INSTALL_CLEANUP=1"* ]]
  [[ "$output" == *"brew cleanup failed; packages are installed"* ]]
  [[ "$output" == *"bundle dump"* ]]
}

@test "worker Brewfile is the reviewed Mac baseline" {
  run grep -E '^(brew|cask|vscode|mas) ' "$REPO_ROOT/platforms/macos/brewfile.worker"
  [ "$status" -eq 0 ]
  [ "$output" = $'brew "bash"\nbrew "fish"\nbrew "git"\nbrew "gh"\nbrew "jq"\nbrew "ripgrep"\nbrew "kubernetes-cli"\nbrew "mise"\ncask "azure-cli"\ncask "docker-desktop"\ncask "google-chrome", args: { appdir: "/Applications" }\ncask "microsoft-edge"' ]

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
  run env INSTALL_SOURCE_ONLY=1 DOTFILES_PROFILE=personal bash -c '
    source "$1/bin/dot-install"
    PROFILE=worker
    run_phase() { printf "%s DOTFILES_PROFILE=%s\n" "$*" "${DOTFILES_PROFILE:-}"; }
    setup_ai
  ' _ "$REPO_ROOT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"ai-pi"* ]]
  [[ "$output" == *"ai-claude"* ]]
  [[ "$output" == *"ai-agy"*"DOTFILES_PROFILE=worker"* ]]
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

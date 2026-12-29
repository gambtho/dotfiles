#!/usr/bin/env bats

load test_helper

setup() {
  setup_dotfiles_test
  source "$REPO_ROOT/libexec/common.sh"
  source "$REPO_ROOT/config/versions.env"
}

run_installer() {
  local fixture="$TEST_ROOT/entrypoint"
  mkdir -p "$fixture/bin" "$fixture/libexec"
  cp "$REPO_ROOT/bin/dot-install" "$fixture/bin/dot-install"
  mkdir -p "$fixture/libexec/lib"
  cp "$REPO_ROOT/libexec/lib/wsl-packages.sh" "$REPO_ROOT/libexec/lib/tool-path.sh" "$REPO_ROOT/libexec/lib/app-groups.sh" "$fixture/libexec/lib/"
  # Execute the real entrypoint, but stop at its first provisioning boundary.
  # Even dropping "$@" at that entrypoint must fail safely, not configure a host.
  cat >"$fixture/libexec/common.sh" <<'SCRIPT'
log_info() { :; }
detect_os() { printf 'PROVISIONING_STARTED\n'; exit 97; }
SCRIPT
  run bash "$fixture/bin/dot-install" "$@"
}

@test "installer rejects utility flags and unexpected arguments before provisioning" {
  local argument
  for argument in -d -m --check --unknown -- "" destination; do
    run_installer "$argument"
    [ "$status" -eq 2 ]
    [[ "$output" == *"Usage:"* ]]
    [[ "$output" != *"PROVISIONING_STARTED"* ]]
  done
  run_installer -m 0755 source destination
  [ "$status" -eq 2 ]
  [[ "$output" != *"PROVISIONING_STARTED"* ]]
}

@test "installer help never starts provisioning" {
  local argument
  for argument in --help -h; do
    run_installer "$argument"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Usage:"* ]]
    [[ "$output" != *"PROVISIONING_STARTED"* ]]
  done
}

@test "installer help rejects additional arguments rather than ignoring them" {
  run_installer --help destination
  [ "$status" -eq 2 ]
  [[ "$output" != *"PROVISIONING_STARTED"* ]]
}

@test "installer with no arguments still reaches provisioning" {
  run_installer
  [ "$status" -eq 97 ]
  [[ "$output" == *"PROVISIONING_STARTED"* ]]
}

@test "installer validates arguments without reading the selected profile" {
  printf 'personal\n' >"$HOME/.dotfiles-profile"
  stub_command tr 'printf "PROFILE_READ_FAILED\n" >&2; exit 95'

  run_installer --help
  [ "$status" -eq 0 ]
  [[ "$output" != *"PROFILE_READ_FAILED"* ]]
  run_installer --unknown
  [ "$status" -eq 2 ]
  [[ "$output" != *"PROFILE_READ_FAILED"* ]]

  run_installer
  [ "$status" -eq 95 ]
  [[ "$output" == *"PROFILE_READ_FAILED"* ]]
  [[ "$output" != *"PROVISIONING_STARTED"* ]]
}

# An upstream with dot-update and a dot-install that prints its version, and a
# checkout one commit behind it.
make_update_fixture() {
  export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
  UPSTREAM="$TEST_ROOT/upstream"
  CHECKOUT="$TEST_ROOT/checkout"
  mkdir -p "$UPSTREAM/bin" "$UPSTREAM/libexec/lib" "$UPSTREAM/core/shell"
  cp "$REPO_ROOT/core/shell/"{zprofile,bash_profile}.symlink "$UPSTREAM/core/shell/"
  git -C "$UPSTREAM" init -q -b main
  cp "$REPO_ROOT/bin/dot-update" "$UPSTREAM/bin/dot-update"
  cp "$REPO_ROOT/libexec/lib/tool-path.sh" "$UPSTREAM/libexec/lib/tool-path.sh"
  cp "$REPO_ROOT"/libexec/{check-zsh-login,fast-forward} "$UPSTREAM/libexec/"
  write_fixture_installer old
  git -C "$UPSTREAM" add bin libexec core/shell
  git -C "$UPSTREAM" commit -qm old
  git clone -q "$UPSTREAM" "$CHECKOUT"
  write_fixture_installer new
  git -C "$UPSTREAM" commit -qam new
}

write_fixture_installer() {
  printf '#!/usr/bin/env bash\nprintf "%s:<%%s>\\n" "$@"\nexit 37\n' "$1" >"$UPSTREAM/bin/dot-install"
  chmod +x "$UPSTREAM/bin/dot-install"
}

@test "dot-update pulls first, then runs the pulled installer with exact arguments and its exit status" {
  make_update_fixture

  run bash "$CHECKOUT/bin/dot-update" --help "two words" "" -- -m

  [ "$status" -eq 37 ]
  [[ "$output" == *$'new:<--help>\nnew:<two words>\nnew:<>\nnew:<-->\nnew:<-m>' ]]
  [ "$(git -C "$CHECKOUT" rev-parse HEAD)" = "$(git -C "$UPSTREAM" rev-parse HEAD)" ]
}

@test "dot-update --help prints usage without pulling or installing" {
  make_update_fixture
  local before flag
  before=$(git -C "$CHECKOUT" rev-parse HEAD)
  for flag in --help -h; do
    run bash "$CHECKOUT/bin/dot-update" "$flag"
    [ "$status" -eq 0 ]
    [[ "$output" == "Usage: dot-update"* ]]
  done
  [ "$(git -C "$CHECKOUT" rev-parse HEAD)" = "$before" ]
}

@test "dot-update stops before pulling or installing on a dirty tree or another branch" {
  make_update_fixture
  local before
  before=$(git -C "$CHECKOUT" rev-parse HEAD)

  printf 'local edit\n' >>"$CHECKOUT/bin/dot-install"
  run bash "$CHECKOUT/bin/dot-update"
  [ "$status" -eq 1 ]
  [[ "$output" == *"uncommitted changes"* ]]
  [[ "$output" != *"old:"* ]]
  git -C "$CHECKOUT" checkout -q -- bin/dot-install

  git -C "$CHECKOUT" checkout -q -b topic
  run bash "$CHECKOUT/bin/dot-update"
  [ "$status" -eq 1 ]
  [[ "$output" == *"on topic, not main"* ]]
  [[ "$output" != *"old:"* ]]

  git -C "$CHECKOUT" checkout -q --detach main
  run bash "$CHECKOUT/bin/dot-update"
  [ "$status" -eq 1 ]
  [[ "$output" == *"detached HEAD"* ]]
  [ "$(git -C "$CHECKOUT" rev-parse HEAD)" = "$before" ]
}

@test "dot-update tells where to move profile edits and leaves them in place on a non-overlapping update" {
  make_update_fixture
  local profile
  for profile in zprofile bash_profile; do
    ln -s "$CHECKOUT/core/shell/$profile.symlink" "$HOME/.$profile"
    printf 'export APP_PATH=app\n' >>"$HOME/.$profile"
  done

  run bash "$CHECKOUT/bin/dot-update" marker
  [ "$status" -eq 37 ]
  [[ "$output" == *'new:<marker>'* ]]
  [ "$(git -C "$CHECKOUT" rev-parse HEAD)" = "$(git -C "$UPSTREAM" rev-parse HEAD)" ]
  for profile in zprofile bash_profile; do
    [[ "$output" == *"Move your local lines from ~/.$profile to ~/.$profile.local"* ]]
    grep -qx 'export APP_PATH=app' "$HOME/.$profile"
    [ ! -e "$HOME/.$profile.local" ]
  done
}

@test "dot-update refuses to pull over an overlapping profile edit or with a staged profile" {
  make_update_fixture
  local profile=core/shell/zprofile.symlink before
  before=$(git -C "$CHECKOUT" rev-parse HEAD)
  printf '# upstream edit\n' >>"$UPSTREAM/$profile"
  git -C "$UPSTREAM" commit -qam profile
  printf '# local edit\n' >>"$CHECKOUT/$profile"
  git -C "$CHECKOUT" config merge.autostash true
  git -C "$CHECKOUT" config pull.autostash true

  run bash "$CHECKOUT/bin/dot-update" marker
  [ "$status" -ne 0 ]
  [[ "$output" == *'Move your local lines from ~/.zprofile to ~/.zprofile.local'* ]]
  [[ "$output" == *'would be overwritten'* ]]
  [[ "$output" != *'old:<marker>'* && "$output" != *'new:<marker>'* ]]
  [ "$(git -C "$CHECKOUT" rev-parse HEAD)" = "$before" ]
  grep -qx '# local edit' "$CHECKOUT/$profile"

  git -C "$CHECKOUT" add "$profile"
  run bash "$CHECKOUT/bin/dot-update" marker
  [ "$status" -eq 1 ]
  [[ "$output" == *'Move your local lines from ~/.zprofile to ~/.zprofile.local'* ]]
  [[ "$output" == *'uncommitted changes'* ]]
  [[ "$output" != *'old:<marker>'* && "$output" != *'new:<marker>'* ]]
  [ "$(git -C "$CHECKOUT" rev-parse HEAD)" = "$before" ]
  [ "$(git -C "$CHECKOUT" diff --cached --name-only)" = "$profile" ]

  tail -n 1 "$CHECKOUT/$profile" >"$HOME/.zprofile.local"
  git -C "$CHECKOUT" restore --source=HEAD --staged --worktree -- "$profile"
  run bash "$CHECKOUT/bin/dot-update" marker
  [ "$status" -eq 37 ]
  [[ "$output" == *'new:<marker>'* ]]
  grep -qx '# local edit' "$HOME/.zprofile.local"
  grep -qx '# upstream edit' "$CHECKOUT/$profile"
}

@test "a zsh login gets every update except the one that removes the zsh configuration" {
  make_update_fixture
  printf 'zsh\n' >"$UPSTREAM/core/shell/zshrc.symlink"
  git -C "$UPSTREAM" add core/shell
  git -C "$UPSTREAM" commit -qm zsh
  git -C "$CHECKOUT" pull -q --ff-only
  printf '# newer\n' >>"$UPSTREAM/core/shell/zshrc.symlink"
  git -C "$UPSTREAM" commit -qam "ordinary update"
  stub_command uname 'echo Linux'
  stub_command getent 'echo "tester:x:1:1::/home/tester:${LOGIN_SHELL:?}"'

  LOGIN_SHELL=/usr/bin/zsh run bash "$CHECKOUT/bin/dot-update"
  [ "$status" -eq 37 ]

  git -C "$UPSTREAM" rm -q core/shell/zshrc.symlink
  git -C "$UPSTREAM" commit -qm "remove zsh"
  local before
  before=$(git -C "$CHECKOUT" rev-parse HEAD)
  LOGIN_SHELL=/usr/bin/zsh run bash "$CHECKOUT/bin/dot-update"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Nothing changed."* && "$output" == *"make -C \"$CHECKOUT\" fish-shell"* ]]
  [[ "$output" == *"$CHECKOUT/work/*.local.zsh"* ]]
  [ "$(git -C "$CHECKOUT" rev-parse HEAD)" = "$before" ]
  [ -e "$CHECKOUT/core/shell/zshrc.symlink" ]

  # macOS keeps the login shell in its own directory service.
  stub_command uname 'echo Darwin'
  stub_command dscl 'echo "UserShell: ${LOGIN_SHELL:?}"'
  LOGIN_SHELL=/bin/zsh run bash "$CHECKOUT/bin/dot-update"
  [ "$status" -eq 1 ]
  [ "$(git -C "$CHECKOUT" rev-parse HEAD)" = "$before" ]

  LOGIN_SHELL=/opt/homebrew/bin/fish run bash "$CHECKOUT/bin/dot-update"
  [ "$status" -eq 37 ]
  [ ! -e "$CHECKOUT/core/shell/zshrc.symlink" ]
}

@test "an update stops at the commit it checked when the zsh removal lands right after" {
  make_update_fixture
  printf 'zsh\n' >"$UPSTREAM/core/shell/zshrc.symlink"
  git -C "$UPSTREAM" add core/shell
  git -C "$UPSTREAM" commit -qm zsh
  git -C "$CHECKOUT" pull -q --ff-only
  printf '# newer\n' >>"$UPSTREAM/core/shell/zshrc.symlink"
  git -C "$UPSTREAM" commit -qam "ordinary update"
  local checked real_git
  checked=$(git -C "$UPSTREAM" rev-parse HEAD)
  stub_command uname 'echo Linux'
  stub_command getent 'echo "tester:x:1:1::/home/tester:/usr/bin/zsh"'
  # Push the removal as soon as the first fetch is done.
  real_git=$(command -v git)
  stub_command git "
    '$real_git' \"\$@\" || exit
    if [[ \" \$* \" == *' fetch '* && -e '$UPSTREAM/core/shell/zshrc.symlink' ]]; then
      '$real_git' -C '$UPSTREAM' rm -q core/shell/zshrc.symlink
      '$real_git' -C '$UPSTREAM' commit -qm 'remove zsh'
    fi
  "

  run bash "$CHECKOUT/bin/dot-update"
  [ "$status" -eq 37 ]
  [ ! -e "$UPSTREAM/core/shell/zshrc.symlink" ]
  [ "$("$real_git" -C "$CHECKOUT" rev-parse HEAD)" = "$checked" ]
  [ -e "$CHECKOUT/core/shell/zshrc.symlink" ]

  run bash "$CHECKOUT/bin/dot-update"
  [ "$status" -eq 1 ]
  [[ "$output" == *"you still log in with zsh"* ]]
  [ "$("$real_git" -C "$CHECKOUT" rev-parse HEAD)" = "$checked" ]
}

@test "make skills-update uses the same checked fast-forward" {
  run make -n -C "$REPO_ROOT" skills-update
  [ "$status" -eq 0 ]
  [[ "$output" == *"libexec/fast-forward"* && "$output" != *"git pull"* ]]
}

# The bad order seen over plain SSH: the pull removes the files old Claude skill
# links point at, then the installer cannot find claude to replace them.
@test "with a bare environment, dot-update refuses to pull while a set-up Claude Code is missing" {
  if [[ -x /usr/bin/claude || -x /bin/claude ]]; then
    skip "this host has a system claude"
  fi
  make_update_fixture
  mkdir -p "$UPSTREAM/skills/pr-closeout"
  git -C "$CHECKOUT" pull -q --ff-only
  printf 'x\n' >"$UPSTREAM/skills/pr-closeout/SKILL.md"
  git -C "$UPSTREAM" add skills
  git -C "$UPSTREAM" commit -qm "add skill"
  git -C "$CHECKOUT" pull -q --ff-only
  git -C "$UPSTREAM" rm -rq skills
  git -C "$UPSTREAM" commit -qm "move skills out"
  mkdir -p "$HOME/.claude/skills"
  ln -s "$CHECKOUT/skills/pr-closeout" "$HOME/.claude/skills/pr-closeout"
  local before
  before=$(git -C "$CHECKOUT" rev-parse HEAD)

  run env -i HOME="$HOME" PATH=/usr/bin:/bin bash "$CHECKOUT/bin/dot-update"

  [ "$status" -eq 1 ]
  [[ "$output" == *"ERROR: Claude Code is set up here"* ]]
  [[ "$output" == *"Fix: "* && "$output" == *"Nothing changed."* ]]
  [ "$(git -C "$CHECKOUT" rev-parse HEAD)" = "$before" ]
  [ -e "$HOME/.claude/skills/pr-closeout/SKILL.md" ]

  # Claude Code in ~/.local/bin is found without a login shell.
  mkdir -p "$HOME/.local/bin"
  printf '#!/bin/sh\nexit 0\n' >"$HOME/.local/bin/claude"
  chmod +x "$HOME/.local/bin/claude"
  run env -i HOME="$HOME" PATH=/usr/bin:/bin bash "$CHECKOUT/bin/dot-update"

  [ "$status" -eq 37 ]
  [[ "$output" == *"new:"* || "$output" == *"new"* ]]
  [ "$(git -C "$CHECKOUT" rev-parse HEAD)" = "$(git -C "$UPSTREAM" rev-parse HEAD)" ]
}

@test "with a bare environment, dot-update refuses to pull while a set-up Pi has no node" {
  if [[ -x /usr/bin/node || -x /bin/node ]]; then
    skip "this host has a system node"
  fi
  make_update_fixture
  mkdir -p "$HOME/.pi/agent"
  printf '{}\n' >"$HOME/.pi/agent/settings.json"
  local before
  before=$(git -C "$CHECKOUT" rev-parse HEAD)

  run env -i HOME="$HOME" PATH=/usr/bin:/bin bash "$CHECKOUT/bin/dot-update"

  [ "$status" -eq 1 ]
  [[ "$output" == *"no working node was found"* && "$output" == *"mise install node"* ]]
  [ "$(git -C "$CHECKOUT" rev-parse HEAD)" = "$before" ]

  # A shim that cannot run node does not count.
  mkdir -p "$HOME/.local/share/mise/shims"
  printf '#!/bin/sh\nexit 1\n' >"$HOME/.local/share/mise/shims/node"
  chmod +x "$HOME/.local/share/mise/shims/node"
  run env -i HOME="$HOME" PATH=/usr/bin:/bin bash "$CHECKOUT/bin/dot-update"
  [ "$status" -eq 1 ]
  [ "$(git -C "$CHECKOUT" rev-parse HEAD)" = "$before" ]

  # A node behind mise's shims is found without a login shell.
  mkdir -p "$HOME/.local/share/mise/shims"
  printf '#!/bin/sh\nexit 0\n' >"$HOME/.local/share/mise/shims/node"
  chmod +x "$HOME/.local/share/mise/shims/node"
  run env -i HOME="$HOME" PATH=/usr/bin:/bin bash "$CHECKOUT/bin/dot-update"

  [ "$status" -eq 37 ]
  [ "$(git -C "$CHECKOUT" rev-parse HEAD)" = "$(git -C "$UPSTREAM" rev-parse HEAD)" ]
}

@test "the managed tool directories are prepended only when they exist, once, Pi first" {
  mkdir -p "$HOME/.local/bin" "$HOME/.pi/agent/bin"
  run env -i HOME="$HOME" PATH=/usr/bin:/bin bash -c '
    source "$1/libexec/lib/tool-path.sh"
    prepend_managed_tool_path
    prepend_managed_tool_path
    printf "%s\n" "$PATH"
  ' _ "$REPO_ROOT"
  [ "$status" -eq 0 ]
  [ "$output" = "$HOME/.pi/agent/bin:$HOME/.local/bin:/usr/bin:/bin" ]
}

@test "an added tool directory does not move ahead of the gh identity shim" {
  mkdir -p "$HOME/.local/bin" "$HOME/.pi/agent/bin" "$HOME/.dotfiles/bin"
  run env -i HOME="$HOME" PATH="/usr/local/bin:$HOME/.dotfiles/bin:/usr/bin:/bin" bash -c '
    source "$1/libexec/lib/tool-path.sh"
    prepend_managed_tool_path
    first=$PATH
    prepend_managed_tool_path
    [[ "$PATH" == "$first" ]] || echo "SECOND CALL CHANGED PATH: $PATH"
    printf "%s\n" "$PATH"
  ' _ "$REPO_ROOT"
  [ "$status" -eq 0 ]
  [ "$output" = "$HOME/.pi/agent/bin:$HOME/.dotfiles/bin:$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin" ]
}

@test "dot-update refuses a pull that is not a fast-forward" {
  make_update_fixture
  git -C "$CHECKOUT" commit -q --allow-empty -m local

  run bash "$CHECKOUT/bin/dot-update"

  [ "$status" -ne 0 ]
  [[ "$output" != *"old:"* && "$output" != *"new:"* ]]
}

@test "the shared installer ensures knowledge after runtimes before AI on every run" {
  INSTALL_SOURCE_ONLY=1 run bash -c '
    source "$1/bin/dot-install"
    detect_os() { OS=macOS; }
    install_platform_packages() { :; }
    install_managed_tools() { :; }
    setup_shell() { :; }
    setup_git() { printf "GIT_READY\n"; }
    install_languages() { printf "RUNTIMES_READY\n"; }
    setup_neovim() { :; }
    setup_fonts() { :; }
    setup_work() { :; }
    setup_ai() { printf "AI_STARTED\n"; }
    bash() {
      if [[ "$*" == "$DOTFILES_ROOT/libexec/agent-knowledge ensure" ]]; then
        printf "KNOWLEDGE_ENSURE\n"
        return 5
      fi
      return 0
    }
    main
    main
  ' _ "$REPO_ROOT"
  [ "$status" -eq 0 ]
  [[ "$output" == *GIT_READY*RUNTIMES_READY*KNOWLEDGE_ENSURE*AI_STARTED* ]]
  [ "$(printf '%s\n' "$output" | grep -c '^KNOWLEDGE_ENSURE$')" -eq 2 ]
  [[ "$output" == *'WARNING: agent-knowledge'* ]]
  [[ "$output" != *'FAILED:'* ]]
}

@test "knowledge Make targets select explicit actions and propagate attention status" {
  local fixture="$TEST_ROOT/knowledge-make" target action
  mkdir -p "$fixture/libexec"
  cp "$REPO_ROOT/Makefile" "$fixture/Makefile"
  printf '#!/bin/sh\nprintf "ACTION=%%s\\n" "$1"\nexit 5\n' >"$fixture/libexec/agent-knowledge"
  for action in ensure check adopt sync; do
    target="agent-knowledge-$action"
    [[ "$action" != ensure ]] || target=agent-knowledge
    run make --no-print-directory -C "$fixture" "$target"
    [ "$status" -ne 0 ]
    printf '%s\n' "$output" | grep -Fxq -- "ACTION=$action"
  done
}

@test "fresh install phase preview has no Herdr or Heeler steps on any profile" {
  local os profile
  for os in WSL Ubuntu macOS; do
    for profile in personal work server worker; do
      printf '%s\n' "$profile" >"$HOME/.dotfiles-profile"
      INSTALL_SOURCE_ONLY=1 run bash -c '
        source "$1/bin/dot-install"
        run_phase() { printf "phase %s: %s\n" "$2" "${*:3}"; }
        setup_ai() { printf "phase ai\n"; }
        suggest_lane_worker() { :; }
        preview_os="$2"
        detect_os() { OS="$preview_os"; }
        main
      ' _ "$REPO_ROOT" "$os"
      [ "$status" -eq 0 ]
      [[ "$output" == *"phase packages:"*"phase tools:"*"phase ai"*"Install complete."* ]]
      if [[ "$os" == Ubuntu && ("$profile" == server || "$profile" == worker) ]]; then
        [[ "$output" == *'phase server-logs: setup_server_logs'* ]]
      else
        [[ "$output" != *'phase server-logs:'* ]]
      fi
      [[ "${output,,}" != *herdr* && "${output,,}" != *heeler* ]]
      [ ! -e "$HOME/.local/bin/herdr" ]
    done
  done
}

# The last thing dot-install prints on a machine with lanes is how to get the
# review CLIs lanes call, when lanes cannot find them. It never runs it.
run_install_main_for_lane_worker() {
  INSTALL_SOURCE_ONLY=1 run bash -c '
    source "$1/bin/dot-install"
    detect_os() { OS=Ubuntu; }
    install_platform_packages() { :; }
    install_managed_tools() { :; }
    check_unsaved_apt_packages() { :; }
    setup_flatpak() { :; }
    setup_shell() { :; }
    setup_git() { :; }
    install_languages() { :; }
    setup_neovim() { :; }
    setup_fonts() { :; }
    setup_work() { :; }
    setup_agent_knowledge() { :; }
    setup_ai() { :; }
    bash() {
      [[ "$*" != *lane-worker* ]] || printf "LANE_WORKER_RAN\n"
      return 0
    }
    main
  ' _ "$REPO_ROOT"
}

@test "dot-install ends by naming make lane-worker when lanes cannot find the review CLIs" {
  local system="$TEST_ROOT/lane-system-bin"
  mkdir -p "$system"
  export LANE_WORKER_SYSTEM_PATH="$system"

  # No lanes: nothing is said.
  run_install_main_for_lane_worker
  [ "$status" -eq 0 ]
  [[ "$output" != *lane-worker* ]]

  # Lanes, and codex only on the interactive PATH, as mise or npm would put it.
  stub_command lane 'exit 0'
  stub_command codex 'exit 0'
  run_install_main_for_lane_worker
  [ "$status" -eq 0 ]
  [[ "$output" == *"Install complete."*"lanes cannot find: codex coderabbit."*"make -C \"$REPO_ROOT\" lane-worker"* ]]
  [[ "$output" != *LANE_WORKER_RAN* ]]

  # Both where lanes look: nothing more to say.
  printf '#!/bin/sh\n' >"$system/codex"
  mkdir -p "$HOME/.local/bin"
  printf '#!/bin/sh\n' >"$HOME/.local/bin/coderabbit"
  chmod +x "$system/codex" "$HOME/.local/bin/coderabbit"
  run_install_main_for_lane_worker
  [ "$status" -eq 0 ]
  [[ "$output" == *"Install complete."* ]]
  [[ "$output" != *lane-worker* ]]
}

@test "Linux managed tools provision pinned yq despite an incompatible namesake" {
  local os
  for os in Ubuntu WSL; do
    run env INSTALL_SOURCE_ONLY=1 bash -c '
      source "$1/bin/dot-install"
      OS="$2"
      yq() { printf "incompatible yq\n"; }
      download_verified_artifact() { printf "%s\n" "#!/bin/sh" "echo managed yq" >"$3"; chmod "$4" "$3"; }
      install_pinned_archive_binary() { mkdir -p "${4%/*}"; printf "%s\n" "$1 $2" >"$4"; }
      install_managed_tools
      test -x "$HOME/.local/bin/yq"
      "$HOME/.local/bin/yq"
      grep -q "^fish https://github.com/fish-shell/" "$HOME/.local/bin/fish"
      grep -q "^starship https://github.com/starship/" "$HOME/.local/bin/starship"
      rm "$HOME/.local/bin/fish" "$HOME/.local/bin/starship"
    ' _ "$REPO_ROOT" "$os"

    [ "$status" -eq 0 ]
    [ "$output" = 'managed yq' ]
  done
}

@test "macOS managed tools leave yq provisioning to Homebrew" {
  run env INSTALL_SOURCE_ONLY=1 bash -c '
    source "$1/bin/dot-install"
    OS=macOS
    install_pinned_yq() { printf "Linux artifact requested\n"; return 91; }
    install_pinned_fish() { return 92; }
    install_pinned_starship() { return 93; }
    install_managed_tools
  ' _ "$REPO_ROOT"

  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "managed yq installation failure makes the full installer fail" {
  run env INSTALL_SOURCE_ONLY=1 bash -c '
    source "$1/bin/dot-install"
    detect_os() { OS=WSL; }
    install_platform_packages() { return 0; }
    check_unsaved_apt_packages() { return 0; }
    install_pinned_yq() { return 37; }
    setup_shell() { return 0; }
    setup_git() { return 0; }
    install_languages() { return 0; }
    setup_neovim() { return 0; }
    setup_fonts() { return 0; }
    setup_work() { return 0; }
    setup_ai() { return 0; }
    bash() { return 0; }
    main
  ' _ "$REPO_ROOT"

  [ "$status" -ne 0 ]
  [[ "$output" == *'FAILED: tools'* ]]
}

@test "CI provisions pinned yq before checks and publishes its executable path" {
  local fixture="$TEST_ROOT/ci-yq" payload="$TEST_ROOT/yq-payload" steps="$TEST_ROOT/ci-steps.json"
  mkdir -p "$fixture/libexec/lib" "$fixture/config" "$TEST_ROOT/runner"
  cp "$REPO_ROOT/libexec/lib/artifacts.sh" "$fixture/libexec/lib/artifacts.sh"
  printf '#!/usr/bin/env bash\nprintf "managed CI yq\\n"\n' >"$payload"
  local digest
  digest=$(sha256_file "$payload")
  printf 'YQ_RELEASE_BASE=https://example.test/yq\nYQ_LINUX_AMD64_SHA256=%s\nYQ_LINUX_ARM64_SHA256=%s\n' "$digest" "$digest" >"$fixture/config/versions.env"
  : >"$TEST_ROOT/github-path"
  stub_command curl '
    while (($#)); do
      if [[ "$1" == --output ]]; then cp "$YQ_TEST_PAYLOAD" "$2"; exit; fi
      shift
    done
    exit 1'
  yq -o=json '.' "$REPO_ROOT/.github/workflows/check.yml" >"$steps"
  local install_index check_index script
  install_index=$(jq -r '.jobs.checks.steps | to_entries[] | select(.value.name == "Install pinned yq") | .key' "$steps")
  check_index=$(jq -r '.jobs.checks.steps | to_entries[] | select(.value.name == "Run checks") | .key' "$steps")
  [ -n "$install_index" ]
  [ "$install_index" -lt "$check_index" ]
  script=$(jq -r '.jobs.checks.steps[] | select(.name == "Install pinned yq") | .run' "$steps")

  run env PATH="$PATH" RUNNER_TEMP="$TEST_ROOT/runner" GITHUB_PATH="$TEST_ROOT/github-path" YQ_TEST_PAYLOAD="$payload" \
    bash -c 'cd "$1"; bash -c "$2"' _ "$fixture" "$script"

  [ "$status" -eq 0 ]
  local tool_dir
  tool_dir=$(cat "$TEST_ROOT/github-path")
  [ "$tool_dir" = "$TEST_ROOT/runner/dotfiles-tools" ]
  run "$tool_dir/yq"
  [ "$status" -eq 0 ]
  [ "$output" = 'managed CI yq' ]
}

@test "required phase failure makes summary fail" {
  run bash -c 'source "$1/libexec/common.sh"; run_phase required packages false; finish_phases' _ "$REPO_ROOT"
  [ "$status" -ne 0 ]
  [[ "$output" == *"FAILED: packages"* ]]
}

@test "optional phase failure is reported without failing install" {
  run bash -c 'source "$1/libexec/common.sh"; run_phase optional fonts false; finish_phases' _ "$REPO_ROOT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"WARNING: fonts"* ]]
}

@test "make ai runs every AI installer and propagates failures" {
  local fixture="$TEST_ROOT/make-ai"
  mkdir -p "$fixture/ai/pi" "$fixture/ai/claude" "$fixture/ai/agy" "$fixture/ai/copilot"
  cp "$REPO_ROOT/Makefile" "$fixture/Makefile"
  printf '#!/usr/bin/env bash\ntouch "%s/pi-ran"\nexit 1\n' "$fixture" >"$fixture/ai/pi/install.sh"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >"%s/claude-args"\n' "$fixture" >"$fixture/ai/claude/install.sh"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >"%s/agy-args"\n' "$fixture" >"$fixture/ai/agy/install.sh"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >"%s/copilot-args"\n' "$fixture" >"$fixture/ai/copilot/install.sh"

  run make -C "$fixture" ai
  [ "$status" -ne 0 ]
  [[ "$output" == *"ai/pi/install.sh"* ]]
  [ -f "$fixture/pi-ran" ]
  [ -z "$(<"$fixture/claude-args")" ]
  [ -z "$(<"$fixture/agy-args")" ]
  [ -z "$(<"$fixture/copilot-args")" ]

  run make -C "$fixture" ai-check
  [ "$status" -ne 0 ]
  [[ "$output" == *"ai/pi/install.sh"* ]]
  [ "$(<"$fixture/claude-args")" = --check ]
  [ "$(<"$fixture/agy-args")" = --check ]
  [ "$(<"$fixture/copilot-args")" = --check ]
}

@test "make ai propagates a Copilot artifact download failure" {
  local fixture="$TEST_ROOT/make-ai"
  mkdir -p "$fixture/ai/"{pi,claude,agy,copilot} "$fixture/libexec/lib" "$fixture/config"
  cp "$REPO_ROOT/Makefile" "$fixture/Makefile"
  cp "$REPO_ROOT/ai/copilot/install.sh" "$fixture/ai/copilot/install.sh"
  cp "$REPO_ROOT/libexec/lib/"{artifacts,cli-version}.sh "$fixture/libexec/lib/"
  cp "$REPO_ROOT/config/versions.env" "$fixture/config/"
  printf 'exit 0\n' >"$fixture/ai/pi/install.sh"
  printf 'exit 0\n' >"$fixture/ai/claude/install.sh"
  printf 'exit 0\n' >"$fixture/ai/agy/install.sh"
  stub_command curl 'echo "fixture download failed" >&2; exit 22'

  run make -C "$fixture" ai
  [ "$status" -ne 0 ]
  [[ "$output" == *"fixture download failed"* ]]
  [[ "$output" == *"make ai: failed: ai/copilot/install.sh"* ]]
}

@test "dot-install requires the Claude phase, and the Pi phase once Pi is set up" {
  INSTALL_SOURCE_ONLY=1 run bash -c '
    source "$1/bin/dot-install"
    run_phase() { printf "%s\n" "$*"; }
    setup_ai
  ' _ "$REPO_ROOT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"optional ai-pi bash $REPO_ROOT/ai/pi/install.sh"*"required ai-claude bash $REPO_ROOT/ai/claude/install.sh"*"required ai-agy bash $REPO_ROOT/ai/agy/install.sh"*"optional ai-copilot"* ]]

  mkdir -p "$HOME/.pi/agent"
  printf '{}\n' >"$HOME/.pi/agent/settings.json"
  INSTALL_SOURCE_ONLY=1 run bash -c '
    source "$1/bin/dot-install"
    run_phase() { printf "%s\n" "$*"; }
    setup_ai
  ' _ "$REPO_ROOT"
  [[ "$output" == *"required ai-pi bash $REPO_ROOT/ai/pi/install.sh"* ]]
}

@test "remote installer is denied without explicit consent" {
  run bash -c 'source "$1/libexec/common.sh"; require_remote_installers' _ "$REPO_ROOT"
  [ "$status" -ne 0 ]
}

@test "remote installer refusal names the script and the command to rerun" {
  run bash -c 'source "$1/libexec/common.sh"; run_remote_installer https://example.test/install.sh bash' _ "$REPO_ROOT"
  [ "$status" -ne 0 ]
  [[ "$output" == *"https://example.test/install.sh"* ]]
  [[ "$output" == *"ALLOW_REMOTE_INSTALLERS=1 dot-update"* ]]
}

@test "remote installer is allowed with explicit consent" {
  run env ALLOW_REMOTE_INSTALLERS=1 bash -c 'source "$1/libexec/common.sh"; require_remote_installers' _ "$REPO_ROOT"
  [ "$status" -eq 0 ]
}

@test "remote installer passes arguments after the downloaded script" {
  local fake_bin="$TEST_ROOT/fake-bin"
  local result="$TEST_ROOT/remote-installer-args"
  mkdir -p "$fake_bin"
  cat >"$fake_bin/curl" <<'SCRIPT'
#!/usr/bin/env bash
while (($# > 0)); do
  case "$1" in
    --output)
      output="$2"
      shift 2
      ;;
    *)
      shift
      ;;
  esac
done
cat >"$output" <<'INSTALLER'
printf '%s\n' "$*" >"$REMOTE_INSTALLER_RESULT"
INSTALLER
SCRIPT
  chmod +x "$fake_bin/curl"

  run env ALLOW_REMOTE_INSTALLERS=1 PATH="$fake_bin:$PATH" REMOTE_INSTALLER_RESULT="$result" \
    bash -c 'source "$1/libexec/common.sh"; run_remote_installer https://example.test/install.sh sh "{}" --yes' _ "$REPO_ROOT"
  [ "$status" -eq 0 ]
  [ "$(cat "$result")" = "--yes" ]
}

@test "remote installer downloads use bounded curl defaults" {
  local curl_log="$TEST_ROOT/curl-args"
  cat >"$STUB_BIN/curl" <<'SCRIPT'
#!/usr/bin/env bash
printf '%s\n' "$*" >"$CURL_LOG"
while (($# > 0)); do
  if [[ "$1" == --output ]]; then
    printf '#!/usr/bin/env bash\nexit 0\n' >"$2"
    exit 0
  fi
  shift
done
SCRIPT
  chmod +x "$STUB_BIN/curl"

  run env ALLOW_REMOTE_INSTALLERS=1 PATH="$PATH" CURL_LOG="$curl_log" \
    bash -c 'source "$1/libexec/common.sh"; run_remote_installer https://example.test/install.sh bash' _ "$REPO_ROOT"

  [ "$status" -eq 0 ]
  grep -Fq -- '--connect-timeout 10 --max-time 120 --retry 3' "$curl_log"
}

@test "verified artifact mismatch preserves the destination" {
  printf 'old\n' >"$HOME/tool"
  cat >"$STUB_BIN/curl" <<'SCRIPT'
#!/usr/bin/env bash
while (($# > 0)); do
  if [[ "$1" == --output ]]; then printf 'new\n' >"$2"; exit 0; fi
  shift
done
SCRIPT
  chmod +x "$STUB_BIN/curl"

  run env PATH="$PATH" bash -c \
    'source "$1/libexec/common.sh"; download_verified_artifact https://example.test/tool deadbeef "$2" 0755' \
    _ "$REPO_ROOT" "$HOME/tool"

  [ "$status" -ne 0 ]
  [[ "$output" == *"checksum mismatch"* ]]
  [ "$(cat "$HOME/tool")" = old ]
}

@test "verified artifact atomically replaces a destination with requested mode" {
  printf 'old\n' >"$HOME/tool"
  local expected
  expected=$(printf 'new\n' | sha256sum | awk '{print $1}')
  cat >"$STUB_BIN/curl" <<'SCRIPT'
#!/usr/bin/env bash
printf '%s\n' "$*" >"$CURL_LOG"
while (($# > 0)); do
  if [[ "$1" == --output ]]; then printf 'new\n' >"$2"; exit 0; fi
  shift
done
SCRIPT
  chmod +x "$STUB_BIN/curl"

  run env PATH="$PATH" CURL_LOG="$TEST_ROOT/curl-args" bash -c \
    'source "$1/libexec/common.sh"; download_verified_artifact https://example.test/tool "$2" "$3" 0755' \
    _ "$REPO_ROOT" "$expected" "$HOME/tool"

  [ "$status" -eq 0 ]
  [ "$(cat "$HOME/tool")" = new ]
  [ "$(stat -c '%a' "$HOME/tool")" = 755 ]
  grep -Fq -- '--connect-timeout 10 --max-time 120 --retry 3' "$TEST_ROOT/curl-args"
}

stub_artifact_bsd_publish() {
  stub_command curl '
    while (($# > 0)); do
      if [[ "$1" == --output ]]; then printf "new\n" >"$2"; exit 0; fi
      shift
    done
    exit 1'
  # Force the non-GNU branch. Without -T, the host mv also follows directory links.
  stub_command mv '
    [[ "${1:-}" == --version ]] && exit 1
    printf "%s\n" "$*" >>"$TEST_ROOT/artifact-moves"
    exec /bin/mv "$@"'
}

@test "verified artifact rejects directories and directory symlinks before BSD publication" {
  stub_artifact_bsd_publish
  local destination expected
  expected=$(printf 'new\n' | sha256sum | awk '{print $1}')
  mkdir -p "$HOME/directory"
  ln -s "$HOME/directory" "$HOME/directory-link"

  for destination in "$HOME/directory" "$HOME/directory-link"; do
    run bash -c '
      source "$1/libexec/common.sh"
      download_verified_artifact https://example.test/tool "$2" "$3" 0755 || exit
      printf "INSTALL_SUCCEEDED\n"
    ' _ "$REPO_ROOT" "$expected" "$destination"

    [ "$status" -eq 1 ]
    [[ "$output" == *"directory"* ]]
    [[ "$output" != *"INSTALL_SUCCEEDED"* ]]
    [ ! -e "$TEST_ROOT/artifact-moves" ]
    [ -d "$HOME/directory" ]
    [ -L "$HOME/directory-link" ]
    run find "$HOME" -name '*.download.*'
    [ "$status" -eq 0 ]
    [ -z "$output" ]
  done
}

@test "verified artifact accepts files and non-directory symlinks with BSD publication" {
  stub_artifact_bsd_publish
  local destination expected
  expected=$(printf 'new\n' | sha256sum | awk '{print $1}')
  printf 'old\n' >"$HOME/file"
  printf 'referent\n' >"$HOME/referent"
  ln -s "$HOME/referent" "$HOME/file-link"
  ln -s "$HOME/missing-referent" "$HOME/dangling-link"

  for destination in "$HOME/new-file" "$HOME/file" "$HOME/file-link" "$HOME/dangling-link"; do
    run bash -c '
      source "$1/libexec/common.sh"
      download_verified_artifact https://example.test/tool "$2" "$3" 0755
    ' _ "$REPO_ROOT" "$expected" "$destination"

    [ "$status" -eq 0 ]
    [ -f "$destination" ]
    [ ! -L "$destination" ]
    [ -x "$destination" ]
    [ "$(cat "$destination")" = new ]
  done
  [ -s "$TEST_ROOT/artifact-moves" ]
  [ "$(cat "$HOME/referent")" = referent ]
  [ ! -e "$HOME/missing-referent" ]
  run find "$HOME" -name '*.download.*'
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "publish_staged_file replaces a symlinked destination instead of following it" {
  # Without -T (GNU mv), a symlinked destination is followed and the staged
  # file lands inside the target directory; the link survives pointing at
  # stale content. Skipped on BSD mv, where the callers' validation is the guard.
  mv --version 2>/dev/null | grep -q 'GNU coreutils' || skip "requires GNU mv"

  mkdir -p "$TEST_ROOT/elsewhere"
  printf 'staged\n' >"$TEST_ROOT/staged"
  ln -s "$TEST_ROOT/elsewhere" "$TEST_ROOT/destination"

  run bash -c 'source "$1/libexec/common.sh"; publish_staged_file "$2" "$3"' \
    _ "$REPO_ROOT" "$TEST_ROOT/staged" "$TEST_ROOT/destination"

  [ "$status" -eq 0 ]
  [ ! -L "$TEST_ROOT/destination" ]
  [ "$(cat "$TEST_ROOT/destination")" = staged ]
  run find "$TEST_ROOT/elsewhere" -mindepth 1
  [ -z "$output" ]
}

@test "a CLI is settled at its pin or newer, never older" {
  settled() {
    run bash -c 'source "$1/libexec/lib/cli-version.sh"; cli_version_is_settled Tool "$2" "$3"' _ "$REPO_ROOT" "$@"
  }
  settled 1.10.0 1.10.0
  [ "$status" -eq 0 ]
  [ "$output" = "Tool 1.10.0 is at the pin." ]
  settled 1.10.0 1.9.9
  [ "$status" -eq 0 ]
  [ "$output" = "Leaving Tool 1.10.0 in place; not downgrading to 1.9.9." ]
  settled 1.9.9 1.10.0
  [ "$status" -eq 1 ]
  [ -z "$output" ]
}

publish() {
  run bash -c 'set -euo pipefail; source "$1/libexec/lib/artifacts.sh"; shift; publish_file "$@"' _ "$REPO_ROOT" "$@"
}

@test "publish_file replaces a file whole, from a file or stdin, with the mode asked for" {
  local dir="$TEST_ROOT/publish"
  mkdir -p "$dir"
  printf 'old\n' >"$dir/file"
  chmod 0640 "$dir/file"
  printf 'new\n' >"$TEST_ROOT/source"

  # Without a mode, an existing file keeps its own.
  publish "$TEST_ROOT/source" "$dir/file"
  [ "$status" -eq 0 ]
  [ "$(cat "$dir/file")" = new ]
  [ "$(stat -c %a "$dir/file")" = 640 ]

  publish - "$dir/file" 0600 <<<"piped"
  [ "$status" -eq 0 ]
  [ "$(cat "$dir/file")" = piped ]
  [ "$(stat -c %a "$dir/file")" = 600 ]

  # A new file without a mode is private, whatever the umask.
  (
    umask 022
    publish "$TEST_ROOT/source" "$dir/new"
    [ "$status" -eq 0 ]
  )
  [ "$(stat -c %a "$dir/new")" = 600 ]
  [ "$(ls -A "$dir")" = $'file\nnew' ]
}

@test "publish_file leaves the destination alone and cleans up when it cannot publish" {
  local dir="$TEST_ROOT/publish"
  mkdir -p "$dir/folder"
  printf 'old\n' >"$dir/file"
  publish "$TEST_ROOT/missing" "$dir/file" 0644
  [ "$status" -ne 0 ]
  [ "$(cat "$dir/file")" = old ]
  publish "$dir/file" "$dir/folder" 0644
  [ "$status" -ne 0 ]
  [[ "$output" == *"refusing to publish over a directory"* ]]
  [ "$(ls -A "$dir")" = $'file\nfolder' ]
  [ -z "$(ls -A "$dir/folder")" ]
}

@test "publish_staged_file refuses a directory destination" {
  mkdir -p "$TEST_ROOT/destination-dir"
  printf 'staged\n' >"$TEST_ROOT/staged"

  run bash -c 'source "$1/libexec/common.sh"; publish_staged_file "$2" "$3"' \
    _ "$REPO_ROOT" "$TEST_ROOT/staged" "$TEST_ROOT/destination-dir"

  [ "$status" -ne 0 ]
  [[ "$output" == *"refusing to publish over a directory"* ]]
  run find "$TEST_ROOT/destination-dir" -mindepth 1
  [ -z "$output" ]
}

@test "remote scripts are never piped directly to a shell" {
  run rg -n 'curl.*\|[[:space:]]*(sudo[[:space:]]+)?(ba)?sh|/bin/bash[[:space:]]+-c[[:space:]]+"\$\(curl' "$REPO_ROOT" \
    --glob '*.sh' \
    --glob 'bootstrap'
  [ "$status" -eq 1 ]
}

@test "non-interactive bootstrap requires an explicit profile" {
  run env BOOTSTRAP_SOURCE_ONLY=1 HOME="$HOME" bash -c \
    'source "$1/libexec/bootstrap"; parse_bootstrap_args --non-interactive; validate_bootstrap_options' _ "$REPO_ROOT"
  [ "$status" -ne 0 ]
  [[ "$output" == *"--profile is required"* ]]
}

@test "non-interactive bootstrap requires existing git identity" {
  # Point DOTFILES_ROOT at an empty sandbox. Against the real checkout this
  # assertion is unreliable: validate_bootstrap_options short-circuits when
  # core/git/gitconfig.local.symlink exists, and that file is gitignored — so
  # it is absent on CI's clean checkout but present on any machine that has
  # actually bootstrapped, making the test pass in CI and fail locally.
  local unconfigured_root="$TEST_ROOT/unconfigured-dotfiles"
  mkdir -p "$unconfigured_root/core/git"

  run env BOOTSTRAP_SOURCE_ONLY=1 HOME="$HOME" bash -c \
    'source "$1/libexec/bootstrap"; DOTFILES_ROOT="$2"; parse_bootstrap_args --non-interactive --profile personal; validate_bootstrap_options' \
    _ "$REPO_ROOT" "$unconfigured_root"
  [ "$status" -ne 0 ]
  [[ "$output" == *"Git user.name and user.email are required"* ]]
}

@test "bootstrap flags enable remote installers without prompting" {
  git config --global user.name "Dotfiles Test"
  git config --global user.email "dotfiles@example.com"

  run env BOOTSTRAP_SOURCE_ONLY=1 HOME="$HOME" bash -c \
    'source "$1/libexec/bootstrap"; parse_bootstrap_args --non-interactive --profile work --allow-remote-installers; validate_bootstrap_options; printf "%s %s %s\n" "$NON_INTERACTIVE" "$BOOTSTRAP_PROFILE" "$ALLOW_REMOTE_INSTALLERS"' _ "$REPO_ROOT"
  [ "$status" -eq 0 ]
  [ "$output" = "true work 1" ]
}

@test "bootstrap preserves remote installer consent from environment" {
  run env ALLOW_REMOTE_INSTALLERS=1 BOOTSTRAP_SOURCE_ONLY=1 HOME="$HOME" bash -c \
    'source "$1/libexec/bootstrap"; printf "%s\n" "$ALLOW_REMOTE_INSTALLERS"' _ "$REPO_ROOT"
  [ "$status" -eq 0 ]
  [ "$output" = "1" ]
}

@test "non-interactive bootstrap accepts existing local git config" {
  local configured_root="$TEST_ROOT/configured-dotfiles"
  mkdir -p "$configured_root/core/git"
  touch "$configured_root/core/git/gitconfig.local.symlink"

  run env BOOTSTRAP_SOURCE_ONLY=1 HOME="$HOME" bash -c \
    'source "$1/libexec/bootstrap"; DOTFILES_ROOT="$2"; parse_bootstrap_args --non-interactive --profile personal; validate_bootstrap_options' \
    _ "$REPO_ROOT" "$configured_root"
  [ "$status" -eq 0 ]
}

@test "pinned mise selects the reviewed artifact for each Linux architecture" {
  local arch expected_asset expected_digest
  while read -r arch expected_asset expected_digest; do
    run env ARTIFACT_ARCH="$arch" bash -c '
      source "$1/libexec/common.sh"
      download_verified_artifact() { printf "%s|%s|%s|%s\n" "$@"; }
      install_pinned_mise "$2"
    ' _ "$REPO_ROOT" "$HOME/mise"
    [ "$status" -eq 0 ]
    [[ "$output" == *"/$expected_asset|$expected_digest|$HOME/mise|0755"* ]]
  done <<CASES
x86_64 mise-$MISE_VERSION-linux-x64 $MISE_LINUX_X64_SHA256
aarch64 mise-$MISE_VERSION-linux-arm64 $MISE_LINUX_ARM64_SHA256
CASES
}

@test "pinned yq selects the reviewed artifact for each Linux architecture" {
  local arch expected_asset expected_digest
  while read -r arch expected_asset expected_digest; do
    run env ARTIFACT_ARCH="$arch" bash -c '
      source "$1/libexec/common.sh"
      download_verified_artifact() { printf "%s|%s|%s|%s\n" "$@"; }
      install_pinned_yq "$2"
    ' _ "$REPO_ROOT" "$HOME/yq"
    [ "$status" -eq 0 ]
    [[ "$output" == *"/$expected_asset|$expected_digest|$HOME/yq|0755"* ]]
  done <<CASES
x86_64 yq_linux_amd64 $YQ_LINUX_AMD64_SHA256
arm64 yq_linux_arm64 $YQ_LINUX_ARM64_SHA256
CASES
}

@test "bootstrap no longer calls an undefined mise installer" {
  run rg -n 'install_mise_ubuntu' "$REPO_ROOT/libexec/bootstrap"

  [ "$status" -eq 1 ]
  run rg -n 'install_pinned_mise' "$REPO_ROOT/libexec/bootstrap"
  [ "$status" -eq 0 ]
}

@test "bootstrap stops when pinned mise installation fails" {
  local original_path="$PATH"
  local path_result="$TEST_ROOT/path-after-mise-failure"

  run env BOOTSTRAP_SOURCE_ONLY=1 HOME="$HOME" PATH_RESULT="$path_result" bash -c '
    source "$1/libexec/bootstrap"
    OS=Ubuntu
    sudo() { :; }
    command_exists() { [[ "$1" == zsh ]]; }
    install_pinned_mise() { return 42; }
    if linux_prep; then
      result=0
    else
      result=$?
    fi
    printf "%s\n" "$PATH" >"$PATH_RESULT"
    exit "$result"
  ' _ "$REPO_ROOT"

  [ "$status" -eq 42 ]
  [ "$(cat "$path_result")" = "$original_path" ]
}

@test "bootstrap puts a freshly installed Homebrew on PATH for the rest of the run" {
  local prefix="$TEST_ROOT/homebrew" brew_log="$TEST_ROOT/brew-log"

  run env BOOTSTRAP_SOURCE_ONLY=1 HOME="$HOME" PATH="/usr/bin:/bin" \
    PREFIX="$prefix" BREW_LOG="$brew_log" "$BASH" -c '
    source "$1/libexec/bootstrap"
    HOMEBREW_PREFIXES=("$PREFIX")
    run_remote_installer() {
      mkdir -p "$PREFIX/bin"
      printf "#!/bin/sh\nprintf \"%%s\\n\" \"\$*\" >>\"\$BREW_LOG\"\n" >"$PREFIX/bin/brew"
      chmod +x "$PREFIX/bin/brew"
    }
    command_exists() { [[ "$1" == brew ]] && command -v brew >/dev/null; }
    mac_prep
    command -v brew
    printf "PATH=%s\n" "$PATH"
  ' _ "$REPO_ROOT"

  [ "$status" -eq 0 ]
  [[ "$output" == *"$prefix/bin/brew"* ]]
  # Appended, so commands already on PATH (the gh identity shim) keep precedence.
  [[ "$output" == *"PATH=/usr/bin:/bin:$prefix/bin:$prefix/sbin"* ]]
  grep -Fxq 'install zsh' "$brew_log"
  grep -Fxq 'install mise' "$brew_log"
}

@test "bootstrap uses an installed Homebrew that is not on PATH instead of reinstalling" {
  local prefix="$TEST_ROOT/homebrew"
  mkdir -p "$prefix/bin"
  printf '#!/bin/sh\nexit 0\n' >"$prefix/bin/brew"
  chmod +x "$prefix/bin/brew"

  run env BOOTSTRAP_SOURCE_ONLY=1 HOME="$HOME" PATH="/usr/bin:/bin" PREFIX="$prefix" "$BASH" -c '
    source "$1/libexec/bootstrap"
    HOMEBREW_PREFIXES=("$PREFIX")
    run_remote_installer() { printf "installer ran\n"; return 1; }
    command_exists() { command -v "$1" >/dev/null; }
    mac_prep
  ' _ "$REPO_ROOT"

  [ "$status" -eq 0 ]
  [[ "$output" != *"installer ran"* ]]
  [[ "$output" == *"Homebrew already installed"* ]]
}

@test "the server profile installs the pinned git-lfs the global git config calls" {
  printf '#!/bin/sh\nprintf "%%s\\n" "$*" >>"%s"\n' "$TEST_ROOT/mise-calls" >"$STUB_BIN/mise"
  chmod +x "$STUB_BIN/mise"

  DOTFILES_PROFILE=server run bash "$REPO_ROOT/languages/mise/install.sh"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_ROOT/mise-calls")" = "install --yes node python git-lfs" ]

  # The filter and hooks are global on every profile, so the tool must be
  # pinned for mise to install it.
  grep -Fq 'process = git-lfs filter-process' "$REPO_ROOT/core/git/gitconfig.symlink"
  grep -Eq '^git-lfs = "[0-9.]+"$' "$REPO_ROOT/config/mise/config.toml"

  rm "$TEST_ROOT/mise-calls"
  DOTFILES_PROFILE=personal run bash "$REPO_ROOT/languages/mise/install.sh"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_ROOT/mise-calls")" = "install --yes" ]
}

@test "mise removes only superseded prunable Node installs without global packages" {
  export NODES="$XDG_DATA_HOME/mise/installs/node"
  local pin version
  pin=$(awk -F '"' '/^node = / {print $2}' "$REPO_ROOT/config/mise/config.toml")
  grep -Fq "mise exec node@$pin -- pi" "$REPO_ROOT/core/aliases.zsh"
  grep -Fq "mise exec node@$pin -- pi" "$REPO_ROOT/core/fish/abbreviations.fish"
  mkdir -p "$NODES/$pin/bin" "$HOME/.local/bin"
  touch "$NODES/$pin/bin/node"
  for version in 26.4.0 26.5.0 26.6.0 26.14.0 26.15.0 26.99.0 24.0.0; do
    mkdir -p "$NODES/$version/lib/node_modules/npm" "$NODES/$version/bin"
    touch "$NODES/$version/bin/node"
  done
  mkdir -p "$NODES/26.14.0/lib/node_modules/@example/plugin"
  ln -s "$NODES/26.4.0/bin/node" "$HOME/.local/bin/node"
  ln -s missing "$NODES/26.6.0/lib/node_modules/cli"
  cat >"$STUB_BIN/mise" <<'EOF'
#!/bin/bash
case "$*" in
  'install --yes') touch "$HOME/installed" ;;
  'exec python -- python3 -I '*) shift 3; exec "$@" ;;
  'ls --prunable --json node')
    test -f "$HOME/installed" || exit 1
    # A tracked project uses 26.5.0, so mise omits it.
    printf '['
    sep=''
    # The first entry is incomplete. It must not block cleanup of the rest.
    for v in 26.3.0 26.4.0 26.6.0 26.14.0 26.15.0 26.99.0 24.0.0; do
      printf '%s{"version":"%s","install_path":"%s/%s","installed":true,"active":false}' "$sep" "$v" "$NODES" "$v"
      sep=,
    done
    printf ']\n'
    echo "${LIST_NOTICE:-mise WARN  mise version 2026.12.17 available}" >&2
    exit "${LIST_STATUS:-0}" ;;
  *) echo "$*" >>"$HOME/actions" ;;
esac
EOF
  chmod +x "$STUB_BIN/mise"
  LIST_STATUS=1 run bash "$REPO_ROOT/languages/mise/install.sh"
  [ "$status" -eq 0 ]
  [ ! -e "$HOME/actions" ]
  LIST_NOTICE='mise WARN  error loading tracked config file' run bash "$REPO_ROOT/languages/mise/install.sh"
  [ "$status" -eq 0 ]
  [ ! -e "$HOME/actions" ]
  run bash "$REPO_ROOT/languages/mise/install.sh"
  [ "$status" -eq 0 ]
  [ "$(cat "$HOME/actions")" = 'uninstall --yes node@26.15.0' ]
}

# --- work profile Krew bootstrap --------------------------------------------
#
# The ctx/ns plugins are installed through Krew, and Linux/WSL has no package
# for Krew itself, so the work profile installs the pinned tarball first. These
# cover the artifact selection and the "already present" and "no artifact"
# paths without touching the network.

@test "work profile installs the reviewed Krew artifact for each Linux architecture" {
  local arch expected_asset expected_digest
  while read -r arch expected_asset expected_digest; do
    run env WORK_INSTALL_SOURCE_ONLY=1 ARTIFACT_ARCH="$arch" OS=WSL bash -c '
      source "$1/work/install.sh"
      kubectl() { return 1; }
      download_verified_artifact() { printf "%s|%s\n" "$1" "$2"; }
      # Stand in for the real extraction: place a fake krew where the installer
      # expects the unpacked binary, so the self-install step can run.
      tar() {
        local extracted="$4/${5#./}"
        printf "%s\n" "#!/usr/bin/env bash" "echo krew-self-install \$*" >"$extracted"
        chmod +x "$extracted"
      }
      install_krew
    ' _ "$REPO_ROOT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"/$expected_asset.tar.gz|$expected_digest"* ]]
    [[ "$output" == *"krew-self-install install krew"* ]]
  done <<CASES
x86_64 krew-linux_amd64 $KREW_LINUX_AMD64_SHA256
aarch64 krew-linux_arm64 $KREW_LINUX_ARM64_SHA256
CASES
}

@test "work profile leaves an existing Krew install alone" {
  run env WORK_INSTALL_SOURCE_ONLY=1 OS=WSL bash -c '
    source "$1/work/install.sh"
    kubectl() { return 0; }
    download_verified_artifact() { printf "downloaded\n"; }
    install_krew
  ' _ "$REPO_ROOT"
  [ "$status" -eq 0 ]
  [[ "$output" != *"downloaded"* ]]
}

@test "work profile warns instead of downloading a Krew artifact it has not reviewed" {
  run env WORK_INSTALL_SOURCE_ONLY=1 ARTIFACT_ARCH=ppc64le OS=WSL bash -c '
    source "$1/work/install.sh"
    kubectl() { return 1; }
    download_verified_artifact() { printf "downloaded\n"; }
    install_krew
  ' _ "$REPO_ROOT"
  [ "$status" -ne 0 ]
  [[ "$output" != *"downloaded"* ]]
  [[ "$output" == *"No reviewed Krew artifact for ppc64le"* ]]
}

@test "work profile puts the Krew bin directory on PATH for interactive shells" {
  run rg -n 'KREW_ROOT:-\$HOME/\.krew' "$REPO_ROOT/work/path.zsh"
  [ "$status" -eq 0 ]
}

@test "runtimes installed by mise are visible to later install phases" {
  local shims="$HOME/.local/share/mise/shims"
  mkdir -p "$shims"
  printf '#!/bin/sh\necho RUNTIME_RAN\n' >"$shims/fixture-runtime"
  chmod +x "$shims/fixture-runtime"

  run env INSTALL_SOURCE_ONLY=1 HOME="$HOME" MISE_DATA_DIR="${shims%/shims}" bash -c '
    source "$1/bin/dot-install"
    PROFILE=server
    bash() { :; }
    before=$PATH
    install_languages
    install_languages
    [[ "$PATH" == "$2:$before" ]]
    env fixture-runtime
  ' _ "$REPO_ROOT" "$shims"

  [ "$status" -eq 0 ]
  [[ "$output" == *RUNTIME_RAN* ]]
}

@test "macOS packages snapshot every Homebrew package type and only warn when the snapshot fails" {
  run bash -c '
    INSTALL_SOURCE_ONLY=1 source "$1/bin/dot-install"
    brew() { printf "brew %s\n" "$*"; [[ "$1 ${2:-}" != "bundle dump" ]]; }
    update_homebrew
  ' _ "$REPO_ROOT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"brew bundle dump --force --file="*"/tmp/brewfile"* ]]
  [[ "$output" != *"--all"* ]]
  [[ "$output" == *"Could not write the Homebrew snapshot"* ]]

  run bash -c '
    INSTALL_SOURCE_ONLY=1 source "$1/bin/dot-install"
    brew() { printf "brew %s\n" "$*"; [[ "$*" != "bundle --file="* ]]; }
    update_homebrew
  ' _ "$REPO_ROOT"
  [ "$status" -ne 0 ]
  [[ "$output" != *"bundle dump"* ]]
}

@test "Ubuntu-based Mint uses Ubuntu packages and the Ubuntu repository codename" {
  source "$REPO_ROOT/libexec/lib/apt-repositories.sh"
  uname() { echo Linux; }
  grep() { return 1; } # Simulate a native Linux kernel.
  OS_RELEASE_FILE="$TEST_ROOT/os-release"
  printf 'ID=linuxmint\nVERSION_CODENAME=zena\nUBUNTU_CODENAME=noble\n' >"$OS_RELEASE_FILE"
  detect_os
  [ "$OS" = Ubuntu ]
  [ "$(os_codename)" = noble ]

  printf 'ID=linuxmint\nVERSION_CODENAME=gigi\n' >"$OS_RELEASE_FILE"
  detect_os
  [ "$OS" = Unsupported ]
}

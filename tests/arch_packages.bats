#!/usr/bin/env bats

load test_helper

setup() {
  setup_dotfiles_test
  export OS_RELEASE_FILE="$TEST_ROOT/os-release"
  uname() { printf 'Linux\n'; }
  export -f uname
}

@test "os-release selects Linux package managers by ID or whole ID_LIKE tokens" {
  local release expected
  while IFS='|' read -r release expected; do
    printf '%b\n' "$release" >"$OS_RELEASE_FILE"
    run bash -eu -c '
      source "$1/libexec/common.sh"
      grep() {
        [[ "${@: -1}" != /proc/version ]] || return 1
        command grep "$@"
      }
      detect_os
      printf "%s:%s\n" "$OS" "$(linux_package_manager || :)"
    ' _ "$REPO_ROOT"
    [ "$status" -eq 0 ]
    [ "$output" = "$expected" ]
  done <<'EOF'
ID=arch|Arch:pacman
ID=cachyos|Arch:pacman
ID=custom\nID_LIKE="sibling arch"|Arch:pacman
ID=custom\nID_LIKE=archlike|Unsupported:
ID=ubuntu\nID_LIKE=debian|Ubuntu:apt
ID=debian|Debian:apt
ID=azurelinux\nVERSION_ID="3.0"|AzureLinux:tdnf
ID=azurelinux\nVERSION_ID=2.0|Unsupported:
ID=azurelinux|Unsupported:
ID=custom\nID_LIKE=azurelinux|Unsupported:
ID=custom\nID_LIKE="ubuntu debian"|Ubuntu:apt
ID_LIKE=debian|Debian:apt
NAME=MissingID|Unsupported:
EOF
}

@test "Arch bootstrap uses one full pacman transaction and the pinned mise path" {
  run env BOOTSTRAP_SOURCE_ONLY=1 bash -c '
    source "$1/libexec/bootstrap"
    OS=Arch
    sudo() { printf "%s\n" "$*"; }
    command_exists() { return 1; }
    install_pinned_mise() { printf "mise: %s\n" "$1"; }
    linux_prep
  ' _ "$REPO_ROOT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"pacman -Syu --needed --noconfirm -- base-devel ca-certificates curl gnupg openssl readline libyaml zsh"* ]]
  [[ "$output" == *"mise: $HOME/.local/bin/mise"* ]]
}

@test "Arch work install uses official gh and az, never enters APT or WSL setup" {
  run env INSTALL_SOURCE_ONLY=1 bash -c '
    source "$1/bin/dot-install"
    OS=Arch PROFILE=work
    sudo() { printf "%s\n" "$*"; }
    install_apt_packages() { return 42; }
    ensure_wsl_ssh_closed() { return 42; }
    install_arch_aur_package() { printf "AUR: %s\n" "$1"; }
    install_platform_packages
  ' _ "$REPO_ROOT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Skipping APT repositories, preferences, package audit, and WSL provisioning"* ]]
  [[ "$output" == *"pacman -Syu --needed --noconfirm --"*" azure-cli "*" github-cli "* ]]
  [[ "$output" == *" gnome-keyring "*" python-gobject "* ]]
  [[ "$output" == *"AUR: visual-studio-code-bin"* ]]
}

@test "Arch desktop profiles install the desktop apps, and survive a failed one" {
  local profile
  for profile in personal work server worker; do
    run env INSTALL_SOURCE_ONLY=1 bash -c '
      source "$1/bin/dot-install"
      OS=Arch PROFILE=$2
      sudo() { :; }
      install_arch_aur_package() { printf "AUR: %s\n" "$1"; [[ "$1" != 1password ]]; }
      install_platform_packages
    ' _ "$REPO_ROOT" "$profile"
    [ "$status" -eq 0 ]
    if [[ "$profile" == personal || "$profile" == work ]]; then
      [[ "$output" == *"AUR: 1password"*"Could not install 1password"*"AUR: claude-desktop"*"AUR: chatgpt-desktop"*"AUR: discord"* ]]
    else
      [[ "$output" != *"AUR:"* ]]
    fi
  done
}

@test "Discord stays out of the required system upgrade" {
  run grep -Fx discord "$REPO_ROOT"/profiles/packages/*_pacman "$REPO_ROOT/platforms/linux/packages/base_pacman"
  [ "$status" -eq 1 ]
}

@test "Arch desktop profiles start Tailscale but never sign in or undo a mask" {
  local profile state
  for profile in personal work; do
    grep -Fxq tailscale "$REPO_ROOT/profiles/packages/${profile}_pacman"
  done
  run grep -Fx tailscale "$REPO_ROOT/platforms/linux/packages/base_pacman"
  [ "$status" -ne 0 ]
  sed -n '/^    Arch)/,/;;/p' "$REPO_ROOT/bin/dot-install" | grep -q 'run_phase optional tailscale setup_tailscale'

  # The last case is what a failed first start leaves behind.
  local commands="$TEST_ROOT/commands"
  for state in "disabled inactive" " inactive" "enabled active" "masked inactive" "enabled failed"; do
    : >"$commands"
    run env INSTALL_SOURCE_ONLY=1 COMMANDS="$commands" ENABLED="${state% *}" ACTIVE="${state#* }" bash -c '
      source "$1/bin/dot-install"
      systemctl() {
        if [[ "$1" == is-active ]]; then [[ "$ACTIVE" == active ]]; else echo "$ENABLED"; [[ "$ENABLED" == enabled ]]; fi
      }
      sudo() { printf "%s\n" "$*" >>"$COMMANDS"; }
      tailscale() { printf "tailscale %s\n" "$*" >>"$COMMANDS"; }
      setup_tailscale
    ' _ "$REPO_ROOT"
    [ "$status" -eq 0 ]
    if [[ "$state" == "enabled active" || "$state" == masked* ]]; then
      [ ! -s "$commands" ]
    else
      # Exactly this command: signing in is only ever suggested.
      [ "$(cat "$commands")" = "systemctl enable --now tailscaled.service" ]
      [[ "$output" == *"sudo tailscale up"* ]]
    fi
  done

  # A service that will not start is reported as a failed step.
  run env INSTALL_SOURCE_ONLY=1 bash -c '
    source "$1/bin/dot-install"
    systemctl() { return 1; }
    sudo() { return 1; }
    setup_tailscale
  ' _ "$REPO_ROOT"
  [ "$status" -ne 0 ]
  [[ "$output" != *"Tailscale is running"* ]]
}

@test "Arch work setup adds the user to the Docker group and enables its socket" {
  run env WORK_INSTALL_SOURCE_ONLY=1 bash -c '
    source "$1/work/install.sh"
    detect_os() { OS=Arch; }
    command_exists() { [[ "$1" == docker ]]; }
    sudo() { printf "%s\n" "$*"; }
    setup_kubectl_plugins() { :; }
    setup_intune() { :; }
    USER=arch-test
    work_main
  ' _ "$REPO_ROOT"
  [ "$status" -eq 0 ]
  [ "$output" = $'usermod -aG docker arch-test\nsystemctl enable --now docker.socket' ]
}

@test "AUR helper handles new and installed packages only as non-root" {
  local helper_dir="$TEST_ROOT/helpers"
  mkdir "$helper_dir"
  printf '#!/bin/bash\nprintf "helper: %%s\\n" "$*"\n' >"$helper_dir/paru"
  chmod +x "$helper_dir/paru"

  local path installed
  for path in /nonexistent "$helper_dir"; do
    for installed in yes no; do
      run bash -c '
        source "$1/libexec/log-helper"
        source "$1/libexec/lib/linux-packages.sh"
        PATH="$2"
        installed="$3"
        pacman() { [[ "$1" == -Q && "$installed" == yes ]]; }
        sudo() { return 42; }
        install_arch_aur_package visual-studio-code-bin
      ' _ "$REPO_ROOT" "$path" "$installed"
      [ "$status" -eq 0 ]
      if [[ "$path" == "$helper_dir" && "$EUID" != 0 ]]; then
        [ "$output" = 'helper: -S --needed --noconfirm -- visual-studio-code-bin' ]
      elif [[ "$installed" == yes ]]; then
        [ -z "$output" ]
      else
        [ "${#lines[@]}" -eq 1 ]
        [[ "$output" == *"Skipping visual-studio-code-bin (AUR)"*"paru -S visual-studio-code-bin"* ]]
      fi
    done
  done
}

@test "AUR builds inherit system PATH plus the helper directory, without mise shims" {
  [ "$EUID" -ne 0 ] || skip "AUR helpers never run as root"
  local shims="$XDG_DATA_HOME/mise/shims" helpers="$TEST_ROOT/custom helpers"
  mkdir -p "$shims" "$helpers"
  printf '#!/bin/bash\nexec mock-aur-build\n' >"$helpers/yay"
  printf '#!/bin/bash\nprintf "build PATH: %%s\\n" "$PATH"\n' >"$helpers/mock-aur-build"
  chmod +x "$helpers/yay" "$helpers/mock-aur-build"

  run bash -c '
    source "$1/libexec/log-helper"
    source "$1/libexec/lib/linux-packages.sh"
    cd "$TEST_ROOT" || exit
    PATH="$2:custom helpers"
    pacman() { return 1; }
    install_arch_aur_package slack-desktop
  ' _ "$REPO_ROOT" "$shims"
  [ "$status" -eq 0 ]
  [ "$output" = "build PATH: /usr/local/bin:/usr/bin:/bin:$helpers" ]
}

# REPO: whether a repository has paru. INSTALL: whether installing it works.
missing_helper() {
  run env REPO="$1" INSTALL="$2" INSTALLED="${3:-no}" HELPERS="$TEST_ROOT/helpers" bash -c '
    source "$1/libexec/log-helper"
    source "$1/libexec/lib/linux-packages.sh"
    PATH="$HELPERS"
    pacman() {
      case "$*" in
        "-Si -- paru") [[ "$REPO" == yes ]] ;;
        "-Q -- "*) [[ "$INSTALLED" == yes ]] ;;
        *) return 1 ;;
      esac
    }
    sudo() {
      printf "sudo %s\n" "$*"
      [[ "$INSTALL" == yes ]] || return 1
      printf "#!/bin/bash\nprintf \"helper: %%s\\n\" \"\$*\"\n" >"$HELPERS/paru"
      /bin/chmod +x "$HELPERS/paru"
    }
    install_arch_aur_package 1password && install_arch_aur_package claude-desktop
  ' _ "$REPO_ROOT"
}

@test "paru is installed once from a repository when an AUR package needs it" {
  [ "$EUID" -ne 0 ] || skip "AUR helpers never run as root"
  mkdir "$TEST_ROOT/helpers"
  missing_helper yes yes
  [ "$status" -eq 0 ]
  [ "$(grep -c '^sudo' <<<"$output")" -eq 1 ]
  [[ "$output" == *"sudo pacman -Syu --needed --noconfirm -- paru"*"helper: -S --needed --noconfirm -- 1password"*"helper: -S --needed --noconfirm -- claude-desktop"* ]]
}

@test "without paru in a repository, or when installing it fails, packages are skipped by name" {
  [ "$EUID" -ne 0 ] || skip "AUR helpers never run as root"
  mkdir "$TEST_ROOT/helpers"
  missing_helper no yes
  [ "$status" -eq 0 ]
  [[ "$output" != *sudo* ]]
  [[ "$output" == *"Skipping 1password (AUR)"*"Skipping claude-desktop (AUR)"* ]]
  missing_helper yes no
  [ "$status" -eq 0 ]
  [[ "$output" == *"Could not install paru"*"Skipping 1password (AUR)"* ]]
  # Nothing to build, so no helper is needed.
  missing_helper yes yes yes
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

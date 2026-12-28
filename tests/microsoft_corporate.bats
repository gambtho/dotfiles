#!/usr/bin/env bats

load test_helper

STOCK_PASSWORDS='-password  [success=1 default=ignore]  pam_systemd_home.so
password   required                    pam_unix.so          try_first_pass nullok shadow
password   optional                    pam_permit.so'

setup() {
  setup_dotfiles_test
  export CALLS="$TEST_ROOT/calls" SCRIPT="$REPO_ROOT/tools/microsoft-corporate/install.sh"
  export MICROSOFT_CORPORATE_ETC="$TEST_ROOT/etc" MICROSOFT_CORPORATE_PAM_MODULES="$TEST_ROOT/pam"
  export WSL_RUN_DIR="$TEST_ROOT/no-wsl"
  unset WSL_DISTRO_NAME
  ETC="$MICROSOFT_CORPORATE_ETC"
  printf 'work\n' >"$HOME/.dotfiles-profile"
  mkdir -p "$ETC/pam.d" "$ETC/security" "$MICROSOFT_CORPORATE_PAM_MODULES"
  : >"$CALLS"
  : >"$MICROSOFT_CORPORATE_PAM_MODULES/pam_pwquality.so"
  printf '# minlen = 8\n' >"$ETC/security/pwquality.conf"
  write_system_auth "$STOCK_PASSWORDS"
  export OWNER=ksecretd LOGIN_ALIAS=/ DEFAULT_ALIAS=/org/freedesktop/secrets/collection/kdewallet WALLETS='"/org/freedesktop/secrets/collection/kdewallet"'
}

write_system_auth() {
  printf '#%%PAM-1.0\n\nauth       required   pam_unix.so\n# a comment about password rules\n\n%s\n\nsession    required   pam_unix.so\n' "$1" >"$ETC/pam.d/system-auth"
}

# Run some of the script's functions with the system commands replaced.
corporate() {
  run bash -c '
    source "$SCRIPT"
    set +e
    sudo() { printf "sudo %s\n" "$*" >>"$CALLS"; [[ "$1" == systemctl || "$1" == pacman ]] || "$@"; }
    busctl() {
      case "$*" in
        *--acquired*) printf "org.freedesktop.secrets 1 %s\n" "$OWNER" ;;
        *"ReadAlias s default") printf "o \"%s\"\n" "$DEFAULT_ALIAS" ;;
        *ReadAlias*) printf "o \"%s\"\n" "$LOGIN_ALIAS" ;;
        *Collections*) [[ "$WALLETS" != fails ]] && printf "ao 1 %s\n" "$WALLETS" ;;
        *) printf "busctl %s\n" "$*" >>"$CALLS" ;;
      esac
    }
    eval "$1"
  ' _ "$1"
}

etc_state() { (cd "$ETC" && find . -type f | sort | xargs sha256sum); }

@test "the password rules move to the file Intune reads and nothing else in system-auth changes" {
  corporate 'configure_passwords && passwords_configured'
  [ "$status" -eq 0 ]
  cmp "$ETC/pam.d/common-password" "$REPO_ROOT/tools/microsoft-corporate/common-password.pam"
  [ "$(grep -cE '^-?password' "$ETC/pam.d/system-auth")" -eq 1 ]
  grep -Eq '^password +include +common-password$' "$ETC/pam.d/system-auth"
  [ "$(grep -vE '^-?password' "$ETC/pam.d/system-auth")" = "$(grep -vE '^-?password' "$ETC"/pam.d/system-auth.dotfiles-backup-*)" ]
  grep -qF 'nullok' "$ETC"/pam.d/system-auth.dotfiles-backup-*
  [ "$(cat "$ETC"/security/pwquality.conf.dotfiles-backup-*)" = '# minlen = 8' ]
  # Backups from one run carry the same time.
  [ "$(cd "$ETC" && ls pam.d/*backup* security/*backup* | sed 's/.*backup-//' | sort -u | wc -l)" -eq 1 ]
  grep -qx 'minlen = 12' "$ETC/security/pwquality.conf"
  # The one file without a backup is named, so it can be removed again.
  [[ "$output" == *"Creating $ETC/pam.d/common-password"* ]]
  [ "$(grep -c Creating <<<"$output")" -eq 1 ]
  # Following the README's undo steps gives back the original files.
  cp "$ETC"/pam.d/system-auth.dotfiles-backup-* "$TEST_ROOT/system-auth"
  [ "$(sed -n '/password/p' "$TEST_ROOT/system-auth" | tail -n 3)" = "$STOCK_PASSWORDS" ]
  # The rules don't count as enforced without the module that applies them.
  mv "$MICROSOFT_CORPORATE_PAM_MODULES/pam_pwquality.so" "$TEST_ROOT/"
  corporate passwords_configured
  [ "$status" -ne 0 ]
  mv "$TEST_ROOT/pam_pwquality.so" "$MICROSOFT_CORPORATE_PAM_MODULES/"
  # A second run changes nothing, even when only the spacing differs.
  sed -i 's/  */ /g' "$ETC/pam.d/common-password" "$ETC/pam.d/system-auth"
  before=$(etc_state)
  corporate 'configure_passwords && passwords_configured'
  [ "$status" -eq 0 ]
  [ "$(etc_state)" = "$before" ]
}

# Run the password step and expect a refusal that leaves every file as it was.
refuses() {
  local before
  before=$(etc_state)
  corporate configure_passwords
  [ "$status" -ne 0 ] || return 1
  [[ "$output" == *"password settings were not changed"* ]] || return 1
  [ "$(etc_state)" = "$before" ] || return 1
  [ ! -s "$CALLS" ]
}

@test "unrecognized password settings stop every change" {
  write_system_auth "password required pam_ldap.so
$STOCK_PASSWORDS"
  refuses
  write_system_auth "password include common-password
password required pam_unix.so"
  refuses
  write_system_auth ''
  refuses
  write_system_auth "$STOCK_PASSWORDS"
  printf 'minlen = 20\n' >"$ETC/security/pwquality.conf"
  refuses
  printf '# none\n' >"$ETC/security/pwquality.conf"
  printf 'password required pam_unix.so\n' >"$ETC/pam.d/common-password"
  refuses
  rm "$ETC/pam.d/common-password" "$MICROSOFT_CORPORATE_PAM_MODULES/pam_pwquality.so"
  refuses
}

@test "password rules that only warn are refused and never reported as enforced" {
  local main="$ETC/security/pwquality.conf" etc_d="$ETC/security/pwquality.conf.d" lib_d="$MICROSOFT_CORPORATE_PAM_MODULES/pwquality.conf.d"
  mkdir -p "$etc_d" "$lib_d"
  printf 'enforcing = 0\n' >"$main"
  refuses
  printf '# main\n' >"$main"
  printf 'Enforcing 0 # warn\n' >"$etc_d/50-site.conf"
  refuses
  mv "$etc_d/50-site.conf" "$etc_d/.site.conf"
  refuses
  mv "$etc_d/.site.conf" "$lib_d/50-site.conf"
  refuses
  # A file in /etc hides the same name in /usr/lib, and the main file wins.
  : >"$etc_d/50-site.conf"
  corporate 'configure_passwords && passwords_configured'
  [ "$status" -eq 0 ]
  printf 'enforcing=0\n' >"$etc_d/60-late.conf"
  corporate passwords_configured
  [ "$status" -ne 0 ]
  printf 'enforcing = 1\n' >>"$main"
  corporate passwords_configured
  [ "$status" -eq 0 ]
}

@test "an enforcing value that isn't clearly on is refused" {
  local value
  for value in '0\r' '00' '-0' 'yes' '1 0'; do
    printf "enforcing = $value\n" >"$ETC/security/pwquality.conf"
    refuses
  done
  printf 'enforcing = 1\r\n' >"$ETC/security/pwquality.conf"
  corporate configure_passwords
  [ "$status" -eq 0 ]
}

@test "indented password rules are all replaced" {
  write_system_auth '-password  [success=1 default=ignore]  pam_systemd_home.so
  password   required   pam_unix.so          try_first_pass nullok shadow
	password   optional   pam_permit.so'
  corporate 'configure_passwords && passwords_configured'
  [ "$status" -eq 0 ]
  [ "$(grep -c password "$ETC/pam.d/system-auth")" -eq 2 ]
  ! grep -q 'nullok' "$ETC/pam.d/system-auth"
}

@test "a password rule in capitals is noticed and refused" {
  write_system_auth "$STOCK_PASSWORDS
PASSWORD required pam_ldap.so"
  refuses
}

@test "a link in /etc hides the packaged drop-in, even when it is broken" {
  local etc_d="$ETC/security/pwquality.conf.d" lib_d="$MICROSOFT_CORPORATE_PAM_MODULES/pwquality.conf.d" target
  mkdir -p "$etc_d" "$lib_d"
  corporate configure_passwords
  [ "$status" -eq 0 ]
  printf 'enforcing = 0\n' >"$lib_d/50-site.conf"
  corporate passwords_configured
  [ "$status" -ne 0 ]
  for target in /dev/null "$TEST_ROOT/missing"; do
    ln -sfn "$target" "$etc_d/50-site.conf"
    corporate passwords_configured
    [ "$status" -eq 0 ]
  done
  # A rule that only the hidden file sets doesn't count either.
  printf 'minlen = 12\n' >"$lib_d/50-site.conf"
  sed -i '/^minlen/d' "$ETC/security/pwquality.conf"
  corporate passwords_configured
  [ "$status" -ne 0 ]
}

@test "a different rule in a drop-in file is not silently overridden" {
  mkdir -p "$ETC/security/pwquality.conf.d"
  printf 'minlen = 20\n' >"$ETC/security/pwquality.conf.d/50-site.conf"
  refuses
}

@test "without a password service the check still reaches Defender" {
  # The script runs dsreg through timeout, which needs a real command.
  stub_command dsreg 'exit 1'
  run bash -c '
    source "$SCRIPT"
    busctl() { return 1; }
    pacman() { return 1; }
    systemctl() { [[ "$*" == *mdatp* ]]; }
    mdatp() { echo true; }
    journalctl() { return 1; }
    check_corporate
  '
  [ "$status" -ne 0 ]
  [[ "$output" == *"KWallet has no wallet set up"* ]]
  [[ "$output" == *"This device isn"* ]]
  [[ "$output" == *"Unknown: Intune hasn"* ]]
  [[ "$output" == *"Defender is running, healthy and licensed"* ]]
}

@test "only a complete Intune report counts as compliant" {
  report_line() {
    printf 'Reporting status to Intune'
    for rule in "$@"; do printf ' id: "linux_passwordpolicy_minimum%s", compliance_state: %s, x { compliance_state: Unknown }' "${rule%=*}" "${rule#*=}"; done
    printf ' id: "linux_customcompliance_discoveryscript", compliance_state: Unknown'
  }
  local check='journalctl() { [[ "$*" == *_COMM=intune-agent* ]] && printf "%s\n" "$LINE"; }; FAILED=0; check_reported_passwords; exit $FAILED'
  LINE=$(report_line length=Compliant digits=Compliant lowercase=Compliant uppercase=Compliant symbols=Compliant) corporate "$check"
  [ "$status" -eq 0 ]
  [[ "$output" == *"all five password rules as compliant"* ]]
  LINE=$(report_line length=Compliant digits=Compliant) corporate "$check"
  [ "$status" -eq 0 ]
  [[ "$output" == *"left out some password rules: lowercase uppercase symbols"* ]]
  LINE=$(report_line length=NonCompliant digits=Compliant) corporate "$check"
  [ "$status" -ne 0 ]
  [[ "$output" == *"linux_passwordpolicy_minimumlength NonCompliant"* ]]
}

@test "a linked system-auth is never replaced" {
  mv "$ETC/pam.d/system-auth" "$ETC/real"
  ln -s ../real "$ETC/pam.d/system-auth"
  refuses
  [ -L "$ETC/pam.d/system-auth" ]
}

@test "the broker's name goes to the default wallet, and an existing login wallet is kept" {
  local call='busctl --user call org.freedesktop.secrets /org/freedesktop/secrets org.freedesktop.Secret.Service SetAlias so login /org/freedesktop/secrets/collection'
  corporate configure_wallet
  [ "$status" -eq 0 ]
  [ "$(cat "$CALLS")" = "$call/kdewallet" ]
  : >"$CALLS"
  WALLETS='"/org/freedesktop/secrets/collection/kdewallet" "/org/freedesktop/secrets/collection/login"' corporate configure_wallet
  [ "$status" -eq 0 ]
  [ "$(cat "$CALLS")" = "$call/login" ]
}

@test "a KWallet lookup that fails changes nothing and is reported" {
  local lookup
  for lookup in WALLETS=fails LOGIN_ALIAS= DEFAULT_ALIAS=; do
    (export "${lookup?}" && corporate configure_wallet &&
      [ "$status" -ne 0 ] && [ ! -s "$CALLS" ] && [[ "$output" == *"KWallet didn't answer"* ]])
  done
  # A machine that is already set up needs none of the other answers.
  LOGIN_ALIAS=/org/freedesktop/secrets/collection/kdewallet WALLETS=fails DEFAULT_ALIAS='' corporate configure_wallet
  [ "$status" -eq 0 ]
  [ ! -s "$CALLS" ]
  [ -z "$output" ]
}

@test "without a default wallet nothing is named and the next step is given" {
  # KWallet can name a default wallet that hasn't been created.
  for default in / /org/freedesktop/secrets/collection/kdewallet; do
    DEFAULT_ALIAS=$default WALLETS='' corporate configure_wallet
    [ "$status" -eq 0 ]
    [ ! -s "$CALLS" ]
    [[ "$output" == *"no default wallet yet"* ]]
  done
}

@test "an existing login name and other password services are left alone" {
  export WALLETS='"/org/freedesktop/secrets/collection/login"' LOGIN_ALIAS=/org/freedesktop/secrets/collection/kdewallet
  corporate configure_wallet
  [ "$status" -eq 0 ]
  [ ! -s "$CALLS" ]
  export LOGIN_ALIAS=/ OWNER=gnome-keyring-d
  corporate configure_wallet
  [ "$status" -eq 0 ]
  [ ! -s "$CALLS" ]
}

@test "the launcher is installed once and a different one is kept" {
  local launcher="$HOME/.local/share/applications/intune-portal.desktop"
  corporate 'command_exists() { false; }; install_launcher'
  [ "$status" -eq 0 ]
  cmp "$launcher" "$REPO_ROOT/tools/microsoft-corporate/intune-portal.desktop"
  printf 'mine\n' >"$launcher"
  corporate install_launcher
  [ "$status" -eq 0 ]
  [ "$(cat "$launcher")" = mine ]
  [[ "$output" == *"Leaving your own"* ]]
}

@test "the agent's drop-in is installed once, reloaded, and a different one is kept" {
  local override="$HOME/.config/systemd/user/intune-agent.service.d/os-release.conf"
  local step='systemctl() { printf "systemctl %s\n" "$*" >>"$CALLS"; }; install_agent_override'
  for _ in 1 2; do
    : >"$CALLS"
    corporate "$step"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ "$(cat "$CALLS")" = 'systemctl --user daemon-reload' ]
    [ "$(cat "$override")" = '[Service]
BindReadOnlyPaths=/opt/microsoft/intune/share/os-release:/etc/os-release' ]
  done
  printf 'mine\n' >"$override"
  corporate "$step"
  [ "$status" -eq 0 ]
  [ "$(cat "$override")" = mine ]
  [[ "$output" == *"Leaving your own"* ]]
}

@test "only an override of /etc/os-release counts for background check-ins" {
  local check='systemctl() { [[ "$*" == "--user show "*intune-agent.service ]] && printf "%s\n" "$PATHS"; }; agent_override_active'
  local packaged=/opt/microsoft/intune/share/os-release:/usr/lib/os-release:rbind
  local ours=/opt/microsoft/intune/share/os-release:/etc/os-release paths
  for paths in "" "$packaged" "$packaged /opt/local/os-release:/etc/os-release:rbind" "$packaged $ours.backup:rbind" "$packaged /mnt$ours:rbind"; do
    PATHS="$paths" corporate "$check"
    [ "$status" -ne 0 ]
  done
  for paths in "$packaged $ours:rbind" "$ours:rbind $packaged" "$ours"; do
    PATHS="$paths" corporate "$check"
    [ "$status" -eq 0 ]
  done
  # A file of its own, as on CachyOS, isn't reached by the package's override.
  printf 'ID=cachyos\n' >"$ETC/os-release"
  PATHS="$packaged" corporate "$check"
  [ "$status" -ne 0 ]
  # Arch's link is, but only while the package's override is there.
  ln -sf ../usr/lib/os-release "$ETC/os-release"
  PATHS="$packaged" corporate "$check"
  [ "$status" -eq 0 ]
  PATHS="/opt/local/os-release:/usr/lib/os-release:rbind" corporate "$check"
  [ "$status" -ne 0 ]
}

@test "the advice for background check-ins fits what setup would do" {
  local check='agent_override_active() { false; }; FAILED=0; check_agent_override; exit $FAILED'
  # The file goes where the user's systemd looks for it.
  export XDG_CONFIG_HOME="$TEST_ROOT/config"
  local override="$XDG_CONFIG_HOME/systemd/user/intune-agent.service.d/os-release.conf"
  corporate "$check"
  [ "$status" -ne 0 ]
  [[ "$output" == *"run make microsoft-corporate"* ]]
  corporate 'systemctl() { :; }; install_agent_override'
  [ -f "$override" ]
  corporate "$check"
  [[ "$output" == *"run make microsoft-corporate"* ]]
  # Setup keeps a different file, so running it again wouldn't help.
  printf '[Service]\nNice=5\n' >"$override"
  corporate "$check"
  [ "$status" -ne 0 ]
  [[ "$output" != *"run make microsoft-corporate"* ]]
  [[ "$output" == *"to your own $override"* ]]
}

@test "the broker is built only when the installed one is older" {
  local setup='
    vercmp() { [[ "$1" == "$2"* ]] && echo 0 && return; [[ "$(printf "%s\n%s\n" "$1" "$2" | sort -V | head -n 1)" == "$1" ]] && echo -1 || echo 1; }
    pacman() { [[ -n "$HAVE" ]] && echo "microsoft-identity-broker-bin $HAVE"; }
    makepkg() { echo "makepkg $*" >>"$CALLS"; [[ -f PKGBUILD && -f microsoft-identity-broker-bin.install ]] && touch microsoft-identity-broker-bin-3.0.4-1-x86_64.pkg.tar.zst; }
    install_broker'
  for have in 3.0.4-1 3.1.0-1; do
    HAVE=$have corporate "$setup"
    [ "$status" -eq 0 ]
    [ ! -s "$CALLS" ]
  done
  for have in "" 3.0.2-1; do
    : >"$CALLS"
    HAVE=$have corporate "$setup"
    [ "$status" -eq 0 ]
    grep -q '^makepkg' "$CALLS"
    grep -q '^sudo pacman -U .*microsoft-identity-broker-bin-3.0.4-1' "$CALLS"
    [ -f "$HOME/.local/share/intune-rollback/microsoft-identity-broker-bin-3.0.4-1-x86_64.pkg.tar.zst" ]
  done
}

@test "the vendored broker recipe is checksummed and comes from Microsoft" {
  local recipe="$REPO_ROOT/tools/microsoft-corporate/microsoft-identity-broker-bin/PKGBUILD"
  grep -q '^pkgver=3.0.4$' "$recipe"
  grep -q '^url="https://packages.microsoft.com/' "$recipe"
  grep -q "^sha256sums=('c1f77d2098eefd3bfdb0da9399c6b927cfe74aedac8168ee320a2fcd43d8705a')$" "$recipe"
  ! grep -q SKIP "$recipe"
}

@test "only an Arch work machine outside WSL is touched, and dot-install never runs it" {
  local gate='detect_os() { OS=$WANT; }; for step in apply check; do eval "${step}_corporate() { echo ran >>\"\$CALLS\"; }"; done; main --apply; exit $?'
  WANT=Arch corporate "$gate"
  [ "$status" -eq 0 ]
  [ "$(cat "$CALLS")" = ran ]
  : >"$CALLS"
  for os in macOS Ubuntu Debian WSL AzureLinux; do
    WANT=$os corporate "$gate"
    [ "$status" -ne 0 ]
  done
  WSL_DISTRO_NAME=Arch WANT=Arch corporate "$gate"
  [ "$status" -ne 0 ]
  printf 'personal\n' >"$HOME/.dotfiles-profile"
  WANT=Arch corporate "$gate"
  [ "$status" -ne 0 ]
  [ ! -s "$CALLS" ]
  ! grep -rn 'microsoft-corporate' "$REPO_ROOT"/bin "$REPO_ROOT"/work/*.sh "$REPO_ROOT"/libexec
}

@test "one failed step doesn't stop the others and is reported" {
  corporate 'for step in install_packages install_broker install_agent_override setup_intune install_launcher configure_wallet install_defender; do eval "$step() { echo $step >>\"\$CALLS\"; }"; done
    configure_passwords() { return 1; }; apply_corporate; exit $?'
  [ "$status" -ne 0 ]
  [[ "$output" == *"configure_passwords did not finish"* ]]
  [ "$(tail -n 1 "$CALLS")" = install_defender ]
  # The AUR's older broker must not be installed first.
  [ "$(grep -n install_broker "$CALLS" | cut -d: -f1)" -lt "$(grep -n setup_intune "$CALLS" | cut -d: -f1)" ]
  # Setup starts the agent's timer, so the override must be there already.
  [ "$(grep -n install_agent_override "$CALLS" | cut -d: -f1)" -lt "$(grep -n setup_intune "$CALLS" | cut -d: -f1)" ]
}

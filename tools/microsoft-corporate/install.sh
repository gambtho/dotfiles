#!/usr/bin/env bash
# Opt-in: what an organization's Intune policy needs beyond the basic setup in
# work/intune.sh, on an Arch or CachyOS work machine. Nothing else runs this;
# `make microsoft-corporate` does. It:
#   builds the identity broker 3.0.4, for security key sign-in;
#   adds an Intune launcher that starts the Portal with the os-release file the
#     Intune package ships;
#   gives Intune's background check-ins that same file;
#   enforces the password rules in PAM, in the file Intune reads;
#   gives KWallet's default wallet the name the broker looks for, "login";
#   installs Microsoft Defender for Endpoint.
# Signing in, enrolling, creating a wallet and onboarding Defender stay manual.
#
# --check reads only and never prints account or device details. --apply uses
# sudo for packages, services and /etc, and backs up each /etc file it changes.
set -euo pipefail

CORPORATE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=work/intune.sh
source "$CORPORATE_DIR/../../work/intune.sh"

BROKER=microsoft-identity-broker-bin
LAUNCHER="$HOME/.local/share/applications/intune-portal.desktop"
AGENT_OVERRIDE="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/intune-agent.service.d/os-release.conf"
# Tests replace these system paths.
ETC="${MICROSOFT_CORPORATE_ETC:-/etc}"
PAM_MODULES="${MICROSOFT_CORPORATE_PAM_MODULES:-/usr/lib/security}"
PASSWORD_RULES=("minlen 12" "dcredit -1" "lcredit -1" "ucredit -1" "ocredit -1")
SECRETS=(org.freedesktop.secrets /org/freedesktop/secrets org.freedesktop.Secret.Service)
LOGIN_WALLET=/org/freedesktop/secrets/collection/login

# ── Packages ─────────────────────────────────────────────────────────────────

broker_wanted() { sed -n 's/^pkgver=//p' "$CORPORATE_DIR/$BROKER/PKGBUILD"; }

broker_is_current() {
  local installed
  installed=$(pacman -Q -- "$BROKER" 2>/dev/null) || return 1
  (($(vercmp "${installed##* }" "$(broker_wanted)") >= 0))
}

# Anything as new as the recipe is kept, so the AUR's package takes over once it
# catches up. makepkg checks the download against the recipe's SHA256.
install_broker() {
  local build package keep="$HOME/.local/share/intune-rollback"
  if broker_is_current; then
    return 0
  fi
  build=$(mktemp -d) || return
  cp "$CORPORATE_DIR/$BROKER"/* "$build/" || return
  # The system PATH keeps mise's shims out of the build.
  (cd "$build" && PATH=/usr/local/bin:/usr/bin:/bin makepkg --syncdeps --noconfirm) || return
  package=$(find "$build" -maxdepth 1 -name "$BROKER-*.pkg.tar*" ! -name '*.sig' | head -n 1)
  [[ -n "$package" ]] || return
  sudo pacman -U --noconfirm -- "$package" || return
  mkdir -p "$keep" && cp "$package" "$keep/" && log_info "Kept a copy of the broker package in $keep"
}

install_packages() {
  local package
  for package in libfido2 libpwquality libsecret webkit2gtk-4.1 xdg-utils desktop-file-utils; do
    install_arch_aur_package "$package" || return
  done
}

# ── Intune launcher ──────────────────────────────────────────────────────────

# The package gives its bundled os-release to the Intune services only, so the
# Portal itself reports no supported system and enrollment fails with HTTP 400.
install_launcher() {
  if [[ ! -e "$LAUNCHER" && ! -L "$LAUNCHER" ]]; then
    install -Dm644 "$CORPORATE_DIR/intune-portal.desktop" "$LAUNCHER" || return
    if command_exists kbuildsycoca6; then
      kbuildsycoca6 --noincremental >/dev/null 2>&1 || true
    fi
  elif ! cmp -s "$CORPORATE_DIR/intune-portal.desktop" "$LAUNCHER"; then
    log_warning "Leaving your own $LAUNCHER unchanged; compare it with $CORPORATE_DIR/intune-portal.desktop."
  fi
}

# ── Background check-ins ─────────────────────────────────────────────────────

# The package replaces only /usr/lib/os-release for the agent. That is enough on
# Arch, where /etc/os-release links to it, but CachyOS makes that a file of its
# own, so the agent reports "cachyos" with no version and gets HTTP 400. The
# drop-in covers both files for the agent alone; the system's stay as they are.
install_agent_override() {
  if [[ ! -e "$AGENT_OVERRIDE" && ! -L "$AGENT_OVERRIDE" ]]; then
    install -Dm644 "$CORPORATE_DIR/intune-agent-os-release.conf" "$AGENT_OVERRIDE" || return
  elif ! cmp -s "$CORPORATE_DIR/intune-agent-os-release.conf" "$AGENT_OVERRIDE"; then
    log_warning "Leaving your own $AGENT_OVERRIDE unchanged; compare it with $CORPORATE_DIR/intune-agent-os-release.conf."
  fi
  systemctl --user daemon-reload
}

# What systemd has loaded for the next check-in, whichever file sets it: exactly
# the package's file over /etc/os-release, with or without mount flags after it.
# Where that is Arch's link, the package's own override already reaches it.
agent_override_active() {
  local paths bind=/opt/microsoft/intune/share/os-release
  paths=$(systemctl --user show --property=BindReadOnlyPaths --value intune-agent.service 2>/dev/null) || return 1
  if [[ " $paths " == *" $bind:/etc/os-release"[\ :]* ]]; then
    return 0
  fi
  case "$(readlink "$ETC/os-release")" in
    ../usr/lib/os-release | /usr/lib/os-release) [[ " $paths " == *" $bind:/usr/lib/os-release"[\ :]* ]] ;;
    *) return 1 ;;
  esac
}

check_agent_override() {
  local fix="run make microsoft-corporate"
  if agent_override_active; then
    log_success "Background check-ins are set to use the Intune package's os-release file"
    return 0
  fi
  # Setup keeps a different file, so running it again wouldn't help.
  if [[ -e "$AGENT_OVERRIDE" || -L "$AGENT_OVERRIDE" ]] && ! cmp -s "$CORPORATE_DIR/intune-agent-os-release.conf" "$AGENT_OVERRIDE"; then
    fix="add the lines in $CORPORATE_DIR/intune-agent-os-release.conf to your own $AGENT_OVERRIDE, then run systemctl --user daemon-reload"
  fi
  log_warning "Background check-ins aren't set to use the Intune package's os-release file, so Intune can reject them; $fix"
  FAILED=1
}

# ── Password rules ───────────────────────────────────────────────────────────

# A PAM file's rules, without comments, blank lines or column spacing.
pam_rules() { awk '!/^[[:space:]]*(#|$)/ { $1 = $1; print }' "$1"; }

password_rules() { pam_rules "$1" | grep -iE '^-?password ' || true; }

other_rules() { pam_rules "$1" | grep -viE '^-?password ' || true; }

STOCK_PASSWORD_RULES='-password [success=1 default=ignore] pam_systemd_home.so
password required pam_unix.so try_first_pass nullok shadow
password optional pam_permit.so'

# The files libpwquality reads, in its order: drop-ins by name, where one in /etc
# hides the same name in /usr/lib, even as a broken link, then the main file. The
# library doesn't skip names that start with a dot.
pwquality_files() {
  local name dir file
  (shopt -s dotglob && printf '%s\n' "$ETC/security/pwquality.conf.d"/*.conf "$PAM_MODULES/pwquality.conf.d"/*.conf) |
    sed 's|.*/||' | LC_ALL=C sort -u | while IFS= read -r name; do
      for dir in "$ETC/security" "$PAM_MODULES"; do
        file="$dir/pwquality.conf.d/$name"
        if [[ -e "$file" || -L "$file" ]]; then
          [[ ! -e "$file" ]] || printf '%s\n' "$file"
          break
        fi
      done
    done
  printf '%s\n' "$ETC/security/pwquality.conf"
}

# The value a setting really has; the last one read wins.
pwquality_value() {
  local file files=()
  while IFS= read -r file; do files+=("$file"); done < <(pwquality_files)
  # Like the library, count every kind of whitespace, such as a Windows line ending.
  awk -v key="$1" '{ sub(/#.*/, ""); sub(/=/, " "); gsub(/[[:space:]]+/, " "); gsub(/^ | $/, "") }
    tolower($1) == key { value = substr($0, length($1) + 2) }
    END { print value }' "${files[@]}"
}

# With enforcing set to zero, PAM only warns about a weak password. Anything but
# a plain nonzero number is refused too, rather than guessed at.
passwords_enforced() {
  local value
  value=$(pwquality_value enforcing) || return
  [[ -z "$value" || ("$value" =~ ^[0-9]+$ && ! "$value" =~ ^0+$) ]]
}

# Replace a system file in one step, so PAM never sees half of it. The caller has
# already checked what the file contains. Backups from one run share a time.
replace_system_file() {
  local new="$1" file="$2" time="$3"
  if [[ -e "$file" ]]; then
    sudo cp -p -- "$file" "$file.dotfiles-backup-$time" || return
  else
    log_info "Creating $file, which didn't exist before"
  fi
  sudo install -m 644 -- "$new" "$file.dotfiles-new" && sudo mv -f -- "$file.dotfiles-new" "$file"
}

# Intune reads /etc/pam.d/common-password, a Debian file Arch doesn't have, so
# the rules go there and system-auth includes it. Everything is checked before
# anything is written: a wrong guess here could stop password changes.
configure_passwords() {
  local common="$ETC/pam.d/common-password" auth="$ETC/pam.d/system-auth" quality="$ETC/security/pwquality.conf"
  local file rule current work time add_common=true edit_auth=true missing=()

  for file in "$auth" "$quality" "$PAM_MODULES/pam_pwquality.so"; do
    if [[ ! -f "$file" ]]; then
      log_warning "$file is missing; password settings were not changed."
      return 1
    fi
  done
  for file in "$common" "$auth" "$quality"; do
    if [[ -L "$file" ]]; then
      log_warning "$file is a link; password settings were not changed."
      return 1
    fi
  done
  if [[ -e "$common" ]]; then
    if [[ "$(pam_rules "$common")" != "$(pam_rules "$CORPORATE_DIR/common-password.pam")" ]]; then
      log_warning "$common has other rules; password settings were not changed."
      return 1
    fi
    add_common=false
  fi
  case "$(password_rules "$auth")" in
    "password include common-password") edit_auth=false ;;
    "$STOCK_PASSWORD_RULES") ;;
    *)
      log_warning "The password rules in $auth aren't Arch's own; password settings were not changed."
      return 1
      ;;
  esac
  if ! passwords_enforced; then
    log_warning "libpwquality's 'enforcing' setting doesn't clearly refuse weak passwords; password settings were not changed."
    return 1
  fi
  for rule in "${PASSWORD_RULES[@]}"; do
    current=$(pwquality_value "${rule% *}") || return
    if [[ -z "$current" ]]; then
      missing+=("${rule% *} = ${rule#* }")
    elif [[ "$current" != "${rule#* }" ]]; then
      log_warning "libpwquality's settings have ${rule% *} at $current, not ${rule#* }; password settings were not changed."
      return 1
    fi
  done

  work=$(mktemp -d) || return
  if [[ "$edit_auth" == true ]]; then
    # Only the password rules change; every other line stays as it was.
    awk '/^[[:space:]]*-?password[[:space:]]/ { if (!done++) print "password   include                     common-password"; next } { print }' \
      "$auth" >"$work/auth" || return
    if [[ "$(password_rules "$work/auth")" != "password include common-password" ||
      "$(other_rules "$work/auth")" != "$(other_rules "$auth")" ]]; then
      log_warning "Couldn't work out a safe change to $auth; password settings were not changed."
      return 1
    fi
  fi
  time=$(date +%Y%m%d-%H%M%S)
  if ((${#missing[@]})); then
    { cat "$quality" && printf '\n# Added by dotfiles: tools/microsoft-corporate\n' && printf '%s\n' "${missing[@]}"; } >"$work/quality" || return
    replace_system_file "$work/quality" "$quality" "$time" || return
  fi
  if [[ "$add_common" == true ]]; then
    replace_system_file "$CORPORATE_DIR/common-password.pam" "$common" "$time" || return
  fi
  if [[ "$edit_auth" == true ]]; then
    replace_system_file "$work/auth" "$auth" "$time" || return
  fi
}

passwords_configured() {
  local rule
  [[ -r "$ETC/pam.d/common-password" && -r "$ETC/pam.d/system-auth" && -r "$ETC/security/pwquality.conf" ]] || return 1
  [[ "$(pam_rules "$ETC/pam.d/common-password")" == "$(pam_rules "$CORPORATE_DIR/common-password.pam")" ]] || return 1
  [[ "$(password_rules "$ETC/pam.d/system-auth")" == "password include common-password" ]] || return 1
  # Without this module, PAM can't apply the rules at all.
  [[ -f "$PAM_MODULES/pam_pwquality.so" ]] || return 1
  passwords_enforced || return 1
  for rule in "${PASSWORD_RULES[@]}"; do
    [[ "$(pwquality_value "${rule% *}")" == "${rule#* }" ]] || return 1
  done
}

# ── KWallet ──────────────────────────────────────────────────────────────────

# Prints nothing when there is no password service, so the check can carry on.
wallet_alias() {
  busctl --user call "${SECRETS[@]}" ReadAlias s "$1" 2>/dev/null | sed -n 's/^o "\(.*\)"$/\1/p' || true
}

# The broker saves its sign-in in whichever wallet is named "login", a name
# KWallet doesn't have by default. Give it to the default wallet: that one opens
# at sign-in, while a separate wallet asks for its passphrase every time. One that
# already exists is kept, because it may hold a sign-in.
configure_wallet() {
  local wallet=$LOGIN_WALLET wallets login default
  if [[ "$(busctl --user --acquired list 2>/dev/null | awk '$1 == "org.freedesktop.secrets" { print $3 }')" != ksecretd ]]; then
    log_warning "KWallet isn't handling saved passwords in this session, so the broker's wallet was not set up."
    return 0
  fi
  login=$(wallet_alias login)
  if [[ "$login" == /org/* ]]; then
    return 0
  fi
  # A lookup that failed must not pass for a missing wallet: the name could then
  # move away from the wallet that holds the sign-in. An unset name reads as "/".
  wallets=$(busctl --user get-property "${SECRETS[@]}" Collections 2>/dev/null) || wallets=""
  default=$(wallet_alias default)
  if [[ "$wallets" != "ao "* || "$login" != / || "$default" != /* ]]; then
    log_warning "KWallet didn't answer, so the broker's wallet was not changed. Run make microsoft-corporate again."
    return 1
  fi
  if [[ "$wallets" != *"\"$wallet\""* ]]; then
    wallet=$default
    if [[ "$wallets" != *"\"$wallet\""* ]]; then
      log_warning "KWallet has no default wallet yet. Create one named 'kdewallet' in KWalletManager with your sign-in password, then run make microsoft-corporate again."
      return 0
    fi
  fi
  busctl --user call "${SECRETS[@]}" SetAlias so login "$wallet" >/dev/null
}

# ── Defender ─────────────────────────────────────────────────────────────────

defender() { mdatp health --field "$1" 2>/dev/null | tail -n 1 | tr -d '"'; }

install_defender() {
  install_arch_aur_package mdatp-bin || return
  pacman -Q -- mdatp-bin >/dev/null 2>&1 || return 0
  sudo systemctl daemon-reload || return
  sudo systemctl enable --now mdatp.service
}

# ── Check ────────────────────────────────────────────────────────────────────

FAILED=0
report() {
  local ok="$1" good="$2" bad="$3"
  if [[ "$ok" == 0 ]]; then
    log_success "$good"
  else
    log_warning "$bad"
    FAILED=1
  fi
}

# The password rules in the last check-in that Intune's own programs logged, each
# with its first state, the device's own result.
reported_passwords() {
  journalctl --user -b --no-pager _COMM=intune-agent _COMM=intune-portal 2>/dev/null | grep 'Reporting status to Intune' | tail -n 1 |
    grep -oE '"linux_[^"]*"|compliance_state: [A-Za-z]+' |
    awk '/^"/ { rule = ($0 ~ /passwordpolicy/) ? $0 : ""; next } rule { gsub(/"/, "", rule); print rule, $2; rule = "" }' || true
}

# This is what the device reported, not the organization's decision about it.
check_reported_passwords() {
  local reported rule failing absent=""
  reported=$(reported_passwords)
  if [[ -z "$reported" ]]; then
    log_info "Unknown: Intune hasn't reported its password rules since this restart"
    return 0
  fi
  if failing=$(grep -v ' Compliant$' <<<"$reported"); then
    log_warning "Intune last reported a password rule as not compliant: ${failing//$'\n'/, }"
    FAILED=1
    return 0
  fi
  for rule in length digits lowercase uppercase symbols; do
    grep -q "passwordpolicy_minimum$rule " <<<"$reported" || absent+=" $rule"
  done
  if [[ -n "$absent" ]]; then
    log_info "Unknown: Intune's last report left out some password rules:$absent"
  else
    log_success "Intune last reported all five password rules as compliant; the Portal shows the final decision"
  fi
}

check_corporate() {
  local ok registration default login real_time

  ok=0 && { broker_is_current || ok=1; }
  report "$ok" "The identity broker supports security keys" "The identity broker is missing or older than $(broker_wanted)"

  check_intune || FAILED=1

  ok=0 && { cmp -s "$CORPORATE_DIR/intune-portal.desktop" "$LAUNCHER" || ok=1; }
  report "$ok" "The Intune launcher is installed" "The Intune launcher is missing or different: $LAUNCHER"

  check_agent_override

  ok=0 && { passwords_configured || ok=1; }
  report "$ok" "The password rules are enforced for regular accounts (systemd-homed accounts have their own)" "The password rules are not fully set up"

  default=$(wallet_alias default)
  login=$(wallet_alias login)
  ok=0 && { [[ "$login" == /org/* ]] || ok=1; }
  report "$ok" "The broker saves its sign-in in KWallet's ${login##*/} wallet (default wallet: ${default##*/})" "KWallet has no wallet set up for the broker"
  if [[ "$ok" == 0 ]]; then
    ok=0
    [[ "$(busctl --user get-property "${SECRETS[0]}" "$login" org.freedesktop.Secret.Collection Locked 2>/dev/null)" == "b false" ]] || ok=1
    report "$ok" "The broker's wallet is unlocked" "The broker's wallet is locked; Intune can't check in until you unlock it"
  fi

  registration=$(timeout 20 dsreg --status 2>/dev/null) || registration=""
  ok=0 && { grep -Eq 'Device Registration Status *: *Registered' <<<"$registration" && grep -Eq 'PRT Present *: *YES' <<<"$registration" || ok=1; }
  report "$ok" "This device is registered and signed in" "This device isn't registered, or its sign-in is missing; open Microsoft Intune"

  check_reported_passwords

  ok=0 && { systemctl is-active --quiet mdatp.service && [[ "$(defender healthy)" == true && "$(defender licensed)" == true ]] || ok=1; }
  report "$ok" "Defender is running, healthy and licensed" "Defender isn't running, healthy and licensed; it needs your organization's onboarding package"
  if [[ "$ok" == 0 ]]; then
    real_time=$(defender real_time_protection_enabled)
    log_info "Defender real-time protection: $real_time; passive mode: $(defender passive_mode_enabled)"
  fi
  return "$FAILED"
}

# ── Main ─────────────────────────────────────────────────────────────────────

apply_corporate() {
  local step status=0
  if ((EUID == 0)); then
    printf 'Run this as your own user, not root.\n' >&2
    return 1
  fi
  # The broker comes first: the basic setup would install the AUR's older one. That
  # setup also starts the agent's timer, so the agent's override goes before it.
  for step in install_packages install_broker install_agent_override setup_intune install_launcher configure_passwords configure_wallet install_defender; do
    if ! "$step"; then
      log_warning "$step did not finish."
      status=1
    fi
  done
  log_info "Still yours to do: sign in and enroll in Microsoft Intune, and run your organization's Defender onboarding script."
  log_info "Then check everything with: make microsoft-corporate-check"
  return "$status"
}

main() {
  if [[ $# -ne 1 || ("$1" != --check && "$1" != --apply) ]]; then
    printf 'Usage: tools/microsoft-corporate/install.sh --check | --apply\n' >&2
    return 2
  fi
  detect_os
  if ! intune_applies; then
    printf 'This is only for Arch machines with the work profile, not WSL. Nothing was changed.\n' >&2
    return 1
  fi
  "${1#--}_corporate"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi

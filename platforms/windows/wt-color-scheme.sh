#!/usr/bin/env bash
# platforms/windows/wt-color-scheme.sh
#
# Install the Tokyo Night color scheme into Windows Terminal and make it the
# default for every profile.
#
# Why this exists: Windows Terminal ships no Tokyo Night built-in, and an
# unconfigured install falls back to Campbell. Neovim's tokyonight-night then looks
# deliberate while the surrounding terminal does not. This closes that gap so
# the whole terminal reads as one palette.
#
# Run from inside WSL.
#
# Usage:
#   ./wt-color-scheme.sh                      # install and set as default
#   ./wt-color-scheme.sh --dry-run            # print the diff, write nothing
#   ./wt-color-scheme.sh --check              # exit 0 if applied, 1 if not
#   ./wt-color-scheme.sh --win-user '<windows-user>'  # skip Windows-user discovery
#
# Idempotent: the scheme is matched by name, so re-runs replace it in place
# rather than appending duplicates.
#
# Profiles that set their own "colorScheme" are left alone -- an explicit
# per-profile choice outranks the default. The "Tmux" profile is one of these.
#
# Windows user: only directories under /mnt/c/Users that hold a Windows Terminal
# settings.json count, which skips service accounts (Entra/AzureAD, WSI, the
# Codex sandbox). A single match is used automatically. For several, pick with
# --win-user or $WT_WINDOWS_USER (read by the profiles script too). Only when
# neither is supplied *and* stdin is a terminal does this prompt. A
# non-interactive run fails with that instruction rather than tripping over the
# unset variable `select` leaves behind, which is what lets bin/dot-install call
# this unattended.
#
# Testing hooks: WT_SETTINGS_PATH overrides settings.json discovery, and
# WT_USERS_ROOT replaces /mnt/c/Users.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"

source "$SCRIPT_DIR/../../libexec/common.sh"

info() { log_info "$*"; }
ok() { log_success "$*"; }
warn() { log_warning "$*"; }
die() {
  log_error "$*"
  exit 1
}
dim() { printf '%s\n' "$*"; }

publish_settings() {
  local merged=$1 destination=$2 backup stage mode

  backup=$(next_backup_path "$destination") || return 1
  stage=$(mktemp "${destination}.stage.XXXXXX") || return 1
  if ! cp -- "$merged" "$stage"; then
    rm -f -- "$stage"
    return 1
  fi
  if mode=$(stat -c '%a' "$destination" 2>/dev/null); then
    chmod "$mode" -- "$stage" || true
  fi
  if ! cp -p -- "$destination" "$backup"; then
    rm -f -- "$stage"
    return 1
  fi
  if ! mv -- "$stage" "$destination"; then
    rm -f -- "$stage"
    return 1
  fi
}

SCHEME_FILE="$SCRIPT_DIR/tokyo-night.wt-scheme.json"
SCHEME_NAME="Tokyo Night"

DRY_RUN=0
CHECK_ONLY=0
# Seeded from the environment so --win-user can override it below. Same
# variable name the profiles script uses, so one export covers both.
WIN_USER_CHOICE="${WT_WINDOWS_USER:-}"

# A Windows username is neither empty nor option-like, and accepting either
# silently loses the flag that followed: `--win-user --check` took --check as
# the username and then *wrote* settings.json instead of checking it. An empty
# value is just as quiet -- it falls through to discovery as if the flag were
# never passed.
validate_win_user() {
  [[ -n "$1" && "$1" != -* ]] || die "--win-user requires a value."
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --check) CHECK_ONLY=1 ;;
    --win-user)
      [[ $# -ge 2 ]] || die "--win-user requires a value."
      validate_win_user "$2"
      WIN_USER_CHOICE="$2"
      shift
      ;;
    --win-user=*)
      validate_win_user "${1#*=}"
      WIN_USER_CHOICE="${1#*=}"
      ;;
    -h | --help)
      # Print the leading comment block rather than a hardcoded line range:
      # the range silently starts truncating the help the first time anyone
      # adds a line to the header.
      awk 'NR > 1 && /^#/ { print; next } NR > 1 { exit }' "${BASH_SOURCE[0]}"
      exit 0
      ;;
    *) die "Unknown argument: $1" ;;
  esac
  shift
done

command -v jq >/dev/null || die "jq is required (sudo apt install jq)."
[[ -f "$SCHEME_FILE" ]] || die "Missing scheme file: $SCHEME_FILE"

# ── Locate settings.json ──────────────────────────────────────────────────────
# Only WT_SETTINGS_PATH is honored here. Unlike the profiles script this needs
# no Windows username or WSL distro, so there is no all-three rule to enforce.
if [[ -n "${WT_SETTINGS_PATH:-}" ]]; then
  SETTINGS="$WT_SETTINGS_PATH"
  [[ -f "$SETTINGS" ]] || die "WT_SETTINGS_PATH does not exist: $SETTINGS"
else
  # Service-launched terminals may not inherit WSL_DISTRO_NAME.
  detect_os
  [[ "$OS" == WSL ]] || die "Not inside WSL. Run this from a WSL shell."

  USERS_ROOT="${WT_USERS_ROOT:-/mnt/c/Users}"

  # Print the user's Windows Terminal settings.json, or fail if there is none.
  # A service account's unreadable profile counts as having none.
  find_settings() {
    local app_data="$USERS_ROOT/$1/AppData/Local" candidate
    for candidate in \
      "$app_data/Packages/Microsoft.WindowsTerminal_8wekyb3d8bbwe/LocalState/settings.json" \
      "$app_data/Packages/Microsoft.WindowsTerminalPreview_8wekyb3d8bbwe/LocalState/settings.json" \
      "$app_data/Microsoft/Windows Terminal/settings.json"; do
      if [[ -f "$candidate" ]]; then
        printf '%s\n' "$candidate"
        return 0
      fi
    done
    return 1
  }

  if [[ -n "$WIN_USER_CHOICE" ]]; then
    WIN_USER="$WIN_USER_CHOICE"
    [[ -d "$USERS_ROOT/$WIN_USER" ]] ||
      die "No such Windows user directory: $USERS_ROOT/$WIN_USER"
  else
    declare -a CANDIDATES=()
    while IFS= read -r -d '' name; do
      if find_settings "$name" >/dev/null; then CANDIDATES+=("$name"); fi
    done < <(
      find "$USERS_ROOT" -mindepth 1 -maxdepth 1 -type d \
        -not -iname Public -not -iname Default -not -iname 'Default User' -not -iname 'All Users' \
        -printf '%f\0' 2>/dev/null
    )
    [[ ${#CANDIDATES[@]} -gt 0 ]] || die "No Windows user with a Windows Terminal settings.json found under $USERS_ROOT."
    if [[ ${#CANDIDATES[@]} -eq 1 ]]; then
      WIN_USER="${CANDIDATES[0]}"
    elif [[ ! -t 0 ]]; then
      # `select` on a closed stdin returns immediately without assigning, and
      # under `set -u` the next expansion of WIN_USER aborts with an unbound
      # variable -- an error that says nothing about the actual problem. Fail
      # here instead, naming the choices and the flag that resolves them.
      die "Multiple Windows users found (${CANDIDATES[*]}). Re-run with --win-user NAME or set \$WT_WINDOWS_USER; stdin is not a terminal, so there is nothing to prompt."
    else
      echo "Multiple Windows users found:"
      select WIN_USER in "${CANDIDATES[@]}"; do [[ -n "$WIN_USER" ]] && break; done
      # A bare EOF (ctrl-D) at the prompt breaks the loop with WIN_USER unset.
      [[ -n "${WIN_USER:-}" ]] || die "No Windows user selected."
    fi
  fi

  SETTINGS="$(find_settings "$WIN_USER")" ||
    die "Could not find Windows Terminal settings.json for user $WIN_USER."
fi

info "settings.json: $SETTINGS"

# ── Merge ────────────────────────────────────────────────────────────────────
# Windows Terminal tolerates JSONC, but a settings.json it has written itself is
# plain JSON. jq would reject comments, so a comment-bearing file is refused
# rather than silently mangled.
if ! jq -e . "$SETTINGS" >/dev/null 2>&1; then
  die "settings.json is not plain JSON (comments?). Refusing to rewrite it: $SETTINGS"
fi

MERGED="$(mktemp)"
trap 'rm -f -- "$MERGED"' EXIT

jq --slurpfile scheme "$SCHEME_FILE" --arg name "$SCHEME_NAME" '
  # Drop every entry carrying this name, then append exactly one. Replacing in
  # place would preserve duplicates: settings.json can already hold two entries
  # named "Tokyo Night" (hand-edited, or merged from two sources), and Windows
  # Terminal picking between them is not something to leave to chance. Other
  # schemes keep their order.
  .schemes = (((.schemes // []) | map(select(.name != $name))) + [$scheme[0]])
  # Default for every profile that has not chosen its own.
  | .profiles.defaults = ((.profiles.defaults // {}) + {colorScheme: $name})
' "$SETTINGS" >"$MERGED"

jq -e . "$MERGED" >/dev/null || die "Refusing to publish: merged settings are not valid JSON."

# Compare semantically, not byte-for-byte. jq reformats the whole document --
# indentation and key order -- so `cmp` against a hand-edited or
# Windows-Terminal-written settings.json reports a difference even when the
# scheme and the default are already exactly right, and the script would
# rewrite the file (and cut a backup) on every single run.
#
# `any` would also be wrong here for the duplicate case above: it reports
# "already applied" while a second entry of the same name is still present, so
# the normalisation would never run. Require exactly one.
already_applied() {
  jq -e --slurpfile scheme "$SCHEME_FILE" --arg name "$SCHEME_NAME" '
    (((.schemes // []) | map(select(.name == $name))) == [$scheme[0]])
    and (.profiles.defaults.colorScheme? == $name)
  ' "$SETTINGS" >/dev/null 2>&1
}

if already_applied; then
  ok "Already applied: \"$SCHEME_NAME\" is installed and is the profile default."
  exit 0
fi

if [[ "$CHECK_ONLY" -eq 1 ]]; then
  warn "Not applied: \"$SCHEME_NAME\" is missing or is not the profile default."
  exit 1
fi

if [[ "$DRY_RUN" -eq 1 ]]; then
  info "Dry run -- would write:"
  diff -u "$SETTINGS" "$MERGED" || true
  exit 0
fi

publish_settings "$MERGED" "$SETTINGS" || die "Failed to publish settings.json."
ok "Applied \"$SCHEME_NAME\" and set it as the default for all profiles."
dim "Windows Terminal reloads settings.json automatically."

# Profiles with an explicit colorScheme keep it. Name them so the result is not
# a surprise when one tab still looks different.
OVERRIDES="$(jq -r --arg name "$SCHEME_NAME" '
  [.profiles.list[]? | select(.colorScheme? and .colorScheme != $name) | .name] | join(", ")
' "$SETTINGS")"
if [[ -n "$OVERRIDES" ]]; then
  dim "Profiles keeping their own scheme: $OVERRIDES"
fi

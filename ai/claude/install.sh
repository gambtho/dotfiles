#!/usr/bin/env bash
# Converge Claude Code and the gambtho-skills plugin to their repository pins.
#
# The same tag is pinned for Pi in ai/pi/settings.json; `make skills-pin`
# rewrites both and tests/dependency_pins.bats keeps them equal. Once
# `claude plugin list` shows the plugin at the pinned version, skill links in
# ~/.claude/skills that point into ~/.dotfiles are removed. Their names are
# appended to the legacy-links file first, so they can be recreated.
#
# It also turns off the commit and pull request attribution in Claude Code's
# user settings, keeping every other setting.
set -euo pipefail

SKILLS_TAG=v0.3.12
SKILLS_REPO=gambtho/gambtho-skills
MARKETPLACE=gambtho-skills
PLUGIN=gambtho-skills@gambtho-skills

MODE=apply
PLUGIN_ONLY=false
if [[ ${1:-} == --plugin-only ]]; then
  PLUGIN_ONLY=true
  shift
fi
if (($# > 1)) || { (($# == 1)) && [[ "$1" != --check ]]; }; then
  echo "Usage: ${0##*/} [--plugin-only] [--check]" >&2
  exit 2
fi
[[ $# -eq 0 ]] || MODE=check

CLAUDE_DIR=${CLAUDE_CONFIG_DIR:-$HOME/.claude}
LEGACY_LOG=${XDG_STATE_HOME:-$HOME/.local/state}/dotfiles/claude-legacy-links.txt
VERSION=${SKILLS_TAG#v}

# shellcheck source=libexec/lib/tool-path.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../libexec/lib/tool-path.sh"
prepend_managed_tool_path

claude_cli=$(command -v claude || true)
if [[ "$PLUGIN_ONLY" == false ]]; then
  ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)
  # shellcheck source=config/versions.env
  source "$ROOT/config/versions.env"
  # shellcheck source=libexec/lib/cli-version.sh
  source "$ROOT/libexec/lib/cli-version.sh"
  export DISABLE_AUTOUPDATER=1
fi

converge_claude() {
  local have target="$HOME/.local/bin/claude"
  if [[ -z "$claude_cli" ]]; then
    if [[ "$MODE" == check ]]; then
      echo "[dry-run] Would install Claude Code $CLAUDE_CODE_VERSION with ALLOW_REMOTE_INSTALLERS=1."
      return 0
    fi
    if [[ "${ALLOW_REMOTE_INSTALLERS:-0}" != 1 ]]; then
      check_claude_tool || return
      echo "Claude Code is not set up on this machine; skipping the $MARKETPLACE plugin. To install $CLAUDE_CODE_VERSION, review https://claude.ai/install.sh and run ALLOW_REMOTE_INSTALLERS=1 make ai."
      return 0
    fi
    # shellcheck source=libexec/lib/artifacts.sh
    source "$ROOT/libexec/lib/artifacts.sh"
    run_remote_installer https://claude.ai/install.sh bash '{}' "$CLAUDE_CODE_VERSION" || return
  else
    have=$(cli_version "$claude_cli") || return
    if [[ "$have" == "$CLAUDE_CODE_VERSION" ]]; then
      echo "Claude Code $have is at the pin."
      return 0
    elif cli_version_is_newer "$have" "$CLAUDE_CODE_VERSION"; then
      echo "Leaving Claude Code $have in place; not downgrading to $CLAUDE_CODE_VERSION."
      return 0
    elif [[ "$MODE" == check ]]; then
      echo "[dry-run] Would upgrade Claude Code from $have to $CLAUDE_CODE_VERSION."
      return 0
    fi
    "$claude_cli" install "$CLAUDE_CODE_VERSION" || return
  fi
  if [[ $(cli_version "$target") != "$CLAUDE_CODE_VERSION" ]]; then
    echo "Claude Code did not install the pin $CLAUDE_CODE_VERSION at $target." >&2
    return 1
  fi
  claude_cli=$target
  echo "Installed Claude Code $CLAUDE_CODE_VERSION at $target."
}

if [[ "$PLUGIN_ONLY" == true ]]; then
  check_claude_tool
else
  converge_claude
fi
[[ -n "$claude_cli" ]] || exit 0
if ! command -v jq >/dev/null 2>&1; then
  echo "jq is required to install the $MARKETPLACE plugin for Claude Code." >&2
  exit 1
fi

# Claude Code adds a Co-Authored-By trailer to commits and a "Generated with
# Claude Code" line to pull requests. Empty strings hide both, and sessionUrl
# false drops the session link; the settings reference gives this object form
# for files that older Claude Code versions also read. Only this key changes.
SETTINGS="$CLAUDE_DIR/settings.json"
NO_ATTRIBUTION='{"commit": "", "pr": "", "sessionUrl": false}'

attribution_is_off() {
  [[ -f "$SETTINGS" ]] &&
    jq -e --argjson pluginOnly "$PLUGIN_ONLY" '
      (.attribution | type == "object" and .commit == "" and .pr == "" and .sessionUrl == false)
      and ($pluginOnly or .env.DISABLE_AUTOUPDATER == "1")
    ' "$SETTINGS" >/dev/null 2>&1
}

# One JSON object, or an empty file.
settings_usable() {
  if [[ -e "$SETTINGS" ]] &&
    ! jq -se 'length == 0 or (length == 1 and (.[0] | type) == "object")' "$SETTINGS" >/dev/null 2>&1; then
    echo "$SETTINGS is not a single JSON object; leaving it alone. Fix it, then rerun." >&2
    return 1
  fi
}

turn_off_attribution() {
  local target=$SETTINGS tmp
  [[ ! -L "$target" ]] || target=$(readlink -f -- "$target")
  mkdir -p "$(dirname "$target")"
  tmp=$(mktemp "$target.XXXXXX")
  local input=/dev/null
  if [[ -e "$target" ]]; then
    cp -p -- "$target" "$tmp"
    input=$target
  fi
  jq -s --argjson want "$NO_ATTRIBUTION" --argjson pluginOnly "$PLUGIN_ONLY" '
    (.[0] // {}) | .attribution = ((if (.attribution | type) == "object" then .attribution else {} end) + $want)
    | if $pluginOnly then . else .env.DISABLE_AUTOUPDATER = "1" end
  ' "$input" >"$tmp" || {
    rm -f -- "$tmp"
    return 1
  }
  mv -- "$tmp" "$target"
  echo "Turned off Claude Code commit and pull request attribution in $SETTINGS."
  [[ "$PLUGIN_ONLY" == true ]] || echo "Disabled Claude Code background updates in $SETTINGS."
}

settings_usable
if ! attribution_is_off; then
  if [[ "$MODE" == check ]]; then
    echo "[dry-run] Would turn off Claude Code commit and pull request attribution in $SETTINGS"
    [[ "$PLUGIN_ONLY" == true ]] || echo "[dry-run] Would disable Claude Code background updates in $SETTINGS"
  else
    turn_off_attribution
  fi
fi

# Prints "<repo> <ref>" for the marketplace, or nothing when it is absent.
marketplace_pin() {
  "$claude_cli" plugin marketplace list --json |
    jq -r --arg name "$MARKETPLACE" '.[] | select(.name == $name) | "\(.repo // "") \(.ref // "")"'
}

# Prints "<version> <enabled>" for the user-scope plugin, or nothing when it is
# absent. A project-scope install does not replace the global links.
plugin_state() {
  "$claude_cli" plugin list --json |
    jq -r --arg id "$PLUGIN" '.[] | select(.id == $id and .scope == "user") | "\(.version // "") \(.enabled)"'
}

# Lexically resolve . and .. so dangling links can be classified too.
normalize_path() {
  local part
  local -a parts=()
  set -f
  local IFS=/
  for part in $1; do
    case "$part" in
      '' | .) ;;
      ..) ((${#parts[@]} == 0)) || unset "parts[$((${#parts[@]} - 1))]" ;;
      *) parts+=("$part") ;;
    esac
  done
  set +f
  printf '/%s' ${parts[@]+"${parts[@]}"}
  echo
}

# Skill links that point into ~/.dotfiles, by name.
legacy_links() {
  local skills_dir="$CLAUDE_DIR/skills" link target physical_skills dotfiles physical_dotfiles=""
  [[ -d "$skills_dir" ]] || return 0
  physical_skills=$(cd -P "$skills_dir" && pwd)
  dotfiles=$(normalize_path "$HOME/.dotfiles")
  [[ ! -d "$HOME/.dotfiles" ]] || physical_dotfiles=$(cd -P "$HOME/.dotfiles" && pwd)
  for link in "$skills_dir"/*; do
    [[ -L "$link" ]] || continue
    target=$(readlink "$link")
    [[ "$target" == /* ]] || target="$physical_skills/$target"
    target=$(normalize_path "$target")
    if [[ "$target" == "$dotfiles" || "$target" == "$dotfiles"/* ]] ||
      [[ -n "$physical_dotfiles" && ("$target" == "$physical_dotfiles" || "$target" == "$physical_dotfiles"/*) ]]; then
      basename "$link"
    fi
  done
}

pin=$(marketplace_pin)
state=$(plugin_state)
repin=false
if [[ -n "$pin" && "$pin" != "$SKILLS_REPO $SKILLS_TAG" ]]; then
  repin=true
elif [[ -n "$state" && "${state%% *}" != "$VERSION" ]]; then
  repin=true
fi

if [[ "$MODE" == check ]]; then
  if [[ "$repin" == true ]]; then
    echo "[dry-run] Would re-pin the $MARKETPLACE marketplace (now: ${pin:-absent}) to $SKILLS_REPO@$SKILLS_TAG and reinstall $PLUGIN"
  elif [[ -z "$pin" ]]; then
    echo "[dry-run] Would add the $MARKETPLACE marketplace at $SKILLS_REPO@$SKILLS_TAG and install $PLUGIN"
  elif [[ -z "$state" ]]; then
    echo "[dry-run] Would install $PLUGIN $VERSION"
  else
    echo "$PLUGIN is at $VERSION."
  fi
  links=$(legacy_links)
  [[ -z "$links" ]] || echo "[dry-run] Would then remove skill links into ~/.dotfiles: ${links//$'\n'/ }"
  exit 0
fi

if [[ "$repin" == true ]]; then
  echo "Re-pinning the $MARKETPLACE marketplace from ${pin:-?} to $SKILLS_REPO@$SKILLS_TAG..."
  # Removing the marketplace also uninstalls its plugin. Only the user
  # declaration is ours to change; one in project settings is reported.
  if ! "$claude_cli" plugin marketplace remove "$MARKETPLACE" --scope user; then
    echo "The $MARKETPLACE marketplace at ${pin:-?} is not declared in user settings; change it where it is declared. Keeping the old skill links." >&2
    exit 1
  fi
  pin=""
fi
if [[ -z "$pin" ]]; then
  "$claude_cli" plugin marketplace add "$SKILLS_REPO@$SKILLS_TAG" --scope user
fi
state=$(plugin_state)
if [[ -z "$state" ]]; then
  "$claude_cli" plugin install "$PLUGIN" --scope user
  state=$(plugin_state)
fi

if [[ "$state" != "$VERSION true" ]]; then
  echo "Claude Code shows $PLUGIN as '${state:-absent}', not version $VERSION enabled; keeping the old skill links." >&2
  echo "If it is disabled, run: claude plugin enable $PLUGIN" >&2
  exit 1
fi
echo "Claude Code has $PLUGIN $VERSION."

links=$(legacy_links)
if [[ -n "$links" ]]; then
  mkdir -p "$(dirname "$LEGACY_LOG")"
  {
    [[ ! -f "$LEGACY_LOG" ]] || cat "$LEGACY_LOG"
    echo "$links"
  } | sort -u >"$LEGACY_LOG.tmp"
  mv "$LEGACY_LOG.tmp" "$LEGACY_LOG"
  while IFS= read -r name; do
    rm -- "$CLAUDE_DIR/skills/$name"
    echo "Removed legacy Claude skill link: $name"
  done <<<"$links"
  echo "Recorded the removed link names in $LEGACY_LOG."
fi

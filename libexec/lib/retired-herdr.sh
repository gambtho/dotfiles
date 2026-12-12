#!/usr/bin/env bash

# Opt-in cleanup of legacy Herdr files. Never run the old binary or stop a
# service. Leave configuration, state and versioned data directories intact.

retired_herdr_normalize_path() {
  local input=$1 part
  local -a parts=()
  [[ "$input" == /* ]] || input="$PWD/$input"
  set -f
  local IFS=/
  for part in $input; do
    case "$part" in
      '' | .) ;;
      ..)
        ((${#parts[@]} == 0)) || unset "parts[$((${#parts[@]} - 1))]"
        ;;
      *) parts+=("$part") ;;
    esac
  done
  set +f
  printf '/%s' ${parts[@]+"${parts[@]}"}
  printf '\n'
}

retired_herdr_link_target() {
  local link=$1 target parent
  target=$(readlink "$link") || return 1
  if [[ "$target" != /* ]]; then
    parent=$(cd -P "$(dirname "$link")" && pwd -P) || return 1
    target="$parent/$target"
  fi
  printf '%s\n' "$target"
}

retired_herdr_path_within() {
  local path=$1 root=$2
  [[ "$path" == "$root" || "$path" == "$root/"* ]]
}

# Resolve path components in filesystem order without GNU readlink. Dot-dot is
# applied only after an encountered symlink, so `alias/..` has the same meaning
# here as in the kernel. A missing component stays lexical, which still lets a
# dangling managed target prove its old path, while an existing foreign alias is
# followed outside the managed namespace.
retired_herdr_resolve_target() {
  local input=$1 current=/ pending part candidate next _attempt
  [[ "$input" == /* ]] || input="$PWD/$input"
  pending=${input#/}
  for ((_attempt = 0; _attempt < 1024; _attempt++)); do
    while [[ "$pending" == /* ]]; do pending=${pending#/}; done
    if [[ -z "$pending" ]]; then
      printf '%s\n' "$current"
      return 0
    fi
    if [[ "$pending" == */* ]]; then
      part=${pending%%/*}
      pending=${pending#*/}
    else
      part=$pending
      pending=
    fi
    case "$part" in
      '' | .) continue ;;
      ..)
        current=${current%/*}
        [[ -n "$current" ]] || current=/
        continue
        ;;
    esac

    candidate="${current%/}/$part"
    if [[ -L "$candidate" ]]; then
      next=$(readlink "$candidate") || return 1
      if [[ "$next" == /* ]]; then
        current=/
        pending="${next#/}${pending:+/$pending}"
      else
        pending="$next${pending:+/$pending}"
      fi
    else
      current=$candidate
    fi
  done
  return 1
}

retired_herdr_known_source_target() {
  local target=$1 source_root=$2 root physical
  for root in "$source_root" "$HOME/.dotfiles"; do
    root=$(retired_herdr_normalize_path "$root") || continue
    case "$target" in
      "$root/tools/herdr/lanes" | "$root/tools/herdr/lanes/lane.py" | \
        "$root/tools/herdr/lanes/needs.py" | "$root/tools/herdr/lanes/dashboard-open.py" | \
        "$root/tools/herdr/lanes/remote.py" | "$root/tools/herdr/dashboard" | \
        "$root/tools/herdr/dashboard/dashboard.py" | \
        "$root/tools/herdr/dashboard/dashboard-open.py" | \
        "$root/tools/herdr/dashboard/herdr-plugin.toml") return 0 ;;
    esac
    if [[ -d "$root" ]]; then
      physical=$(cd -P "$root" && pwd -P) || continue
      case "$target" in
        "$physical/tools/herdr/lanes" | "$physical/tools/herdr/lanes/lane.py" | \
          "$physical/tools/herdr/lanes/needs.py" | \
          "$physical/tools/herdr/lanes/dashboard-open.py" | \
          "$physical/tools/herdr/lanes/remote.py" | \
          "$physical/tools/herdr/dashboard" | \
          "$physical/tools/herdr/dashboard/dashboard.py" | \
          "$physical/tools/herdr/dashboard/dashboard-open.py" | \
          "$physical/tools/herdr/dashboard/herdr-plugin.toml") return 0 ;;
      esac
    fi
  done
  return 1
}

retired_herdr_known_data_target() {
  local target=$1 data_root=$2 relative component
  retired_herdr_path_within "$target" "$data_root/herdr-lanes" && return 0
  retired_herdr_path_within "$target" "$data_root/herdr-dashboard" && return 0
  retired_herdr_path_within "$target" "$data_root" || return 1
  relative=${target#"$data_root"/}
  component=${relative%%/*}
  [[ "$component" =~ ^\.herdr-(lanes|dashboard)-[0-9a-f]{64}$ ]]
}

retired_herdr_owned_target() {
  local target=$1 source_root=$2 data_root=$3
  target=$(retired_herdr_resolve_target "$target") || return 1
  source_root=$(retired_herdr_normalize_path "$source_root") || return 1
  data_root=$(retired_herdr_resolve_target "$data_root") || return 1
  retired_herdr_known_source_target "$target" "$source_root" && return 0
  retired_herdr_known_data_target "$target" "$data_root"
}

retired_herdr_link_is_owned() {
  local path=$1 source_root=$2 data_root=$3 target
  [[ -L "$path" ]] || return 1
  target=$(retired_herdr_link_target "$path") || return 1
  retired_herdr_owned_target "$target" "$source_root" "$data_root"
}

retired_herdr_remove_owned_link() {
  local mode=$1 path=$2
  [[ -L "$path" ]] || return 0
  if [[ "$mode" == check ]]; then
    printf '[dry-run] Would remove retired Herdr artifact: %s\n' "$path"
  else
    rm -- "$path"
    printf 'Removed retired Herdr artifact: %s\n' "$path"
  fi
}

cleanup_retired_herdr_artifacts() {
  local mode=$1 source_root=$2 bin_root=$3 data_root=$4 path candidate
  local -a owned_links=()
  case "$mode" in
    apply | check) ;;
    *)
      printf 'cleanup_retired_herdr_artifacts: invalid mode: %s\n' "$mode" >&2
      return 2
      ;;
  esac

  # Classify every link before deleting any of them. Otherwise removing one
  # launcher can make a second alias through it look foreign to the next check.
  for candidate in "$bin_root/herdr-lane" "$bin_root/lane" \
    "$data_root/herdr-lanes" "$data_root/herdr-dashboard"; do
    retired_herdr_link_is_owned "$candidate" "$source_root" "$data_root" &&
      owned_links+=("$candidate")
  done
  if ((${#owned_links[@]} > 0)); then
    for path in "${owned_links[@]}"; do
      retired_herdr_remove_owned_link "$mode" "$path"
    done
  fi
}

retired_herdr_regular_file() {
  [[ -f "$1" && ! -L "$1" && -O "$1" ]]
}

retired_herdr_owned_binary() {
  local binary=$1 marker=$2 digest
  retired_herdr_regular_file "$binary" && retired_herdr_regular_file "$marker" || return 1
  digest=$(sha256_file "$binary") || return 1
  # Historical fingerprints, not install pins. Require the old installer's
  # version marker AND matching bytes; neither one alone proves ownership.
  case "$(<"$marker"):$digest" in
    v0.8.0:b872ea7e40fa2cb17e857ac9b62b1bf26db7b403c622f5d2f3f5b35f6e9acd28 | \
      v0.8.0:f647ac66468d9efbc642fe534fb284468f0aea60641606fc008dfc0d82a3ca87 | \
      v0.9.5:14d9e8bc8b4a9e0118d77c32266f76d461f09b40342eb23752960bd89f59929d | \
      v0.9.5:17d7536f2da50859523680ef279dffcac8e4a235f4e46fe8da6c2ec44141897c | \
      v0.9.5:5fb0a908ec7f6745e3e245738b06bfad56c46391c391ab3c0955fbead01f1369 | \
      v0.9.5:fb77c2232a05a8035421382c894392f4174e4e38a18e48af3dd0290157c3a7e2) return 0 ;;
    *) return 1 ;;
  esac
}

retired_herdr_unit_contents() {
  local root=$1 mise=$2
  printf '%s\n' '# Managed by dotfiles: Heeler' '[Unit]' \
    'Description=Default Herdr session for terminal and Heeler access' '' \
    '[Service]' 'Type=exec' 'WorkingDirectory=%h' \
    "Environment=\"PATH=%h/.pi/agent/bin:$root/bin:%h/.local/bin:/usr/local/bin:/usr/bin:/bin\"" \
    "ExecStart=$mise exec -- %h/.local/bin/herdr server" \
    'Restart=on-failure' 'RestartSec=5' 'KillMode=mixed' 'TimeoutStopSec=30' \
    'UMask=0077' '' '[Install]' 'WantedBy=default.target'
}

retired_herdr_owned_unit() {
  local unit=$1 source_root=$2 root mise
  retired_herdr_regular_file "$unit" || return 1
  for root in "$source_root" "$HOME/.dotfiles"; do
    for mise in "$HOME/.local/bin/mise" /usr/bin/mise; do
      cmp -s "$unit" <(retired_herdr_unit_contents "$root" "$mise") && return 0
    done
  done
  return 1
}

retired_herdr_unit_idle() {
  local unit=$1 properties
  properties=$(systemctl --user show dotfiles-herdr.service \
    -p ActiveState -p UnitFileState -p FragmentPath -p DropInPaths) || return 1
  grep -Fxq 'ActiveState=inactive' <<<"$properties" &&
    grep -Fxq 'UnitFileState=disabled' <<<"$properties" &&
    grep -Fxq "FragmentPath=$unit" <<<"$properties" &&
    grep -Fxq 'DropInPaths=' <<<"$properties"
}

retired_herdr_remove_file() {
  local mode=$1 path=$2
  if [[ "$mode" == check ]]; then
    printf '[dry-run] Would remove retired Herdr artifact: %s\n' "$path"
  else
    rm -- "$path"
    printf 'Removed retired Herdr artifact: %s\n' "$path"
  fi
}

retired_herdr_main() {
  local mode source_root bin_root data_root marker unit binary
  case "$#:${1:-}" in
    1:--check) mode=check ;;
    1:--apply) mode=apply ;;
    *)
      printf 'Usage: %s --check|--apply\n' "$0" >&2
      return 2
      ;;
  esac
  source_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)
  bin_root=${HERDR_INSTALL_DIR:-$HOME/.local/bin}
  data_root=${XDG_DATA_HOME:-$HOME/.local/share}/dotfiles
  marker=${HERDR_STATE_ROOT:-${XDG_STATE_HOME:-$HOME/.local/state}/herdr}/installed-version
  # The legacy unit installer used this home-relative path, not XDG_CONFIG_HOME.
  unit=$HOME/.config/systemd/user/dotfiles-herdr.service
  binary=$bin_root/herdr

  cleanup_retired_herdr_artifacts "$mode" "$source_root" "$bin_root" "$data_root"
  if [[ -e "$unit" || -L "$unit" ]]; then
    if ! retired_herdr_owned_unit "$unit" "$source_root" || ! retired_herdr_unit_idle "$unit"; then
      printf 'Leaving Herdr binary and unit alone: %s is not a recognized, inactive, disabled unit.\n' "$unit"
      return 0
    fi
    retired_herdr_remove_file "$mode" "$unit"
  fi
  if retired_herdr_owned_binary "$binary" "$marker"; then
    retired_herdr_remove_file "$mode" "$binary"
  elif [[ -e "$binary" || -L "$binary" ]]; then
    printf 'Leaving unrecognized Herdr binary alone: %s\n' "$binary"
  fi
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  set -euo pipefail
  # shellcheck source=libexec/lib/artifacts.sh
  source "$(dirname "${BASH_SOURCE[0]}")/artifacts.sh"
  retired_herdr_main "$@"
fi

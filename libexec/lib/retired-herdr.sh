#!/usr/bin/env bash

# Safe cleanup for the retired Herdr lane launcher and project dashboard.
# Their installers wrote links into the user bin directory and content-addressed
# copies below the dotfiles XDG data directory. Do not treat a same-named regular
# file, or a symlink to another installation, as ours.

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

retired_herdr_remove_version_dir() {
  local mode=$1 path=$2 name
  name=${path##*/}
  [[ "$name" =~ ^\.herdr-(lanes|dashboard)-[0-9a-f]{64}$ ]] || return 0
  [[ -d "$path" && ! -L "$path" ]] || return 0

  if [[ "$mode" == check ]]; then
    printf '[dry-run] Would remove retired Herdr artifact: %s\n' "$path"
  else
    rm -rf -- "$path"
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

  [[ -d "$data_root" ]] || return 0
  for path in "$data_root"/.herdr-lanes-* "$data_root"/.herdr-dashboard-*; do
    retired_herdr_remove_version_dir "$mode" "$path"
  done
}

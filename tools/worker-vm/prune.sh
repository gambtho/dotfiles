#!/usr/bin/env bash
# Weekly worker cache cleanup. Lane scratch has its own opt-in daily timer.
set -euo pipefail

usage() {
  printf 'Usage: %s --apply [--home PATH]\n' "${0##*/}" >&2
}

apply=false
home=${HOME:-}
while (($# > 0)); do
  case "$1" in
    --apply)
      apply=true
      shift
      ;;
    --home)
      (($# >= 2)) || {
        usage
        exit 2
      }
      home=$2
      shift 2
      ;;
    *)
      usage
      exit 2
      ;;
  esac
done

if [[ -z "$home" || ! -d "$home" || "$apply" != true ]]; then
  usage
  exit 2
fi
home=$(readlink -f -- "$home") || {
  printf 'prune: unsafe home: %s cannot be resolved.\n' "$home" >&2
  exit 2
}
if [[ "$home" == / || ! -O "$home" ]]; then
  printf 'prune: unsafe home: %s must be a non-root directory owned by the caller.\n' "$home" >&2
  exit 2
fi

cache_prune="$home/.dotfiles/libexec/cache-prune"
if [[ ! -x "$cache_prune" ]]; then
  printf 'prune: native cache pruner is missing: %s.\n' "$cache_prune" >&2
  exit 1
fi
DOTFILES_CACHE_PRUNE_SKIP_DOCKER=1 HOME="$home" "$cache_prune"

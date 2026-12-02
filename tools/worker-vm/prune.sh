#!/usr/bin/env bash
# Weekly worker cleanup: use the repository's native cache pruner, then remove
# old test folders that are not protected, owned by this user or currently in use.
set -euo pipefail

usage() {
  printf 'Usage: %s --apply [--home PATH] [--test-days DAYS]\n' "${0##*/}" >&2
}

apply=false
home=${HOME:-}
test_days=14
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
    --test-days)
      (($# >= 2)) || {
        usage
        exit 2
      }
      [[ $2 =~ ^[0-9]+$ ]] || {
        usage
        exit 2
      }
      test_days=$2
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
failed=0
kind_present=false
if command -v docker >/dev/null 2>&1; then
  if ! docker_images=$(timeout --kill-after=5s 20s docker ps -a --format '{{.Image}}' 2>/dev/null); then
    printf 'prune: skipping cache cleanup because Docker inventory failed.\n' >&2
    failed=1
    kind_present=true
  elif grep -q '^kindest/node:' <<<"$docker_images"; then
    printf 'prune: skipping cache cleanup while kind node containers exist.\n'
    kind_present=true
  fi
fi
if [[ "$kind_present" != true ]] && ! HOME="$home" "$cache_prune"; then
  failed=1
fi

folder_in_use() {
  local folder=$1 link target
  for link in /proc/[0-9]*/cwd /proc/[0-9]*/exe; do
    target=$(readlink "$link" 2>/dev/null) || continue
    [[ "$target" == "$folder" || "$target" == "$folder/"* ]] && return 0
  done
  return 1
}

tests="$home/lanes-test"
if [[ ! -d "$tests" || -L "$tests" || ! -O "$tests" ]]; then
  exit "$failed"
fi
while IFS= read -r -d '' folder; do
  [[ -O "$folder" ]] || {
    printf 'prune: keeping test folder not owned by the caller: %s\n' "$folder"
    continue
  }
  if ! recent=$(find -P "$folder" -xdev -type f -mtime "-$test_days" -print -quit 2>/dev/null); then
    printf 'prune: keeping unreadable test folder %s\n' "$folder"
    continue
  fi
  if [[ -n "$recent" || -e "$folder/.active" ]] || folder_in_use "$folder"; then
    printf 'prune: keeping active test folder %s\n' "$folder"
    continue
  fi
  printf 'prune: test folder %s\n' "$folder"
  if ! rm -rf -- "$folder"; then
    printf 'prune: could not remove %s.\n' "$folder" >&2
    failed=1
  fi
done < <(find -P "$tests" -mindepth 1 -maxdepth 1 -type d -mtime "+$test_days" -print0)
exit "$failed"

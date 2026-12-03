#!/usr/bin/env bash
# Refuse new work when the worker filesystem is too full. The thresholds follow
# the worker sizing decision; this check is deliberately local and read-only.
set -euo pipefail

usage() {
  printf 'Usage: %s --workload code|heavy [--path PATH]\n' "${0##*/}" >&2
}

workload=""
path=/
while (($# > 0)); do
  case "$1" in
    --workload)
      (($# >= 2)) || {
        usage
        exit 2
      }
      workload=$2
      shift 2
      ;;
    --path)
      (($# >= 2)) || {
        usage
        exit 2
      }
      path=$2
      shift 2
      ;;
    *)
      usage
      exit 2
      ;;
  esac
done

if [[ "$workload" != code && "$workload" != heavy ]]; then
  usage
  exit 2
fi

if ! output=$(df -P "$path"); then
  printf 'disk-guard: could not read filesystem use for %s.\n' "$path" >&2
  exit 2
fi
used=$(awk 'NR == 2 { sub(/%$/, "", $5); print $5 }' <<<"$output")
if [[ ! "$used" =~ ^[0-9]+$ ]] || ((used < 0 || used > 100)); then
  printf 'disk-guard: could not read filesystem use for %s.\n' "$path" >&2
  exit 2
fi

if ((used >= 85)); then
  printf 'disk-guard: refusing all new work: %s is %s%% used (limit 85%%).\n' "$path" "$used" >&2
  exit 2
fi
if [[ "$workload" == heavy ]] && ((used >= 80)); then
  printf 'disk-guard: refusing new heavy work: %s is %s%% used (limit 80%%).\n' "$path" "$used" >&2
  exit 2
fi
if ((used >= 70)); then
  printf 'disk-guard: warning: %s is %s%% used; clean old cache and test data.\n' "$path" "$used" >&2
else
  printf 'disk-guard: ok: %s is %s%% used.\n' "$path" "$used"
fi

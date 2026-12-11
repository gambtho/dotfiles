#!/usr/bin/env bash
# Stable x.y.z versions; compare numerically on both GNU and BSD systems.
cli_version() {
  local output
  output=$("$1" --version) || return
  output=${output%%$'\n'*}
  output=${output#GitHub Copilot CLI }
  output=${output%.}
  if [[ "$output" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)([[:space:]]|$) ]]; then
    printf '%s.%s.%s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}"
  else
    printf 'Cannot read a stable version from %s --version: %s\n' "$1" "$output" >&2
    return 1
  fi
}

cli_version_is_newer() {
  local left right i
  local IFS=.
  read -r -a left <<<"$1"
  read -r -a right <<<"$2"
  for i in 0 1 2; do
    if ((left[i] != right[i])); then
      ((left[i] > right[i]))
      return
    fi
  done
  return 1
}

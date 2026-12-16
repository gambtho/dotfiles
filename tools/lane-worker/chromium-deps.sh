#!/usr/bin/env bash
# System libraries missing from the Ubuntu worker baseline for Playwright's
# bundled Chromium. The user-local install.sh stays sudo-free.
set -euo pipefail

case "${1:-}:$#" in
  --check:1 | --apply:1) mode=$1 ;;
  *)
    printf 'Usage: %s --check | --apply\n' "${0##*/}" >&2
    exit 2
    ;;
esac

say() { printf 'chromium-deps: %s\n' "$*"; }

os_release=${OS_RELEASE_FILE:-/etc/os-release}
ID='' VERSION_ID=''
if [[ "$(uname -s)" == Linux && -r "$os_release" ]]; then
  # shellcheck source=/dev/null
  source "$os_release"
fi
if [[ "$ID" != ubuntu || -z "$VERSION_ID" ]]; then
  say "Skipping system packages: only Ubuntu workers are supported."
  exit 0
fi

alsa=libasound2
if dpkg --compare-versions "$VERSION_ID" ge 24.04; then
  alsa=libasound2t64
fi

missing=()
for package in "$alsa" libgbm1; do
  if [[ "$(dpkg-query -W -f='${Status}' "$package" 2>/dev/null || true)" != *' ok installed' ]]; then
    missing+=("$package")
  fi
done

if ((${#missing[@]} == 0)); then
  say "Chromium system packages are installed."
elif [[ "$mode" == --check ]]; then
  say "[dry-run] Would install ${missing[*]}."
else
  # shellcheck source=libexec/lib/apt.sh
  source "$(dirname "${BASH_SOURCE[0]}")/../../libexec/lib/apt.sh"
  sudo_apt apt-get update
  sudo_apt apt-get install -y --no-install-recommends "${missing[@]}"
fi

#!/usr/bin/env bash
set -euo pipefail

if (($# > 1)) || { (($# == 1)) && [[ "$1" != --check ]]; }; then
  echo "Usage: ${0##*/} [--check]" >&2
  exit 2
fi

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)
# shellcheck source=config/versions.env
source "$ROOT/config/versions.env"
# shellcheck source=libexec/lib/artifacts.sh
source "$ROOT/libexec/lib/artifacts.sh"
# shellcheck source=libexec/lib/cli-version.sh
source "$ROOT/libexec/lib/cli-version.sh"
export COPILOT_AUTO_UPDATE=false

install_copilot() (
  local platform arch asset digest stage base
  case "$(uname -s)" in
    Darwin) platform=darwin ;;
    Linux)
      platform=linux
      if ! getconf GNU_LIBC_VERSION >/dev/null 2>&1; then
        platform=linuxmusl
      fi
      ;;
    *)
      echo 'Copilot CLI installer supports Linux and macOS.' >&2
      return 1
      ;;
  esac
  case "$(uname -m)" in
    x86_64) arch=x64 ;;
    aarch64 | arm64) arch=arm64 ;;
    *)
      echo 'Copilot CLI installer supports x64 and arm64.' >&2
      return 1
      ;;
  esac
  asset="copilot-$platform-$arch.tar.gz"
  base="https://github.com/github/copilot-cli/releases/download/v$COPILOT_CLI_VERSION"
  mkdir -p "${target%/*}"
  stage=$(mktemp -d "${target%/*}/.copilot-install.XXXXXX")
  # shellcheck disable=SC2064 # The directory is local to this subshell function.
  trap "rm -rf -- $(printf '%q' "$stage")" EXIT
  curl "${CURL_DOWNLOAD_ARGS[@]}" "$base/SHA256SUMS.txt" --output "$stage/checksums"
  digest=$(awk -v asset="$asset" '$2 == asset { print $1 }' "$stage/checksums")
  if [[ ! "$digest" =~ ^[a-f0-9]{64}$ ]]; then
    echo "Missing or invalid upstream checksum for $asset." >&2
    return 1
  fi
  download_verified_artifact "$base/$asset" "$digest" "$stage/copilot.tar.gz"
  tar -xzf "$stage/copilot.tar.gz" -C "$stage" copilot
  if [[ ! -f "$stage/copilot" || -L "$stage/copilot" || $(cli_version "$stage/copilot") != "$COPILOT_CLI_VERSION" ]]; then
    echo "Copilot CLI archive did not yield version $COPILOT_CLI_VERSION." >&2
    return 1
  fi
  publish_staged_file "$stage/copilot" "$target"
)

target="$HOME/.local/bin/copilot"
cli=""
# A dangling local link is a missing install; replace it with the pinned binary.
if [[ -e "$target" ]]; then
  cli=$target
elif [[ ! -L "$target" ]]; then
  cli=$(command -v copilot || true)
fi
have=""
[[ -z "$cli" ]] || have=$(cli_version "$cli")
if [[ "$have" == "$COPILOT_CLI_VERSION" ]]; then
  echo "Copilot CLI $have is at the pin."
elif [[ -n "$have" ]] && cli_version_is_newer "$have" "$COPILOT_CLI_VERSION"; then
  echo "Leaving Copilot CLI $have in place; not downgrading to $COPILOT_CLI_VERSION."
elif [[ "${1:-}" == --check ]]; then
  echo "[dry-run] Would install Copilot CLI $COPILOT_CLI_VERSION to $target (installed: ${have:-none})."
else
  install_copilot
  cli=$target
  echo "Installed Copilot CLI $COPILOT_CLI_VERSION to $target (previous: ${have:-none})."
fi
if [[ "${1:-}" == --check ]]; then
  echo '[dry-run] Would disable Copilot CLI background updates.'
elif [[ $("$cli" config --global autoUpdate 2>/dev/null) != false ]]; then
  "$cli" config --global autoUpdate false
fi

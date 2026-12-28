#!/usr/bin/env bash
# Set up a lanes worker box for review rounds, and nothing else: the pinned
# gambtho-skills plugin for Claude Code (through ai/claude/install.sh), and the
# review CLIs its skills call, pinned and digest-checked:
#   codex       cross-family review (lane-coordinator/scripts/codex-review.sh)
#   coderabbit  local CodeRabbit review round (pr-closeout)
#   agy         Google Antigravity CLI for agy lanes (sign-in stays manual)
#   jq          only when missing; the plugin installer and pr_snapshot.sh use it
#   git-lfs     only when missing; repositories with LFS hooks warn on every commit
#   kubectl     pinned to the Kubernetes channel
#   az          the Azure CLI: on Linux `uv tool install azure-cli==<pin>` (uv
#               pinned, unpacked privately), on macOS Homebrew; sign-in stays manual
# and links ~/.local/bin/python to the system python3 when lanes find no python,
# ~/.local/bin/{node,npm,npx} to launchers for mise's Node when installed, and
# ~/.local/bin/go and gofmt to mise's Go when mise has one installed.
#
# Each tool unpacks into its own versioned folder under
# ~/.local/share/lane-worker, and ~/.local/bin/<tool> (where claude already
# lives on a worker) links to it. Codex keeps its whole release package, so it
# finds its bundled bwrap sandbox helper.
#
# No sudo, no sign-in. It does not touch the login shell, shell profiles, PATH
# files, systemd user units, terminal runtimes, lanes or ~/.developerlanes. A file in
# ~/.local/bin it did not link is left alone, and so is a tool lanes already
# find on their PATH. Linux and macOS, x86_64 and arm64. Bash 3.2, as macOS
# ships it, runs it too.
set -euo pipefail

usage() {
  printf 'Usage: %s --check | --apply\n' "${0##*/}"
}

if (($# != 1)); then
  usage >&2
  exit 2
fi
case "$1" in
  --check) MODE=check ;;
  --apply) MODE=apply ;;
  -h | --help)
    usage
    exit 0
    ;;
  *)
    usage >&2
    exit 2
    ;;
esac

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
BIN_DIR="$HOME/.local/bin"
AGY_LAUNCHER="$REPO_ROOT/libexec/lib/agy-launcher.py"
SHARE_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/lane-worker"
# The PATH a systemd user service gets, plus ~/.local/bin. A tool found only
# through an interactive shell's PATH (mise shims, npm or bun bins, Homebrew on
# Apple silicon) would not be found by a lane, so it does not count as present.
# Tests replace the system part with LANE_WORKER_SYSTEM_PATH.
LANE_PATH="$BIN_DIR:${LANE_WORKER_SYSTEM_PATH:-/usr/local/bin:/usr/bin:/bin}"
ORIGINAL_PATH="$PATH"

# shellcheck source=libexec/lib/artifacts.sh
source "$REPO_ROOT/libexec/lib/artifacts.sh"
# shellcheck source=libexec/lib/cli-version.sh
source "$REPO_ROOT/libexec/lib/cli-version.sh"
# shellcheck source=config/versions.env
source "$REPO_ROOT/config/versions.env"

say() { printf 'lane-worker: %s\n' "$*"; }
die() {
  printf 'lane-worker: %s\n' "$*" >&2
  exit 1
}

ARCH="${ARTIFACT_ARCH:-$(uname -m)}"
case "$(uname -s)/$ARCH" in
  Linux/x86_64)
    CODEX_ASSET=codex-package-x86_64-unknown-linux-musl.tar.gz
    CODEX_SHA256=$CODEX_PACKAGE_LINUX_X86_64_SHA256
    CODERABBIT_ASSET=coderabbit-linux-x64.zip
    CODERABBIT_SHA256=$CODERABBIT_LINUX_X64_SHA256
    AGY_ASSET=agy_cli_linux_x64.tar.gz
    AGY_SHA256=$AGY_LINUX_X64_SHA256
    JQ_ASSET=jq-linux-amd64
    JQ_SHA256=$JQ_LINUX_AMD64_SHA256
    GIT_LFS_ASSET=git-lfs-linux-amd64-v$GIT_LFS_VERSION.tar.gz
    GIT_LFS_SHA256=$GIT_LFS_LINUX_AMD64_SHA256
    KUBECTL_PLATFORM=linux/amd64
    KUBECTL_SHA256=$KUBECTL_LINUX_AMD64_SHA256
    UV_TARGET=x86_64-unknown-linux-gnu
    UV_SHA256=$UV_LINUX_X86_64_SHA256
    ;;
  Linux/aarch64 | Linux/arm64)
    CODEX_ASSET=codex-package-aarch64-unknown-linux-musl.tar.gz
    CODEX_SHA256=$CODEX_PACKAGE_LINUX_AARCH64_SHA256
    CODERABBIT_ASSET=coderabbit-linux-arm64.zip
    CODERABBIT_SHA256=$CODERABBIT_LINUX_ARM64_SHA256
    AGY_ASSET=agy_cli_linux_arm64.tar.gz
    AGY_SHA256=$AGY_LINUX_ARM64_SHA256
    JQ_ASSET=jq-linux-arm64
    JQ_SHA256=$JQ_LINUX_ARM64_SHA256
    GIT_LFS_ASSET=git-lfs-linux-arm64-v$GIT_LFS_VERSION.tar.gz
    GIT_LFS_SHA256=$GIT_LFS_LINUX_ARM64_SHA256
    KUBECTL_PLATFORM=linux/arm64
    KUBECTL_SHA256=$KUBECTL_LINUX_ARM64_SHA256
    UV_TARGET=aarch64-unknown-linux-gnu
    UV_SHA256=$UV_LINUX_AARCH64_SHA256
    ;;
  Darwin/x86_64)
    CODEX_ASSET=codex-package-x86_64-apple-darwin.tar.gz
    CODEX_SHA256=$CODEX_PACKAGE_DARWIN_X86_64_SHA256
    CODERABBIT_ASSET=coderabbit-darwin-x64.zip
    CODERABBIT_SHA256=$CODERABBIT_DARWIN_X64_SHA256
    AGY_ASSET=agy_cli_mac_x64.tar.gz
    AGY_SHA256=$AGY_MAC_X64_SHA256
    JQ_ASSET=jq-macos-amd64
    JQ_SHA256=$JQ_MACOS_AMD64_SHA256
    GIT_LFS_ASSET=git-lfs-darwin-amd64-v$GIT_LFS_VERSION.zip
    GIT_LFS_SHA256=$GIT_LFS_DARWIN_AMD64_SHA256
    KUBECTL_PLATFORM=darwin/amd64
    KUBECTL_SHA256=$KUBECTL_DARWIN_AMD64_SHA256
    ;;
  Darwin/arm64 | Darwin/aarch64)
    CODEX_ASSET=codex-package-aarch64-apple-darwin.tar.gz
    CODEX_SHA256=$CODEX_PACKAGE_DARWIN_AARCH64_SHA256
    CODERABBIT_ASSET=coderabbit-darwin-arm64.zip
    CODERABBIT_SHA256=$CODERABBIT_DARWIN_ARM64_SHA256
    AGY_ASSET=agy_cli_mac_arm64.tar.gz
    AGY_SHA256=$AGY_MAC_ARM64_SHA256
    JQ_ASSET=jq-macos-arm64
    JQ_SHA256=$JQ_MACOS_ARM64_SHA256
    GIT_LFS_ASSET=git-lfs-darwin-arm64-v$GIT_LFS_VERSION.zip
    GIT_LFS_SHA256=$GIT_LFS_DARWIN_ARM64_SHA256
    KUBECTL_PLATFORM=darwin/arm64
    KUBECTL_SHA256=$KUBECTL_DARWIN_ARM64_SHA256
    ;;
  Linux/* | Darwin/*) die "unsupported architecture: $ARCH" ;;
  *) die "Linux and macOS only." ;;
esac

# Each unpacker fills the folder given as $1; this is the binary's path inside
# it. A function, not an associative array, because macOS ships bash 3.2.
entry() {
  case "$1" in
    codex) echo bin/codex ;;
    git-lfs) echo "git-lfs-$GIT_LFS_VERSION/git-lfs" ;;
    agy) echo agy ;;
    *) echo "$1" ;;
  esac
}

# agy's extracted binary is separate from its wrapper. Record its digest after
# the verified archive is unpacked so --check can detect a self-update or other
# in-place change while preserving the pinned version directory otherwise.
agy_binary_current() {
  local dir="$SHARE_DIR/agy-$1" marker expected
  marker="$dir/antigravity.sha256"
  [[ -x "$dir/antigravity" && -f "$marker" ]] || return 1
  expected=$(cat "$marker")
  [[ "$expected" =~ ^[0-9a-f]{64}$ ]] || return 1
  [[ "$(sha256_file "$dir/antigravity")" == "$expected" ]]
}

# Probe the executable the lane would run; this trusts the configured lane
# PATH. A genuine client needs no cluster or kubeconfig for the version query.
kubectl_on_channel() {
  local output pattern='^Client Version: (v[0-9]+\.[0-9]+)\.[0-9]+([-+][^[:space:]]+)?([[:space:]]|$)'
  output=$(PATH="$LANE_PATH" "$1" version --client 2>/dev/null) || return 1
  [[ "$output" =~ $pattern && "${BASH_REMATCH[1]}" == "$KUBERNETES_CHANNEL" ]]
}

# What to do with one tool. Prints a state and, for some states, a version or path:
#   current       ~/.local/bin/<name> links to this version's folder
#   repair        this script installed the pinned path, but its contents drifted
#   install       no ~/.local/bin/<name>, and no suitable tool on the lane PATH
#   replace       ~/.local/bin/<name> links to another version this script installed
#   newer         newer managed agy has an executable wrapper and matching fingerprint
#   broken-newer  newer managed agy failed verification; do not downgrade it
#   foreign       ~/.local/bin/<name> is something this script did not link
#   external      no ~/.local/bin/<name>, but lanes find <name> elsewhere
tool_state() {
  local name="$1" version="$2" link="$BIN_DIR/$1" target found
  if [[ ! -e "$link" && ! -L "$link" ]]; then
    if [[ "$name" == kubectl ]]; then
      if found=$(PATH="$LANE_PATH" type -P kubectl) && kubectl_on_channel "$found"; then
        echo "external $found"
      else
        echo install
      fi
    elif found=$(PATH="$LANE_PATH" command -v "$name" 2>/dev/null); then
      echo "external $found"
    else
      echo install
    fi
    return
  fi
  target=$(readlink "$link" 2>/dev/null) || target=""
  if [[ "$target" == "$SHARE_DIR/$name-$version/$(entry "$name")" && -x "$target" ]]; then
    if [[ "$name" == agy ]] && ! agy_binary_current "$version"; then
      echo repair
    else
      echo current
    fi
  elif [[ "$target" == "$SHARE_DIR/$name-"* ]]; then
    local previous=${target#"$SHARE_DIR/$name-"}
    previous=${previous%%/*}
    if [[ "$name" == agy && "$previous" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] &&
      cli_version_is_newer "$previous" "$version"; then
      if [[ "$target" == "$SHARE_DIR/agy-$previous/agy" && -f "$target" && -x "$target" ]] &&
        agy_binary_current "$previous"; then
        echo "newer $previous"
      else
        echo "broken-newer $previous"
      fi
    else
      echo replace
    fi
  else
    echo "foreign $link"
  fi
}

STAGE=""
cleanup() { [[ -z "$STAGE" ]] || rm -rf -- "$STAGE"; }
trap cleanup EXIT

unpack_kubectl() {
  download_verified_artifact "$KUBECTL_RELEASE_BASE/$KUBECTL_PLATFORM/kubectl" "$KUBECTL_SHA256" "$1/kubectl" 0755
}

unpack_jq() {
  download_verified_artifact "$JQ_RELEASE_BASE/$JQ_ASSET" "$JQ_SHA256" "$1/jq" 0755
}

# Extract one member of a zip as an executable. Workers often have no unzip,
# and python3's zipfile reads it on Linux and macOS alike.
unzip_member() {
  local archive="$1" member="$2" out="$3"
  mkdir -p "$(dirname "$out")"
  python3 -I -c 'import sys, zipfile
with zipfile.ZipFile(sys.argv[1]) as archive, open(sys.argv[3], "wb") as out:
    out.write(archive.read(sys.argv[2]))' "$archive" "$member" "$out"
  chmod 0755 "$out"
}

unpack_git-lfs() {
  local member="git-lfs-$GIT_LFS_VERSION/git-lfs"
  case "$GIT_LFS_ASSET" in
    *.zip)
      download_verified_artifact "$GIT_LFS_RELEASE_BASE/$GIT_LFS_ASSET" "$GIT_LFS_SHA256" "$STAGE/git-lfs.zip"
      unzip_member "$STAGE/git-lfs.zip" "$member" "$1/$member"
      ;;
    *)
      download_verified_artifact "$GIT_LFS_RELEASE_BASE/$GIT_LFS_ASSET" "$GIT_LFS_SHA256" "$STAGE/git-lfs.tar.gz"
      tar -xzf "$STAGE/git-lfs.tar.gz" -C "$1" "$member"
      ;;
  esac
}

unpack_codex() {
  download_verified_artifact "$CODEX_RELEASE_BASE/$CODEX_ASSET" "$CODEX_SHA256" "$STAGE/codex.tar.gz"
  tar -xzf "$STAGE/codex.tar.gz" -C "$1"
}

unpack_coderabbit() {
  download_verified_artifact "$CODERABBIT_RELEASE_BASE/$CODERABBIT_ASSET" "$CODERABBIT_SHA256" "$STAGE/coderabbit.zip"
  unzip_member "$STAGE/coderabbit.zip" coderabbit "$1/coderabbit"
}

unpack_agy() {
  download_verified_artifact "$AGY_RELEASE_BASE/$AGY_ASSET" "$AGY_SHA256" "$STAGE/agy.tar.gz"
  tar -xzf "$STAGE/agy.tar.gz" -C "$1"
  [[ -x "$1/antigravity" ]] || die "agy: antigravity is missing from the download."
  sha256_file "$1/antigravity" >"$1/antigravity.sha256"
  # The native CLI self-updates. Keep agy on the digest-pinned release without
  # changing a shell profile or writing user configuration. Resolve every link
  # hop so another tool may safely expose this launcher through another symlink.
  cat >"$1/agy" <<'SCRIPT'
#!/bin/sh
AGY_CLI_DISABLE_AUTO_UPDATE=true
export AGY_CLI_DISABLE_AUTO_UPDATE
target=$0
hops=0
while [ -L "$target" ]; do
  hops=$((hops + 1))
  [ "$hops" -le 40 ] || {
    echo "Too many symlinks while locating agy" >&2
    exit 1
  }
  next=$(readlink "$target") || exit 1
  case "$next" in
    /*) target=$next ;;
    *) target=$(dirname "$target")/$next ;;
  esac
done
exec "$(dirname "$target")/antigravity" "$@"
SCRIPT
  chmod 0755 "$1/agy"
}

# Unpack into a staging folder beside the versioned one, rename it into place,
# then publish the link in ~/.local/bin. Non-agy installs sweep their previous
# staging on the next run. Older versions stay, because a running lane may
# still use them.
install_tool() {
  local name="$1" version="$2" dir="$SHARE_DIR/$1-$2" tool needed=(curl)
  case "$name/$GIT_LFS_ASSET" in
    agy/*) needed+=(tar python3) ;;
    kubectl/*) [[ "$3" != install ]] || needed+=(python3) ;;
    codex/* | git-lfs/*.tar.gz) needed+=(tar) ;;
    coderabbit/* | git-lfs/*.zip) needed+=(python3) ;;
  esac
  for tool in "${needed[@]}"; do
    command -v "$tool" >/dev/null 2>&1 || die "$tool is needed to install $name. Install it first; this script does not use sudo."
  done
  mkdir -p "$SHARE_DIR" "$BIN_DIR"
  if [[ "$name" == agy ]]; then
    # Don't sweep another apply's staging while its download is still in flight.
    STAGE=$(mktemp -d "$SHARE_DIR/.agy-staging-XXXXXX")
  else
    rm -rf -- "$SHARE_DIR"/.staging-*
    STAGE=$(mktemp -d "$SHARE_DIR/.staging-XXXXXX")
  fi
  mkdir "$STAGE/$name"
  "unpack_$name" "$STAGE/$name"
  [[ -x "$STAGE/$name/$(entry "$name")" ]] || die "$name: $(entry "$name") is missing from the download."
  if [[ "$name" == agy ]]; then
    local repair=no
    [[ -x "$dir/agy" ]] && agy_binary_current "$version" || repair=yes
    python3 "$AGY_LAUNCHER" publish "$BIN_DIR/agy" "$3" "$dir/agy" "$STAGE/agy" "$dir" "$repair" ||
      die "Could not publish agy; retry after checking $BIN_DIR/agy."
    rm -rf -- "$STAGE"
    STAGE=""
    return
  fi
  # A folder for this version without the current binary is broken, so no lane
  # can be using it; set it aside with the staging, which is removed below.
  # publish_staged_file renames the way both GNU and macOS mv support; neither
  # destination exists here.
  if [[ -d "$dir" && ! -x "$dir/$(entry "$name")" ]]; then
    publish_staged_file "$dir" "$STAGE/broken"
  fi
  if [[ ! -d "$dir" ]]; then
    publish_staged_file "$STAGE/$name" "$dir"
  fi
  if [[ "$name" == kubectl && "$3" == install ]]; then
    link_if_absent "$BIN_DIR/$name" "$dir/$(entry "$name")"
  else
    ln -s -- "$dir/$(entry "$name")" "$STAGE/link"
    publish_staged_file "$STAGE/link" "$BIN_DIR/$name"
  fi
  rm -rf -- "$STAGE"
  STAGE=""
}

converge_tool() {
  local name="$1" version="$2" state
  state=$(tool_state "$name" "$version")
  case "$state" in
    current) say "$name $version is installed." ;;
    external\ *) say "$name is already at ${state#external }; leaving it." ;;
    newer\ *) say "Leaving $name ${state#newer } in place; not downgrading to $version." ;;
    broken-newer\ *)
      die "$name ${state#broken-newer } has a missing or unusable launcher or a binary fingerprint mismatch. Restore it, or move $BIN_DIR/$name aside and rerun to install $version."
      ;;
    foreign\ *)
      say "${state#foreign } was not installed by this script; leaving it."
      [[ "$name" == jq || "$name" == git-lfs ]] || say "  Move it aside and rerun to use the pinned $name $version."
      ;;
    install | replace | repair)
      if [[ "$MODE" == check ]]; then
        say "[dry-run] Would $state $name $version."
        return 0
      fi
      if [[ "$name" == agy ]]; then
        local snapshot
        command -v python3 >/dev/null 2>&1 || die "python3 is needed to install agy. Install it first; this script does not use sudo."
        snapshot=$(python3 "$AGY_LAUNCHER" snapshot "$BIN_DIR/agy")
        [[ $(tool_state "$name" "$version") == "$state" ]] || die "agy destination changed during planning; rerun to reconcile."
        install_tool "$name" "$version" "$snapshot"
      else
        install_tool "$name" "$version" "$state"
      fi
      if [[ "$name" != kubectl || "$state" != install ]]; then
        say "Installed $name $version: $BIN_DIR/$name -> $SHARE_DIR/$name-$version/$(entry "$name")"
      fi
      ;;
  esac
}

# ── Azure CLI ────────────────────────────────────────────────────────────────

UV_TOOLS="${UV_TOOL_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/uv/tools}"

# Sets UV to the uv this script uses on Linux: one lanes find, or the pinned
# build unpacked under ~/.local/share/lane-worker and not linked anywhere.
# Not called through $(...), so the EXIT trap still removes its staging.
find_or_unpack_uv() {
  local dir="$SHARE_DIR/uv-$UV_VERSION"
  if UV=$(PATH="$LANE_PATH" command -v uv 2>/dev/null); then
    return 0
  fi
  if [[ ! -x "$dir/uv" ]]; then
    command -v tar >/dev/null 2>&1 || die "tar is needed to install uv. Install it first; this script does not use sudo."
    mkdir -p "$SHARE_DIR"
    STAGE=$(mktemp -d "$SHARE_DIR/.staging-XXXXXX")
    download_verified_artifact "$UV_RELEASE_BASE/uv-$UV_TARGET.tar.gz" "$UV_SHA256" "$STAGE/uv.tar.gz"
    tar -xzf "$STAGE/uv.tar.gz" -C "$STAGE"
    [[ -x "$STAGE/uv-$UV_TARGET/uv" ]] || die "uv: uv-$UV_TARGET/uv is missing from the download."
    [[ ! -d "$dir" ]] || publish_staged_file "$dir" "$STAGE/broken"
    publish_staged_file "$STAGE/uv-$UV_TARGET" "$dir"
    rm -rf -- "$STAGE"
    STAGE=""
  fi
  UV="$dir/uv"
}

# Linux: `uv tool install` puts the Azure CLI in its own environment under
# $UV_TOOLS/azure-cli and links ~/.local/bin/az to it. A different pin
# replaces it there.
converge_az_linux() {
  local link="$BIN_DIR/az" target found
  if [[ ! -e "$link" && ! -L "$link" ]]; then
    if found=$(PATH="$LANE_PATH" command -v az 2>/dev/null); then
      say "az is already at $found; leaving it."
      return 0
    fi
  else
    target=$(readlink "$link" 2>/dev/null) || target=""
    if [[ "$target" != "$UV_TOOLS/azure-cli/bin/az" ]]; then
      say "$link was not installed by uv; leaving it."
      return 0
    fi
    set -- "$UV_TOOLS"/azure-cli/lib/python*/site-packages/azure_cli-"$AZURE_CLI_VERSION".dist-info
    if [[ -d "$1" ]]; then
      say "az (azure-cli $AZURE_CLI_VERSION) is installed."
      return 0
    fi
  fi
  if [[ "$MODE" == check ]]; then
    say "[dry-run] Would run: uv tool install azure-cli==$AZURE_CLI_VERSION (into $UV_TOOLS, linked from $BIN_DIR)."
    return 0
  fi
  find_or_unpack_uv
  mkdir -p "$BIN_DIR"
  UV_TOOL_DIR="$UV_TOOLS" UV_TOOL_BIN_DIR="$BIN_DIR" "$UV" tool install --quiet "azure-cli==$AZURE_CLI_VERSION" ||
    die "uv could not install azure-cli $AZURE_CLI_VERSION."
  say "Installed azure-cli $AZURE_CLI_VERSION with uv: $link"
}

# macOS: Homebrew's azure-cli, without sudo. Lanes do not see /opt/homebrew/bin,
# so ~/.local/bin/az links to it there.
# Where Homebrew lives when it is not on PATH. Tests replace the list.
BREW_CANDIDATES="${LANE_WORKER_BREW_CANDIDATES-/opt/homebrew/bin/brew /usr/local/bin/brew}"

converge_az_macos() {
  local link="$BIN_DIR/az" brew="" prefix found
  # shellcheck disable=SC2086  # a space-separated list of paths
  for found in "$(command -v brew 2>/dev/null || true)" $BREW_CANDIDATES; do
    if [[ -n "$found" && -x "$found" ]]; then
      brew=$found
      break
    fi
  done
  if [[ -z "$brew" ]]; then
    if found=$(PATH="$LANE_PATH" command -v az 2>/dev/null); then
      say "az is already at $found; leaving it."
    else
      say "Homebrew is missing, so no az. Install Homebrew, then rerun."
    fi
    return 0
  fi
  prefix=$("$brew" --prefix)
  if [[ -z "$("$brew" list --versions azure-cli 2>/dev/null || true)" ]]; then
    if found=$(PATH="$LANE_PATH" command -v az 2>/dev/null); then
      say "az is already at $found; leaving it."
      return 0
    fi
    if [[ "$MODE" == check ]]; then
      say "[dry-run] Would run: brew install azure-cli"
    else
      "$brew" install azure-cli
      say "Installed azure-cli with Homebrew."
    fi
  else
    say "azure-cli is installed with Homebrew."
  fi
  # Link it where lanes look, unless they already find it or another az.
  if [[ -L "$link" && "$(readlink "$link")" == "$prefix/bin/az" ]]; then
    return 0
  fi
  if [[ -e "$link" || -L "$link" ]]; then
    say "$link was not installed by this script; leaving it."
  elif found=$(PATH="$LANE_PATH" command -v az 2>/dev/null); then
    [[ "$found" == "$prefix/bin/az" ]] || say "Lanes find az at $found; not linking Homebrew's."
  elif [[ "$MODE" == check ]]; then
    say "[dry-run] Would link $link to $prefix/bin/az."
  else
    mkdir -p "$BIN_DIR"
    ln -s -- "$prefix/bin/az" "$link"
    say "Linked $link -> $prefix/bin/az"
  fi
}

# Lanes run `python`; Ubuntu and macOS ship only python3. Link ~/.local/bin/python to
# the python3 lanes find, like python-is-python3 but without sudo.
converge_python() {
  local link="$BIN_DIR/python" found python3_path
  # Resolve in a fresh shell: an earlier installer-side python3 call can leave
  # a command hash that ignores the restricted lane PATH on macOS.
  python3_path=$(env PATH="${LANE_PATH#"$BIN_DIR:"}" /bin/sh -c 'command -v python3' 2>/dev/null) || python3_path=""
  if [[ -L "$link" && -n "$python3_path" && "$(readlink "$link")" == "$python3_path" ]]; then
    say "python links to $python3_path."
  elif [[ -e "$link" || -L "$link" ]]; then
    say "$link was not installed by this script; leaving it."
  elif found=$(PATH="$LANE_PATH" command -v python 2>/dev/null); then
    say "python is already at $found; leaving it."
  elif [[ -z "$python3_path" ]]; then
    say "No python3 where lanes look (${LANE_PATH#"$BIN_DIR:"}), so no python link. Install python3 first."
  elif [[ "$MODE" == check ]]; then
    say "[dry-run] Would link $link to $python3_path."
  else
    link_to "$link" "$python3_path"
  fi
}

# link_to LINK TARGET: point LINK at TARGET, replacing what LINK pointed at.
link_to() {
  mkdir -p "$BIN_DIR"
  rm -rf -- "$SHARE_DIR"/.staging-*
  mkdir -p "$SHARE_DIR"
  STAGE=$(mktemp -d "$SHARE_DIR/.staging-XXXXXX")
  ln -s -- "$2" "$STAGE/link"
  publish_staged_file "$STAGE/link" "$1"
  rm -rf -- "$STAGE"
  STAGE=""
  say "Linked $1 -> $2"
}

# Create the symlink with the filesystem syscall, avoiding both a check-rename
# race and `ln` treating a destination directory as a container.
link_if_absent() {
  local status=0
  mkdir -p "$BIN_DIR"
  command -v python3 >/dev/null 2>&1 || die "python3 is needed to link $1 safely."
  python3 -I -c 'import os, sys
try:
    os.symlink(sys.argv[1], sys.argv[2])
except FileExistsError:
    raise SystemExit(17)' "$2" "$1" || status=$?
  case "$status" in
    0) say "Linked $1 -> $2" ;;
    17) say "$1 appeared before it could be linked; leaving it." ;;
    *) die "Could not link $1 -> $2." ;;
  esac
}

find_mise() {
  local found prefix
  if found=$(command -v mise 2>/dev/null); then
    printf '%s\n' "$found"
    return 0
  fi
  [[ "$(uname -s)" == Darwin ]] || return 1
  # Homebrew is often off PATH on Apple silicon. Use the same prefix lookup as
  # the Azure CLI convergence rather than assuming an interactive shell set up
  # mise for this installer run.
  # shellcheck disable=SC2086
  for found in "$(command -v brew 2>/dev/null || true)" $BREW_CANDIDATES; do
    [[ -n "$found" && -x "$found" ]] || continue
    prefix=$("$found" --prefix 2>/dev/null) || continue
    if [[ -x "$prefix/bin/mise" ]]; then
      printf '%s\n' "$prefix/bin/mise"
      return 0
    fi
  done
  return 1
}

# Recognize links into a mise Node version (including dangling or relative
# links). For npm and npx, resolve only the parent: the distro can symlink
# the entry points into lib/node_modules.
link_into_mise_node() {
  local link=$1 target=$2 root=$3
  [[ -L "$link" ]] || return 1
  python3 -I -c 'import os, sys
link, target, root = sys.argv[1:]
installs = os.path.realpath(os.path.dirname(root))
name = os.path.basename(link)
path = os.path.join(os.path.dirname(link), target)
if name == "node":
    path = os.path.realpath(path)
version, bin_dir = os.path.split(os.path.realpath(os.path.dirname(path)))
owned = (installs.endswith("/installs/node") and os.path.dirname(version) == installs
         and bin_dir == "bin" and os.path.basename(path) == name)
raise SystemExit(0 if owned else 1)' "$link" "$target" "$root"
}

node_cli_wrapper() {
  local name=$1 mise=$2
  printf '#!/bin/bash\nmise=%q\n' "$mise"
  # Select the same home-level Node as the installer, but keep the caller's
  # working directory for Node and npm (relative scripts, package.json, etc.).
  cat <<'WRAPPER'
if ! root=$(cd "$HOME" && "$mise" where node </dev/null) || [[ "$root" != /* || ! -x "$root/bin/node" ]]; then
  printf '%s: no usable mise Node selected from HOME; run mise install node.\n' "$0" >&2
  exit 1
fi
WRAPPER
  if [[ "$name" == node ]]; then
    printf 'exec "$root/bin/node" "$@"\n'
  else
    # Use the bundled CLI with the matching Node, without a PATH lookup.
    printf 'exec "$root/bin/node" "$root/lib/node_modules/npm/bin/%s-cli.js" "$@"\n' "$name"
  fi
}

converge_node_cli() {
  local name=$1 root=$2 mise=$3 link wrapper cli target
  link="$BIN_DIR/$name"
  wrapper="$SHARE_DIR/node/$name"
  cli="$root/lib/node_modules/npm/bin/$name-cli.js"
  if [[ "$name" != node && ! -f "$cli" ]]; then
    say "mise Node has no $name CLI at $cli; leaving $link alone."
    return 0
  fi
  target=$(readlink "$link" 2>/dev/null) || target=""
  if [[ "$target" == "$wrapper" && -x "$wrapper" ]] &&
    cmp -s "$wrapper" <(node_cli_wrapper "$name" "$mise"); then
    say "$name follows mise's Node."
  elif [[ -e "$link" || -L "$link" ]] && [[ "$target" != "$wrapper" && "$target" != "$root/bin/$name" ]] &&
    ! link_into_mise_node "$link" "$target" "$root"; then
    say "$link was not installed by this script; leaving it."
  elif [[ "$MODE" == check ]]; then
    say "[dry-run] Would set up $link to follow mise's Node."
  else
    mkdir -p "$SHARE_DIR/node"
    STAGE=$(mktemp -d "$SHARE_DIR/.staging-XXXXXX")
    node_cli_wrapper "$name" "$mise" >"$STAGE/wrapper"
    chmod 0755 "$STAGE/wrapper"
    publish_staged_file "$STAGE/wrapper" "$wrapper"
    rm -rf -- "$STAGE"
    STAGE=""
    if [[ "$target" == "$wrapper" ]]; then
      say "Updated $wrapper to follow mise's Node."
    elif [[ -n "$target" ]]; then
      link_to "$link" "$wrapper"
    else
      link_if_absent "$link" "$wrapper"
    fi
  fi
}

# Prefer an installed mise Node and migrate old links without touching foreign
# entries. Only set up the bundled CLIs if the node entry is ours.
converge_node() {
  local root mise link="$BIN_DIR/node" wrapper="$SHARE_DIR/node/node" target found
  mise=$(find_mise 2>/dev/null) || mise=""
  [[ -z "$mise" || "$mise" == /* ]] || mise="$PWD/$mise"
  if [[ -z "$mise" ]] ||
    ! root=$(cd "$HOME" && "$mise" where node 2>/dev/null </dev/null) || [[ "$root" != /* || ! -x "$root/bin/node" ]]; then
    if found=$(PATH="$LANE_PATH" /bin/sh -c 'command -v node' 2>/dev/null) &&
      [[ "$found" == */* && -x "$found" ]]; then
      say "node is already at $found; leaving it."
    else
      say "mise has no Node installed, so no node link. Run mise install node first."
    fi
    return 0
  fi
  target=$(readlink "$link" 2>/dev/null) || target=""
  if [[ -e "$link" || -L "$link" ]] && [[ "$target" != "$wrapper" && "$target" != "$root/bin/node" ]] &&
    ! link_into_mise_node "$link" "$target" "$root"; then
    say "$link was not installed by this script; leaving it."
    return 0
  fi
  converge_node_cli node "$root" "$mise"
  if [[ "$MODE" == check || "$(readlink "$link" 2>/dev/null)" == "$wrapper" ]]; then
    converge_node_cli npm "$root" "$mise"
    converge_node_cli npx "$root" "$mise"
  fi
}

# Link go and gofmt to mise's Go when it has one (the README names a pinned
# alternative). A link into another mise Go version is ours to move.
converge_go() {
  local root mise name link target found
  mise=$(find_mise 2>/dev/null) || mise=""
  [[ -z "$mise" || "$mise" == /* ]] || mise="$PWD/$mise"
  if [[ -z "$mise" ]] ||
    ! root=$(cd "$HOME" && "$mise" where go 2>/dev/null </dev/null) || [[ "$root" != /* || ! -x "$root/bin/go" ]]; then
    if found=$(PATH="$LANE_PATH" command -v go 2>/dev/null); then
      say "go is already at $found; leaving it."
    else
      say "mise has no Go installed, so no go link. Run mise install go first."
    fi
    return 0
  fi
  for name in go gofmt; do
    link="$BIN_DIR/$name"
    target=$(readlink "$link" 2>/dev/null) || target=""
    if [[ "$target" == "$root/bin/$name" ]]; then
      say "$name links to $target."
    elif [[ -e "$link" || -L "$link" ]] && [[ "$target" != "${root%/*}/"*"/bin/$name" ]]; then
      say "$link was not installed by this script; leaving it."
    elif [[ -z "$target" ]] && found=$(PATH="$LANE_PATH" command -v "$name" 2>/dev/null); then
      say "$name is already at $found; leaving it."
    elif [[ "$MODE" == check ]]; then
      say "[dry-run] Would link $link to $root/bin/$name."
    else
      link_to "$link" "$root/bin/$name"
    fi
  done
}

# Codex's bwrap needs unprivileged user namespaces, which Ubuntu's AppArmor
# policy can deny. Then every command in its read-only sandbox fails.
# codex-sandbox.sh fixes that with sudo; this script only says so.
note_codex_sandbox() {
  local knob=/proc/sys/kernel/apparmor_restrict_unprivileged_userns
  [[ -r "$knob" && "$(cat "$knob")" == 1 ]] || return 0
  say "Note: AppArmor restricts unprivileged user namespaces here, so Codex's sandbox"
  say "  may not run commands. make codex-sandbox-check says; make codex-sandbox fixes it (sudo)."
}

# Claude Code runs the lanes; without it there is nothing to set up.
[[ ":$PATH:" == *":$BIN_DIR:"* ]] || PATH="$BIN_DIR:$PATH"
if ! command -v claude >/dev/null 2>&1; then
  [[ "$MODE" == check ]] || die "claude is missing. A lanes worker runs lanes with Claude Code; install it first."
  say "[dry-run] claude is missing, so --apply would stop."
fi

converge_tool jq "$JQ_VERSION"

if [[ "$MODE" == check ]]; then
  if command -v jq >/dev/null 2>&1 && command -v claude >/dev/null 2>&1; then
    bash "$REPO_ROOT/ai/claude/install.sh" --plugin-only --check
  else
    say "[dry-run] Would install the pinned gambtho-skills plugin for Claude Code (needs claude and jq)."
  fi
else
  bash "$REPO_ROOT/ai/claude/install.sh" --plugin-only
fi

converge_tool codex "$CODEX_VERSION"
converge_tool coderabbit "$CODERABBIT_CLI_VERSION"
converge_tool agy "$AGY_VERSION"
converge_tool git-lfs "$GIT_LFS_VERSION"
converge_tool kubectl "$KUBECTL_VERSION"
if [[ "$(uname -s)" == Darwin ]]; then
  converge_az_macos
else
  converge_az_linux
fi
converge_python
converge_node
converge_go
note_codex_sandbox

if [[ ":$ORIGINAL_PATH:" != *":$BIN_DIR:"* ]]; then
  say "Note: $BIN_DIR is not on this shell's PATH. Lanes find claude there; this script does not change PATH."
fi

cat <<EOF

Sign in once per box, as the user the lanes run as (this script signs in to nothing):
  gh auth status                   GitHub CLI, only when the worker authenticates directly
  codex login --device-auth        Codex for codex-review.sh (headless sign-in)
  coderabbit auth login            CodeRabbit for the local review round
  agy                              Antigravity CLI; complete sign-in once per box
  az login --use-device-code       Azure CLI, if the lanes need Azure
Then check from inside a lane that coderabbit auth status shows your account.
If a lane says "Non-interactive environment. Use --api-key", see the README.
Then start a new lane: running sessions load the plugin on their next start.
EOF

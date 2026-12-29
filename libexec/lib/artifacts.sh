#!/usr/bin/env bash
# Pinned, digest-verified artifact acquisition: bounded curl defaults, the
# consent gate for remote installer scripts, checksum verification, and the
# shared staged-file publish primitive. Sourced, never executed; must not
# change the caller's shell options.

ARTIFACTS_DOTFILES_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"

CURL_DOWNLOAD_ARGS=(
  --fail
  --show-error
  --location
  --connect-timeout 10
  --max-time 120
  --retry 3
)

# A remote installer runs a script fetched at run time, unpinned and unverified,
# so it runs only when the person asks for it. Say which script and what to run.
require_remote_installers() {
  local url="${1:-}"
  if [[ "${ALLOW_REMOTE_INSTALLERS:-0}" != 1 ]]; then
    printf '%s\n' \
      "Remote installer execution is disabled.${url:+ This step runs the install script at $url.}" \
      "  Remote install scripts are not pinned or checksum-verified, so they run only with your consent." \
      "  Review the script, then rerun the same command with ALLOW_REMOTE_INSTALLERS=1 in front," \
      "  for example: ALLOW_REMOTE_INSTALLERS=1 make bootstrap, or ALLOW_REMOTE_INSTALLERS=1 dot-update." >&2
    return 1
  fi
}

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

# The one way a staged file reaches a managed destination. On GNU coreutils,
# -T is what makes the rename safe against a destination that became a symlink
# after the caller's validation: without it, mv follows the link and drops the
# staged file *inside* the target directory instead of replacing the link. BSD
# mv (macOS) has no -T; there the caller's validation remains the only guard,
# which matches the pre-existing behavior on that platform. Real directories
# are refused outright on both.
publish_staged_file() {
  local staged="$1" destination="$2"

  if [[ ! -L "$destination" && -d "$destination" ]]; then
    printf 'refusing to publish over a directory: %s\n' "$destination" >&2
    return 1
  fi
  if mv --version 2>/dev/null | grep -q 'GNU coreutils'; then
    command mv -Tf -- "$staged" "$destination"
  else
    command mv -f -- "$staged" "$destination"
  fi
}

# Write a file, or stdin when SOURCE is "-", beside DESTINATION and rename it
# into place, so no reader sees part of it. Without MODE an existing file keeps
# its mode and a new one is private.
publish_file() {
  local source="$1" destination="$2" mode="${3:-}" staged
  staged=$(mktemp "$destination.tmp.XXXXXX") || return 1
  if { [[ -n "$mode" || ! -e "$destination" ]] || cp -p -- "$destination" "$staged"; } &&
    cat -- "$source" >"$staged" &&
    { [[ -z "$mode" ]] || chmod "$mode" "$staged"; } &&
    publish_staged_file "$staged" "$destination"; then
    return 0
  fi
  rm -f -- "$staged"
  return 1
}

download_verified_artifact() {
  local url="$1"
  local expected="$2"
  local destination="$3"
  local mode="${4:-0644}"
  local temporary actual

  temporary=$(mktemp "${destination}.download.XXXXXX") || return 1
  if ! curl "${CURL_DOWNLOAD_ARGS[@]}" "$url" --output "$temporary"; then
    rm -f -- "$temporary"
    return 1
  fi
  actual=$(sha256_file "$temporary")
  if [[ "$actual" != "$expected" ]]; then
    printf 'checksum mismatch for %s: expected %s, got %s\n' "$url" "$expected" "$actual" >&2
    rm -f -- "$temporary"
    return 1
  fi
  chmod "$mode" "$temporary"
  # BSD mv follows directory symlinks; validate after downloading, before publishing.
  if [[ -d "$destination" ]]; then
    printf 'refusing to publish over a directory: %s\n' "$destination" >&2
    rm -f -- "$temporary"
    return 1
  fi
  if ! publish_staged_file "$temporary" "$destination"; then
    rm -f -- "$temporary"
    return 1
  fi
}

install_pinned_mise() {
  local destination="$1"
  local arch="${ARTIFACT_ARCH:-$(uname -m)}"
  local asset digest
  # shellcheck source=config/versions.env
  source "$ARTIFACTS_DOTFILES_ROOT/config/versions.env"

  case "$arch" in
    x86_64)
      asset="mise-${MISE_VERSION}-linux-x64"
      digest="$MISE_LINUX_X64_SHA256"
      ;;
    aarch64 | arm64)
      asset="mise-${MISE_VERSION}-linux-arm64"
      digest="$MISE_LINUX_ARM64_SHA256"
      ;;
    *)
      printf 'unsupported architecture for mise install: %s\n' "$arch" >&2
      return 2
      ;;
  esac
  mkdir -p "$(dirname "$destination")"
  download_verified_artifact "$MISE_RELEASE_BASE/$asset" "$digest" "$destination" 0755
}

install_pinned_yq() {
  local destination="$1"
  local arch="${ARTIFACT_ARCH:-$(uname -m)}"
  local asset digest
  # shellcheck source=config/versions.env
  source "$ARTIFACTS_DOTFILES_ROOT/config/versions.env"

  case "$arch" in
    x86_64)
      asset=yq_linux_amd64
      digest="$YQ_LINUX_AMD64_SHA256"
      ;;
    aarch64 | arm64)
      asset=yq_linux_arm64
      digest="$YQ_LINUX_ARM64_SHA256"
      ;;
    *)
      printf 'unsupported architecture for yq install: %s\n' "$arch" >&2
      return 2
      ;;
  esac
  mkdir -p "$(dirname "$destination")"
  download_verified_artifact "$YQ_RELEASE_BASE/$asset" "$digest" "$destination" 0755
}

# Install one executable from a pinned release archive, verified before unpacking.
install_pinned_archive_binary() {
  local name="$1" url="$2" digest="$3" destination="$4"
  local workspace status=0
  workspace=$(mktemp -d) || return 1
  mkdir -p "$(dirname "$destination")" &&
    download_verified_artifact "$url" "$digest" "$workspace/${url##*/}" &&
    tar -xf "$workspace/${url##*/}" -C "$workspace" "$name" &&
    chmod 0755 "$workspace/$name" &&
    # Stage beside the destination so the final rename is atomic, even while
    # another shell runs the old copy.
    cp -- "$workspace/$name" "$destination.staged.$$" &&
    publish_staged_file "$destination.staged.$$" "$destination" || status=1
  rm -rf -- "$workspace"
  rm -f -- "$destination.staged.$$"
  return "$status"
}

# fish and Starship: "$1" is the destination. Both skip a copy already at the pin.
install_pinned_fish() {
  local arch="${ARTIFACT_ARCH:-$(uname -m)}" digest
  # shellcheck source=config/versions.env
  source "$ARTIFACTS_DOTFILES_ROOT/config/versions.env"
  case "$arch" in
    x86_64) digest=$FISH_LINUX_X86_64_SHA256 ;;
    aarch64 | arm64) arch=aarch64 digest=$FISH_LINUX_AARCH64_SHA256 ;;
    *)
      printf 'unsupported architecture for fish install: %s\n' "$arch" >&2
      return 2
      ;;
  esac
  [[ "$("$1" --version 2>/dev/null)" != "fish, version $FISH_VERSION" ]] || return 0
  install_pinned_archive_binary fish "$FISH_RELEASE_BASE/fish-$FISH_VERSION-linux-$arch.tar.xz" "$digest" "$1"
}

install_pinned_starship() {
  local arch="${ARTIFACT_ARCH:-$(uname -m)}" digest installed
  # shellcheck source=config/versions.env
  source "$ARTIFACTS_DOTFILES_ROOT/config/versions.env"
  case "$arch" in
    x86_64) digest=$STARSHIP_LINUX_X86_64_SHA256 ;;
    aarch64 | arm64) arch=aarch64 digest=$STARSHIP_LINUX_AARCH64_SHA256 ;;
    *)
      printf 'unsupported architecture for Starship install: %s\n' "$arch" >&2
      return 2
      ;;
  esac
  installed=$("$1" --version 2>/dev/null) || installed=""
  [[ "${installed%%$'\n'*}" != "starship ${STARSHIP_VERSION#v}" ]] || return 0
  install_pinned_archive_binary starship "$STARSHIP_RELEASE_BASE/starship-$arch-unknown-linux-musl.tar.gz" "$digest" "$1"
}

# Unpack the pinned uv and uvx for Linux into the existing, empty directory $1.
unpack_pinned_uv() {
  local arch="${ARTIFACT_ARCH:-$(uname -m)}" digest
  # shellcheck source=config/versions.env
  source "$ARTIFACTS_DOTFILES_ROOT/config/versions.env"
  case "$arch" in
    x86_64) digest=$UV_LINUX_X86_64_SHA256 ;;
    aarch64 | arm64) arch=aarch64 digest=$UV_LINUX_AARCH64_SHA256 ;;
    *)
      printf 'unsupported architecture for uv install: %s\n' "$arch" >&2
      return 2
      ;;
  esac
  download_verified_artifact "$UV_RELEASE_BASE/uv-$arch-unknown-linux-gnu.tar.gz" "$digest" "$1/uv.tar.gz" &&
    tar -xzf "$1/uv.tar.gz" -C "$1" --strip-components=1 || return 1
  rm -f -- "$1/uv.tar.gz"
  [[ -x "$1/uv" ]] || {
    printf 'the uv %s download did not contain uv.\n' "$UV_VERSION" >&2
    return 1
  }
}

run_remote_installer() {
  local url="$1"
  local script
  local status
  local argument_index
  local script_placed=false
  local -a command
  shift

  if (($# == 0)); then
    printf 'Remote installer command is required for %s.\n' "$url" >&2
    return 1
  fi
  command=("$@")

  require_remote_installers "$url" || return 1
  script=$(mktemp) || return 1

  if ! curl "${CURL_DOWNLOAD_ARGS[@]}" "$url" --output "$script"; then
    rm -f "$script"
    return 1
  fi

  for argument_index in "${!command[@]}"; do
    if [[ "${command[$argument_index]}" == "{}" ]]; then
      command[argument_index]="$script"
      script_placed=true
    fi
  done
  if [[ "$script_placed" != true ]]; then
    command+=("$script")
  fi

  if "${command[@]}"; then
    status=0
  else
    status=$?
  fi
  rm -f "$script"
  return "$status"
}

#!/usr/bin/env bats

load test_helper

# The installer runs from a fixture copy whose pins point at local payloads, so
# a fake curl can serve them with digests that match. A fake claude keeps the
# plugin state in files, as in claude_installer.bats. SYSTEM_BIN stands in for
# the system directories on a lane's PATH.
setup() {
  setup_dotfiles_test
  hide_host_tool claude
  unset CLAUDE_CONFIG_DIR
  export ARTIFACT_ARCH=x86_64
  REAL_JQ=$(command -v jq)
  FIXTURE="$TEST_ROOT/repo"
  PAYLOADS="$TEST_ROOT/payloads"
  STATE="$TEST_ROOT/claude-state"
  SHARE="$XDG_DATA_HOME/lane-worker"
  SYSTEM_BIN="$TEST_ROOT/system-bin"
  export PAYLOADS STATE LANE_WORKER_SYSTEM_PATH="$SYSTEM_BIN"
  mkdir -p "$FIXTURE"/{tools/lane-worker,libexec/lib,config,ai/claude} "$PAYLOADS" "$STATE" "$HOME/.claude" "$SYSTEM_BIN"
  cp "$REPO_ROOT/tools/lane-worker/install.sh" "$FIXTURE/tools/lane-worker/"
  cp "$REPO_ROOT/libexec/lib/"{artifacts,tool-path,cli-version}.sh "$FIXTURE/libexec/lib/"
  cp "$REPO_ROOT/libexec/lib/agy-launcher.py" "$FIXTURE/libexec/lib/"
  cp "$REPO_ROOT/ai/claude/install.sh" "$FIXTURE/ai/claude/"
  INSTALLER="$FIXTURE/tools/lane-worker/install.sh"
  TAG=$(sed -n 's/^SKILLS_TAG=//p' "$FIXTURE/ai/claude/install.sh")

  local arch os
  for os in unknown-linux-musl apple-darwin; do
    for arch in x86_64 aarch64; do
      mkdir -p "$TEST_ROOT/build-$os-$arch/bin" "$TEST_ROOT/build-$os-$arch/codex-resources"
      printf '#!/bin/sh\necho codex-cli %s %s\n' "$os" "$arch" >"$TEST_ROOT/build-$os-$arch/bin/codex"
      printf 'bwrap\n' >"$TEST_ROOT/build-$os-$arch/codex-resources/bwrap"
      chmod +x "$TEST_ROOT/build-$os-$arch/bin/codex"
      tar -czf "$PAYLOADS/codex-package-$arch-$os.tar.gz" -C "$TEST_ROOT/build-$os-$arch" bin codex-resources
    done
  done
  for os in linux darwin; do
    for arch in x64 arm64; do
      python3 -I -c 'import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w") as z:
    z.writestr("coderabbit", "#!/bin/sh\necho coderabbit %s\n" % sys.argv[2])' "$PAYLOADS/coderabbit-$os-$arch.zip" "$os $arch"
    done
  done
  for os in linux macos; do
    for arch in amd64 arm64; do
      printf '#!/bin/sh\nexec %s "$@"\n' "$REAL_JQ" >"$PAYLOADS/jq-$os-$arch"
    done
  done
  local lfs_version
  lfs_version=$(sed -n 's/^GIT_LFS_VERSION=//p' "$REPO_ROOT/config/versions.env")
  for os in linux darwin; do
    for arch in amd64 arm64; do
      mkdir -p "$TEST_ROOT/lfs-$os-$arch/git-lfs-$lfs_version"
      printf '#!/bin/sh\necho git-lfs %s %s\n' "$os" "$arch" >"$TEST_ROOT/lfs-$os-$arch/git-lfs-$lfs_version/git-lfs"
      printf 'readme\n' >"$TEST_ROOT/lfs-$os-$arch/git-lfs-$lfs_version/README.md"
      chmod +x "$TEST_ROOT/lfs-$os-$arch/git-lfs-$lfs_version/git-lfs"
    done
  done
  for arch in amd64 arm64; do
    tar -czf "$PAYLOADS/git-lfs-linux-$arch-v$lfs_version.tar.gz" -C "$TEST_ROOT/lfs-linux-$arch" "git-lfs-$lfs_version"
    # The macOS release is a zip with the same layout; keep the exec bit.
    python3 -I -c 'import os, sys, zipfile
root, name = sys.argv[2], sys.argv[3]
with zipfile.ZipFile(sys.argv[1], "w") as z:
    for member in (name + "/git-lfs", name + "/README.md"):
        z.write(os.path.join(root, member), member)' \
      "$PAYLOADS/git-lfs-darwin-$arch-v$lfs_version.zip" "$TEST_ROOT/lfs-darwin-$arch" "git-lfs-$lfs_version"
  done
  for os in linux mac; do
    for arch in x64 arm64; do
      mkdir -p "$TEST_ROOT/agy-$os-$arch"
      printf '#!/bin/sh\necho "agy %s %s auto-update=${AGY_CLI_DISABLE_AUTO_UPDATE:-unset}"\n' \
        "$os" "$arch" >"$TEST_ROOT/agy-$os-$arch/antigravity"
      printf 'resource\n' >"$TEST_ROOT/agy-$os-$arch/resource.txt"
      chmod +x "$TEST_ROOT/agy-$os-$arch/antigravity"
      tar -czf "$PAYLOADS/agy_cli_${os}_${arch}.tar.gz" -C "$TEST_ROOT/agy-$os-$arch" antigravity resource.txt
    done
  done
  for os in linux darwin; do
    for arch in amd64 arm64; do
      mkdir -p "$PAYLOADS/kubectl/$os/$arch"
      printf '#!/bin/sh\necho kubectl %s %s\n' "$os" "$arch" >"$PAYLOADS/kubectl/$os/$arch/kubectl"
    done
  done
  # A fake uv whose `tool install azure-cli==V` lays out what the real one
  # does: an environment under UV_TOOL_DIR and a link in UV_TOOL_BIN_DIR.
  for target in x86_64-unknown-linux-gnu aarch64-unknown-linux-gnu; do
    mkdir -p "$TEST_ROOT/uv-build/uv-$target"
    cat >"$TEST_ROOT/uv-build/uv-$target/uv" <<'UV'
#!/usr/bin/env bash
echo "uv $*" >>"$STATE/uv-calls"
[[ "$1 $2" == "tool install" ]] || exit 3
spec=${*: -1}
version=${spec#azure-cli==}
env=$UV_TOOL_DIR/azure-cli
rm -rf "$env"
mkdir -p "$env/bin" "$env/lib/python3.12/site-packages/azure_cli-$version.dist-info" "$UV_TOOL_BIN_DIR"
printf '#!/bin/sh\necho az %s\n' "$version" >"$env/bin/az"
chmod +x "$env/bin/az"
ln -sfn "$env/bin/az" "$UV_TOOL_BIN_DIR/az"
UV
    chmod +x "$TEST_ROOT/uv-build/uv-$target/uv"
    tar -czf "$PAYLOADS/uv-$target.tar.gz" -C "$TEST_ROOT/uv-build" "uv-$target"
  done
  write_pins

  stub_command curl '
    out="" url=""
    while (($#)); do
      case "$1" in
        --output) out=$2; shift ;;
        https://*) url=$1 ;;
      esac
      shift
    done
    echo "$url" >>"$PAYLOADS/downloads"
    if [[ "$url" == */agy/agy_cli_* && -n "${FIXTURE_EXTERNAL_AGY:-}" ]]; then
      ln -sfn "$FIXTURE_EXTERNAL_AGY" "$HOME/.local/bin/agy"
    fi
    case "$url" in
      */kubectl)
        if [[ -n "${FIXTURE_KUBECTL_RACE:-}" ]]; then
          printf "%s\n" custom >"$HOME/.local/bin/kubectl"
        fi
        cp "$PAYLOADS/kubectl/${url#*/kubectl-bin/}" "$out" ;;
      *) cp "$PAYLOADS/${url##*/}" "$out" ;;
    esac
  '
  stub_command claude '
    set -euo pipefail
    case "$*" in
      "plugin marketplace list --json")
        if [[ -f "$STATE/ref" ]]; then
          jq -n --arg ref "$(cat "$STATE/ref")" "[{name: \"gambtho-skills\", repo: \"gambtho/gambtho-skills\", ref: \$ref}]"
        else
          echo "[]"
        fi ;;
      "plugin list --json")
        if [[ -f "$STATE/version" ]]; then
          jq -n --arg v "$(cat "$STATE/version")" "[{id: \"gambtho-skills@gambtho-skills\", version: \$v, enabled: true, scope: \"user\"}]"
        else
          echo "[]"
        fi ;;
      "plugin marketplace add gambtho/gambtho-skills@"*" --scope user")
        echo "$*" >>"$STATE/calls"; echo "${4#*@}" >"$STATE/ref" ;;
      "plugin install gambtho-skills@gambtho-skills --scope user")
        echo "$*" >>"$STATE/calls"; ref=$(cat "$STATE/ref"); echo "${ref#v}" >"$STATE/version" ;;
      *) echo "unexpected claude $*" >&2; exit 97 ;;
    esac
  '
  # Anything that would touch the login shell, services, terminal runtimes or lanes.
  local name
  for name in sudo chsh usermod systemctl systemd-run loginctl busctl dbus-send herdr rex lane; do
    stub_command "$name" "echo \"$name \$*\" >>\"$TEST_ROOT/forbidden\"; exit 1"
  done
}

digest() { sha256sum "$1" | awk '{print $1}'; }

write_pins() {
  cp "$REPO_ROOT/config/versions.env" "$FIXTURE/config/versions.env"
  cat >>"$FIXTURE/config/versions.env" <<EOF
CODEX_RELEASE_BASE=https://example.test/codex
CODEX_PACKAGE_LINUX_X86_64_SHA256=$(digest "$PAYLOADS/codex-package-x86_64-unknown-linux-musl.tar.gz")
CODEX_PACKAGE_LINUX_AARCH64_SHA256=$(digest "$PAYLOADS/codex-package-aarch64-unknown-linux-musl.tar.gz")
CODEX_PACKAGE_DARWIN_X86_64_SHA256=$(digest "$PAYLOADS/codex-package-x86_64-apple-darwin.tar.gz")
CODEX_PACKAGE_DARWIN_AARCH64_SHA256=$(digest "$PAYLOADS/codex-package-aarch64-apple-darwin.tar.gz")
CODERABBIT_RELEASE_BASE=https://example.test/coderabbit
CODERABBIT_LINUX_X64_SHA256=$(digest "$PAYLOADS/coderabbit-linux-x64.zip")
CODERABBIT_LINUX_ARM64_SHA256=$(digest "$PAYLOADS/coderabbit-linux-arm64.zip")
CODERABBIT_DARWIN_X64_SHA256=$(digest "$PAYLOADS/coderabbit-darwin-x64.zip")
CODERABBIT_DARWIN_ARM64_SHA256=$(digest "$PAYLOADS/coderabbit-darwin-arm64.zip")
JQ_RELEASE_BASE=https://example.test/jq
JQ_LINUX_AMD64_SHA256=$(digest "$PAYLOADS/jq-linux-amd64")
JQ_LINUX_ARM64_SHA256=$(digest "$PAYLOADS/jq-linux-arm64")
JQ_MACOS_AMD64_SHA256=$(digest "$PAYLOADS/jq-macos-amd64")
JQ_MACOS_ARM64_SHA256=$(digest "$PAYLOADS/jq-macos-arm64")
KUBECTL_RELEASE_BASE=https://example.test/kubectl-bin
KUBECTL_LINUX_AMD64_SHA256=$(digest "$PAYLOADS/kubectl/linux/amd64/kubectl")
KUBECTL_LINUX_ARM64_SHA256=$(digest "$PAYLOADS/kubectl/linux/arm64/kubectl")
KUBECTL_DARWIN_AMD64_SHA256=$(digest "$PAYLOADS/kubectl/darwin/amd64/kubectl")
KUBECTL_DARWIN_ARM64_SHA256=$(digest "$PAYLOADS/kubectl/darwin/arm64/kubectl")
UV_RELEASE_BASE=https://example.test/uv
UV_LINUX_X86_64_SHA256=$(digest "$PAYLOADS/uv-x86_64-unknown-linux-gnu.tar.gz")
UV_LINUX_AARCH64_SHA256=$(digest "$PAYLOADS/uv-aarch64-unknown-linux-gnu.tar.gz")
AGY_RELEASE_BASE=https://example.test/agy
AGY_LINUX_X64_SHA256=$(digest "$PAYLOADS/agy_cli_linux_x64.tar.gz")
AGY_LINUX_ARM64_SHA256=$(digest "$PAYLOADS/agy_cli_linux_arm64.tar.gz")
AGY_MAC_X64_SHA256=$(digest "$PAYLOADS/agy_cli_mac_x64.tar.gz")
AGY_MAC_ARM64_SHA256=$(digest "$PAYLOADS/agy_cli_mac_arm64.tar.gz")
GIT_LFS_RELEASE_BASE=https://example.test/git-lfs
GIT_LFS_LINUX_AMD64_SHA256=$(digest "$PAYLOADS/git-lfs-linux-amd64-v$(sed -n 's/^GIT_LFS_VERSION=//p' "$REPO_ROOT/config/versions.env").tar.gz")
GIT_LFS_LINUX_ARM64_SHA256=$(digest "$PAYLOADS/git-lfs-linux-arm64-v$(sed -n 's/^GIT_LFS_VERSION=//p' "$REPO_ROOT/config/versions.env").tar.gz")
GIT_LFS_DARWIN_AMD64_SHA256=$(digest "$PAYLOADS/git-lfs-darwin-amd64-v$(sed -n 's/^GIT_LFS_VERSION=//p' "$REPO_ROOT/config/versions.env").zip")
GIT_LFS_DARWIN_ARM64_SHA256=$(digest "$PAYLOADS/git-lfs-darwin-arm64-v$(sed -n 's/^GIT_LFS_VERSION=//p' "$REPO_ROOT/config/versions.env").zip")
EOF
  source "$FIXTURE/config/versions.env"
}

# A lane PATH whose system part already has jq, as most workers do.
system_jq() {
  ln -s "$REAL_JQ" "$SYSTEM_BIN/jq"
}

# Every directory, file and link under HOME, with mode and content digest or
# link target.
snapshot_home() {
  (
    cd "$HOME"
    find . -print | LC_ALL=C sort | while IFS= read -r path; do
      if [[ -L "$path" ]]; then
        printf '%s -> %s\n' "$path" "$(readlink "$path")"
      elif [[ -d "$path" ]]; then
        printf '%s/ %s\n' "$path" "$(stat -c %a "$path")"
      else
        printf '%s %s %s\n' "$path" "$(stat -c %a "$path")" "$(digest "$path")"
      fi
    done
  )
}

@test "usage: exactly one of --check or --apply" {
  run bash "$INSTALLER"
  [ "$status" -eq 2 ]
  run bash "$INSTALLER" --apply --check
  [ "$status" -eq 2 ]
  run bash "$INSTALLER" --force
  [ "$status" -eq 2 ]
}

@test "--check reports what it would do and changes nothing" {
  system_jq
  snapshot_home >"$TEST_ROOT/before"

  run bash "$INSTALLER" --check

  [ "$status" -eq 0 ]
  [[ "$output" == *"[dry-run] Would add the gambtho-skills marketplace at gambtho/gambtho-skills@$TAG"* ]]
  [[ "$output" == *"[dry-run] Would install codex $CODEX_VERSION."* ]]
  [[ "$output" == *"[dry-run] Would install coderabbit $CODERABBIT_CLI_VERSION."* ]]
  [[ "$output" == *"[dry-run] Would install agy $AGY_VERSION."* ]]
  [[ "$output" == *"jq is already at $SYSTEM_BIN/jq; leaving it."* ]]
  [[ "$output" == *"codex login --device-auth"* ]]
  [[ "$output" == *"coderabbit auth login"* ]]
  [[ "$output" == *"[dry-run] Would install kubectl $KUBECTL_VERSION."* ]]
  [[ "$output" == *"[dry-run] Would run: uv tool install azure-cli==$AZURE_CLI_VERSION"* ]]
  [[ "$output" == *"az login --use-device-code"* ]]
  [ ! -e "$STATE/uv-calls" ]
  [ ! -e "$PAYLOADS/downloads" ]
  [ ! -e "$STATE/calls" ]
  snapshot_home | diff "$TEST_ROOT/before" -
}

@test "--apply installs the plugin and both review CLIs, and a second run changes nothing" {
  system_jq
  run bash "$INSTALLER" --apply

  [ "$status" -eq 0 ]
  [ "$(cat "$STATE/calls")" = "plugin marketplace add gambtho/gambtho-skills@$TAG --scope user
plugin install gambtho-skills@gambtho-skills --scope user" ]
  [ "$(readlink "$HOME/.local/bin/codex")" = "$SHARE/codex-$CODEX_VERSION/bin/codex" ]
  [ "$(readlink "$HOME/.local/bin/coderabbit")" = "$SHARE/coderabbit-$CODERABBIT_CLI_VERSION/coderabbit" ]
  [ "$(readlink "$HOME/.local/bin/agy")" = "$SHARE/agy-$AGY_VERSION/agy" ]
  [ "$("$HOME/.local/bin/codex")" = "codex-cli unknown-linux-musl x86_64" ]
  [ "$("$HOME/.local/bin/coderabbit")" = "coderabbit linux x64" ]
  [ "$("$HOME/.local/bin/agy")" = "agy linux x64 auto-update=true" ]
  [ "$(cat "$SHARE/agy-$AGY_VERSION/resource.txt")" = resource ]
  ln -s "$HOME/.local/bin/agy" "$HOME/.local/bin/agy-hop"
  [ "$("$HOME/.local/bin/agy-hop")" = "agy linux x64 auto-update=true" ]
  # Codex keeps its package layout, so it finds its bundled sandbox helper.
  [ -f "$SHARE/codex-$CODEX_VERSION/codex-resources/bwrap" ]
  [ ! -e "$HOME/.local/bin/jq" ]
  [ "$(readlink "$HOME/.local/bin/kubectl")" = "$SHARE/kubectl-$KUBECTL_VERSION/kubectl" ]
  [ "$("$HOME/.local/bin/kubectl")" = "kubectl linux amd64" ]
  [ "$("$HOME/.local/bin/az")" = "az $AZURE_CLI_VERSION" ]
  [ -f "$HOME/.local/bin/.dotfiles-agy-launcher.lock" ]
  [ -z "$(find "$SHARE" "$HOME/.local/bin" -mindepth 1 -name '.*' ! -path "$HOME/.local/bin/.dotfiles-agy-launcher.lock")" ]

  rm -f "$PAYLOADS/downloads" "$STATE/calls"
  # The same worker can add Pi without changing how Claude's plugin converges.
  stub_command pi 'touch "$TEST_ROOT/pi-called"; exit 1'
  snapshot_home >"$TEST_ROOT/before"
  run bash "$INSTALLER" --apply

  [ "$status" -eq 0 ]
  [ ! -e "$TEST_ROOT/pi-called" ]
  [[ "$output" == *"Claude Code has gambtho-skills@gambtho-skills ${TAG#v}."* ]]
  [[ "$output" == *"codex $CODEX_VERSION is installed."* ]]
  [[ "$output" == *"coderabbit $CODERABBIT_CLI_VERSION is installed."* ]]
  [[ "$output" == *"agy $AGY_VERSION is installed."* ]]
  [[ "$output" == *"kubectl $KUBECTL_VERSION is installed."* ]]
  [[ "$output" == *"az (azure-cli $AZURE_CLI_VERSION) is installed."* ]]
  [ ! -e "$PAYLOADS/downloads" ]
  [ ! -e "$STATE/calls" ]
  [ "$(wc -l <"$STATE/uv-calls")" -eq 1 ]
  snapshot_home | diff "$TEST_ROOT/before" -
}

@test "--apply leaves shell profiles, PATH files, user units, terminal and lanes state alone" {
  mkdir -p "$HOME/.config/environment.d" "$HOME/.config/systemd/user" "$HOME/.config/rex" "$HOME/.config/herdr" \
    "$HOME/.developerlanes/project/reports" "$HOME/.local/bin" "$XDG_DATA_HOME"
  local file
  for file in .profile .bashrc .bash_profile .zshrc .zprofile .zshenv .pam_environment \
    .config/environment.d/10-path.conf .config/systemd/user/lanes-worker.service \
    .config/rex/config.toml .config/herdr/config.toml .developerlanes/project/reports/1-REPORT.md; do
    echo "original $file" >"$HOME/$file"
  done
  snapshot_home >"$TEST_ROOT/before"

  run bash "$INSTALLER" --apply

  [ "$status" -eq 0 ]
  [ ! -e "$TEST_ROOT/forbidden" ]
  # Nothing changed or disappeared; allow the launcher lock, tool links,
  # Claude settings (attribution off), and contents of the tool folders.
  run diff "$TEST_ROOT/before" <(snapshot_home)
  [[ "$output" == *"> ./.local/bin/codex -> "* ]]
  [ -z "$(grep '^<' <<<"$output")" ]
  [ -z "$(grep '^>' <<<"$output" | grep -v -e '^> ./.local/bin/codex -> ' -e '^> ./.local/bin/coderabbit -> ' \
    -e '^> ./.local/bin/agy -> ' -e '^> \./\.local/bin/\.dotfiles-agy-launcher\.lock 600 ' \
    -e '^> ./.local/bin/jq -> ' -e '^> ./.local/bin/git-lfs -> ' -e '^> ./.local/bin/python -> ' \
    -e '^> ./.local/bin/node -> ' -e '^> ./.local/bin/np[mx] -> ' \
    -e '^> ./.local/bin/kubectl -> ' -e '^> ./.local/bin/az -> ' \
    -e '^> ./.local/share/uv[/ ]' \
    -e '^> ./.local/share/lane-worker[/ ]' -e '^> ./.claude/ ' -e '^> ./.claude/settings.json ')" ]
}

@test "a file it did not link, or a tool lanes already find, is left alone" {
  mkdir -p "$HOME/.local/bin"
  printf '#!/bin/sh\necho own codex\n' >"$HOME/.local/bin/codex"
  printf '#!/bin/sh\necho system coderabbit\n' >"$SYSTEM_BIN/coderabbit"
  chmod +x "$HOME/.local/bin/codex" "$SYSTEM_BIN/coderabbit"
  system_jq

  run bash "$INSTALLER" --apply

  [ "$status" -eq 0 ]
  [[ "$output" == *"$HOME/.local/bin/codex was not installed by this script; leaving it."* ]]
  [[ "$output" == *"coderabbit is already at $SYSTEM_BIN/coderabbit; leaving it."* ]]
  [ "$("$HOME/.local/bin/codex")" = "own codex" ]
  [ ! -e "$HOME/.local/bin/coderabbit" ]
  [ ! -e "$PAYLOADS/downloads" ] || ! grep -q -e codex -e coderabbit "$PAYLOADS/downloads"
}

@test "a tool only on the interactive PATH is still installed for lanes" {
  system_jq
  stub_command coderabbit 'echo interactive coderabbit'

  run bash "$INSTALLER" --apply

  [ "$status" -eq 0 ]
  [ "$(readlink "$HOME/.local/bin/coderabbit")" = "$SHARE/coderabbit-$CODERABBIT_CLI_VERSION/coderabbit" ]
}

@test "a new pin relinks a build it installed and keeps the old folder" {
  system_jq
  mkdir -p "$SHARE/codex-0.0.1/bin" "$HOME/.local/bin"
  printf '#!/bin/sh\necho old\n' >"$SHARE/codex-0.0.1/bin/codex"
  chmod +x "$SHARE/codex-0.0.1/bin/codex"
  ln -s "$SHARE/codex-0.0.1/bin/codex" "$HOME/.local/bin/codex"

  run bash "$INSTALLER" --check
  [[ "$output" == *"[dry-run] Would replace codex $CODEX_VERSION."* ]]
  run bash "$INSTALLER" --apply

  [ "$status" -eq 0 ]
  [ "$(readlink "$HOME/.local/bin/codex")" = "$SHARE/codex-$CODEX_VERSION/bin/codex" ]
  [ -x "$SHARE/codex-0.0.1/bin/codex" ]
}

@test "a broken folder for the pinned version is replaced, not reused" {
  system_jq
  mkdir -p "$SHARE/codex-$CODEX_VERSION/bin"

  run bash "$INSTALLER" --apply

  [ "$status" -eq 0 ]
  [ "$("$HOME/.local/bin/codex")" = "codex-cli unknown-linux-musl x86_64" ]
  [ -z "$(find "$SHARE" -mindepth 1 -maxdepth 1 -name '.staging-*')" ]
}

@test "a digest mismatch fails and links nothing" {
  system_jq
  printf 'tampered\n' >>"$PAYLOADS/codex-package-x86_64-unknown-linux-musl.tar.gz"

  run bash "$INSTALLER" --apply

  [ "$status" -ne 0 ]
  [[ "$output" == *"checksum mismatch"* ]]
  [ ! -e "$HOME/.local/bin/codex" ]
  [ ! -e "$SHARE/codex-$CODEX_VERSION" ]
  [ -z "$(find "$SHARE" -mindepth 1 -maxdepth 1 -name '.staging-*')" ]
}

@test "an agy digest mismatch is refused before its link is published" {
  system_jq
  run bash "$INSTALLER" --apply
  [ "$status" -eq 0 ]
  rm -f "$HOME/.local/bin/agy"
  rm -rf "$SHARE/agy-$AGY_VERSION"
  rm -f "$PAYLOADS/downloads"
  printf 'tampered\n' >>"$PAYLOADS/agy_cli_linux_x64.tar.gz"

  run bash "$INSTALLER" --apply

  [ "$status" -ne 0 ]
  [[ "$output" == *"checksum mismatch"* ]]
  [ ! -e "$HOME/.local/bin/agy" ]
  [ ! -e "$SHARE/agy-$AGY_VERSION" ]
  grep -qx 'https://example.test/agy/agy_cli_linux_x64.tar.gz' "$PAYLOADS/downloads"
  [ -z "$(find "$SHARE" -mindepth 1 -maxdepth 1 -name '.staging-*')" ]
}

point_agy_at_newer_fixture() {
  cp -R "$SHARE/agy-$AGY_VERSION" "$SHARE/agy-99.0.0"
  ln -sfn "$SHARE/agy-99.0.0/agy" "$HOME/.local/bin/agy"
  rm -f "$PAYLOADS/downloads"
}

@test "Antigravity advances an older managed link but does not downgrade a usable newer one" {
  local agy="$HOME/.local/bin/agy"
  mkdir -p "$SHARE/agy-0.0.1" "${agy%/*}"
  ln -s "$SHARE/agy-0.0.1/agy" "$agy"
  run bash "$INSTALLER" --apply
  [ "$status" -eq 0 ]
  [ "$(readlink "$agy")" = "$SHARE/agy-$AGY_VERSION/agy" ]
  point_agy_at_newer_fixture

  run bash "$INSTALLER" --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"not downgrading"* ]]
  [ "$(readlink "$agy")" = "$SHARE/agy-99.0.0/agy" ]
  [ "$("$agy")" = "agy linux x64 auto-update=true" ]
  [ ! -e "$PAYLOADS/downloads" ]
}

@test "Antigravity worker upgrade preserves a launcher changed during download" {
  local agy="$HOME/.local/bin/agy" external="$TEST_ROOT/external-agy"
  mkdir -p "$SHARE/agy-0.0.1" "${agy%/*}"
  ln -s "$SHARE/agy-0.0.1/agy" "$agy"
  printf '#!/bin/sh\necho external-agy\n' >"$external"
  chmod +x "$external"

  run env FIXTURE_EXTERNAL_AGY="$external" bash "$INSTALLER" --apply
  [ "$status" -ne 0 ]
  [[ "$output" == *"Antigravity CLI destination changed during install"* ]]
  [ "$(readlink "$agy")" = "$external" ]
  [ "$("$agy")" = "external-agy" ]
  [ ! -e "$SHARE/agy-$AGY_VERSION" ]
  [ -z "$(find "$SHARE" -name '.agy-staging-*')" ]
}

@test "Antigravity rejects a newer link with a missing launcher or fingerprint mismatch" {
  local newer="$SHARE/agy-99.0.0"
  run bash "$INSTALLER" --apply
  [ "$status" -eq 0 ]
  point_agy_at_newer_fixture
  rm "$newer/agy"

  run bash "$INSTALLER" --check
  [ "$status" -ne 0 ]
  [[ "$output" == *"agy 99.0.0 has a missing or unusable launcher"* ]]
  run bash "$INSTALLER" --apply
  [ "$status" -ne 0 ]
  [[ "$output" == *"agy 99.0.0 has a missing or unusable launcher"* ]]
  [ "$(readlink "$HOME/.local/bin/agy")" = "$newer/agy" ]
  [ ! -e "$PAYLOADS/downloads" ]

  cp "$SHARE/agy-$AGY_VERSION/agy" "$newer/agy"
  printf '\n# changed\n' >>"$newer/antigravity"
  run bash "$INSTALLER" --apply
  [ "$status" -ne 0 ]
  [[ "$output" == *"binary fingerprint mismatch"* ]]
  [ "$(readlink "$HOME/.local/bin/agy")" = "$newer/agy" ]
  [ ! -e "$PAYLOADS/downloads" ]
}

@test "an agy binary changed after installation is repaired from the pinned archive" {
  system_jq
  run bash "$INSTALLER" --apply
  [ "$status" -eq 0 ]
  printf '#!/bin/sh\necho drifted agy\n' >"$SHARE/agy-$AGY_VERSION/antigravity"
  chmod +x "$SHARE/agy-$AGY_VERSION/antigravity"
  rm -f "$PAYLOADS/downloads"

  run bash "$INSTALLER" --check
  [ "$status" -eq 0 ]
  [[ "$output" == *"[dry-run] Would repair agy $AGY_VERSION."* ]]
  [ ! -e "$PAYLOADS/downloads" ]

  run bash "$INSTALLER" --apply
  [ "$status" -eq 0 ]
  [ "$("$HOME/.local/bin/agy")" = "agy linux x64 auto-update=true" ]
  grep -qx 'https://example.test/agy/agy_cli_linux_x64.tar.gz' "$PAYLOADS/downloads"
}

@test "a run after an interrupted one clears its staging and installs" {
  system_jq
  mkdir -p "$SHARE/.staging-old/codex"
  printf 'partial\n' >"$SHARE/.staging-old/codex/partial"

  run bash "$INSTALLER" --apply

  [ "$status" -eq 0 ]
  [ ! -e "$SHARE/.staging-old" ]
  [ "$("$HOME/.local/bin/codex")" = "codex-cli unknown-linux-musl x86_64" ]
}

@test "aarch64 boxes get the arm64 builds" {
  ARTIFACT_ARCH=aarch64 run bash "$INSTALLER" --apply

  [ "$status" -eq 0 ]
  [ "$("$HOME/.local/bin/codex")" = "codex-cli unknown-linux-musl aarch64" ]
  [ "$("$HOME/.local/bin/coderabbit")" = "coderabbit linux arm64" ]
  [ "$("$HOME/.local/bin/agy")" = "agy linux arm64 auto-update=true" ]
  grep -qx 'https://example.test/jq/jq-linux-arm64' "$PAYLOADS/downloads"
  grep -qx 'https://example.test/agy/agy_cli_linux_arm64.tar.gz' "$PAYLOADS/downloads"
}

@test "Pi-only workers can check and install shared tools without Claude Code" {
  rm "$STUB_BIN/claude"
  stub_command pi 'touch "$TEST_ROOT/pi-called"; exit 1'

  run bash "$INSTALLER" --check
  [ "$status" -eq 0 ]
  [[ "$output" == *"claude not installed (optional)"* ]]
  [[ "$output" == *"Would install codex"* ]]
  [ ! -e "$PAYLOADS/downloads" ]
  [ ! -e "$HOME/.local/bin" ]

  run bash "$INSTALLER" --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"claude not installed (optional)"* ]]
  [ "$("$HOME/.local/bin/codex")" = "codex-cli unknown-linux-musl x86_64" ]
  [ ! -e "$HOME/.claude/settings.json" ]
  [ ! -e "$STATE/calls" ]
  [ ! -e "$TEST_ROOT/pi-called" ]
}

@test "python3 is needed only when coderabbit must be downloaded" {
  system_jq
  run bash "$INSTALLER" --apply
  [ "$status" -eq 0 ]

  # Everything current: no python3 needed.
  local tools="$TEST_ROOT/no-python-bin" tool
  mkdir -p "$tools"
  for tool in bash sh env cat cp mv rm ln mkdir mktemp chmod dirname uname awk sed tr \
    sha256sum tar gzip readlink grep jq; do
    ln -s "$(command -v "$tool")" "$tools/$tool"
  done
  PATH="$STUB_BIN:$tools" run bash "$INSTALLER" --apply
  [ "$status" -eq 0 ]

  rm "$HOME/.local/bin/coderabbit"
  PATH="$STUB_BIN:$tools" run bash "$INSTALLER" --apply
  [ "$status" -ne 0 ]
  [[ "$output" == *"python3 is needed to install coderabbit"* ]]
}

@test "jq is installed first when lanes find none, and the plugin installer uses it" {
  # An interactive PATH without jq; the fake claude uses the real one directly.
  local tools="$TEST_ROOT/no-jq-bin" tool
  mkdir -p "$tools"
  for tool in bash sh env cat cp mv rm ln mkdir mktemp chmod dirname basename uname awk sed sort tr \
    sha256sum tar gzip python3 readlink grep wc ls find; do
    ln -s "$(command -v "$tool")" "$tools/$tool"
  done
  sed -i "s|jq -n|$REAL_JQ -n|g" "$STUB_BIN/claude"

  PATH="$STUB_BIN:$tools" run bash "$INSTALLER" --apply

  [ "$status" -eq 0 ]
  [[ "$output" == *"Installed jq $JQ_VERSION"* ]]
  [[ "$output" == *"Claude Code has gambtho-skills@gambtho-skills ${TAG#v}."* ]]
  [ "$(head -1 "$PAYLOADS/downloads")" = "https://example.test/jq/jq-linux-amd64" ]
  [ "$(readlink "$HOME/.local/bin/jq")" = "$SHARE/jq-$JQ_VERSION/jq" ]
}

@test "git-lfs is installed where lanes find none, and its pin follows mise" {
  system_jq
  run bash "$INSTALLER" --check
  [[ "$output" == *"[dry-run] Would install git-lfs $GIT_LFS_VERSION."* ]]

  run bash "$INSTALLER" --apply
  [ "$status" -eq 0 ]
  [ "$(readlink "$HOME/.local/bin/git-lfs")" = "$SHARE/git-lfs-$GIT_LFS_VERSION/git-lfs-$GIT_LFS_VERSION/git-lfs" ]
  [ "$("$HOME/.local/bin/git-lfs")" = "git-lfs linux amd64" ]
  # Only the binary is unpacked.
  [ "$(find "$SHARE/git-lfs-$GIT_LFS_VERSION" -type f)" = "$SHARE/git-lfs-$GIT_LFS_VERSION/git-lfs-$GIT_LFS_VERSION/git-lfs" ]
  grep -Eq "^git-lfs = \"$GIT_LFS_VERSION\"$" "$REPO_ROOT/config/mise/config.toml"

  rm "$HOME/.local/bin/git-lfs"
  printf '#!/bin/sh\n' >"$SYSTEM_BIN/git-lfs"
  chmod +x "$SYSTEM_BIN/git-lfs"
  run bash "$INSTALLER" --apply
  [[ "$output" == *"git-lfs is already at $SYSTEM_BIN/git-lfs; leaving it."* ]]
  [ ! -e "$HOME/.local/bin/git-lfs" ]
}

@test "python links to the system python3 only when lanes find no python" {
  system_jq
  run bash "$INSTALLER" --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"No python3 where lanes look"* ]]
  [ ! -e "$HOME/.local/bin/python" ]

  printf '#!/bin/sh\necho system python3\n' >"$SYSTEM_BIN/python3"
  chmod +x "$SYSTEM_BIN/python3"
  run bash "$INSTALLER" --check
  [[ "$output" == *"[dry-run] Would link $HOME/.local/bin/python to $SYSTEM_BIN/python3."* ]]
  [ ! -e "$HOME/.local/bin/python" ]

  run bash "$INSTALLER" --apply
  [ "$status" -eq 0 ]
  [ "$(readlink "$HOME/.local/bin/python")" = "$SYSTEM_BIN/python3" ]
  [ "$("$HOME/.local/bin/python")" = "system python3" ]
  run bash "$INSTALLER" --apply
  [[ "$output" == *"python links to $SYSTEM_BIN/python3."* ]]

  # A python lanes already find, or a file it did not make, is left alone.
  rm "$HOME/.local/bin/python"
  printf '#!/bin/sh\n' >"$SYSTEM_BIN/python"
  chmod +x "$SYSTEM_BIN/python"
  run bash "$INSTALLER" --apply
  [[ "$output" == *"python is already at $SYSTEM_BIN/python; leaving it."* ]]
  [ ! -e "$HOME/.local/bin/python" ]
  rm "$SYSTEM_BIN/python"
  printf '#!/bin/sh\necho own\n' >"$HOME/.local/bin/python"
  chmod +x "$HOME/.local/bin/python"
  run bash "$INSTALLER" --apply
  [[ "$output" == *"$HOME/.local/bin/python was not installed by this script; leaving it."* ]]
  [ "$("$HOME/.local/bin/python")" = own ]
}

# A fake mise whose `mise where node` names $MISE_NODE when that has bin/node,
# as the real one does for an installed Node and fails for a missing one.
stub_mise_node() {
  MISE_INSTALLS="$HOME/.local/share/mise/installs"
  write_mise_node_stub "$STUB_BIN/mise"
}

write_mise_node_stub() {
  cat >"$1" <<'SCRIPT'
#!/bin/bash
[[ "$1" == where && "$#" -eq 2 && "$PWD" == "$HOME" ]] || exit 1
case "$2" in
  node) root=$MISE_NODE ;;
  go) root=$MISE_GO ;;
  *) exit 1 ;;
esac
[[ -n "$root" && -x "$root/bin/$2" ]] || exit 1
printf '%s\n' "$root"
SCRIPT
  chmod +x "$1"
}

mise_node_version() {
  local root="$MISE_INSTALLS/node/$1" name
  mkdir -p "$root/bin" "$root/lib/node_modules/npm/bin"
  # Model Node opening a script: verify the path actually exists and preserve
  # argument boundaries so the wrapper is exercised, not just its link target.
  printf '#!/bin/sh\nif [ "$#" -eq 0 ]; then echo node %s; else\n  script=$1; shift\n  [ -f "$script" ] && printf "%%s\\n" %s "${script##*/}" "$@"\nfi\n' "$1" "$1" >"$root/bin/node"
  chmod +x "$root/bin/node"
  for name in npm npx; do
    touch "$root/lib/node_modules/npm/bin/$name-cli.js"
    ln -s "../lib/node_modules/npm/bin/$name-cli.js" "$root/bin/$name"
  done
}

lane_node_cli() {
  PATH="$HOME/.local/bin:$LANE_WORKER_SYSTEM_PATH" /bin/sh -c 'exec "$@"' sh "$@"
}

@test "node links to mise's Node, resolves on the lane PATH, and is idempotent" {
  system_jq
  stub_mise_node
  export MISE_NODE="$MISE_INSTALLS/node/24.11.1"

  run bash "$INSTALLER" --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"mise has no Node installed, so no node link. Run mise install node first."* ]]
  [ ! -e "$HOME/.local/bin/node" ]

  # System Node/npm must not beat the selected mise versions on the lane PATH.
  printf '#!/bin/sh\necho system tool\n' >"$SYSTEM_BIN/node"
  cp "$SYSTEM_BIN/node" "$SYSTEM_BIN/npm"
  chmod +x "$SYSTEM_BIN/node" "$SYSTEM_BIN/npm"
  mise_node_version 24.11.1
  run bash "$INSTALLER" --check
  [[ "$output" == *"[dry-run] Would set up $HOME/.local/bin/node to follow mise's Node."* ]]
  local name
  for name in npm npx; do
    [[ "$output" == *"[dry-run] Would set up $HOME/.local/bin/$name"* ]]
    [ ! -L "$HOME/.local/bin/$name" ]
  done
  [ ! -e "$HOME/.local/bin/node" ]

  run bash "$INSTALLER" --apply
  [ "$status" -eq 0 ]
  assert_symlink_target "$HOME/.local/bin/node" "$SHARE/node/node"
  [ "$(lane_node_cli node)" = "node 24.11.1" ]
  touch "$TEST_ROOT/caller.js"
  run bash -c 'cd "$TEST_ROOT" && exec "$HOME/.local/bin/node" caller.js'
  [ "$status" -eq 0 ]
  [ "$output" = $'24.11.1\ncaller.js' ]
  for name in npm npx; do
    assert_symlink_target "$HOME/.local/bin/$name" "$SHARE/node/$name"
    run lane_node_cli "$name" --version 'two words'
    [ "$status" -eq 0 ]
    [ "$output" = "$(printf '24.11.1\n%s-cli.js\n--version\ntwo words' "$name")" ]
  done
  run bash "$INSTALLER" --apply
  [ "$status" -eq 0 ]
  for name in node npm npx; do
    [[ "$output" == *"$name follows mise's Node."* ]]
  done
}

@test "node, npm and npx follow mise after the old install is removed without reconvergence" {
  system_jq
  stub_mise_node
  mise_node_version 24.11.1
  mise_node_version 24.11.2
  export MISE_NODE="$MISE_INSTALLS/node/24.11.1"
  run bash "$INSTALLER" --apply
  [ "$status" -eq 0 ]

  rm -rf "$MISE_NODE"
  export MISE_NODE="$MISE_INSTALLS/node/24.11.2"
  local failures=0 name expected
  for name in node npm npx; do
    run lane_node_cli "$name"
    if [ "$name" = node ]; then
      expected='node 24.11.2'
    else
      expected=$(printf '24.11.2\n%s-cli.js' "$name")
    fi
    if [ "$status" -ne 0 ] || [ "$output" != "$expected" ]; then
      printf '%s: exit %s: %s\n' "$name" "$status" "$output"
      failures=1
    fi
  done
  [ "$failures" -eq 0 ]
}

@test "npm and npx repair direct mise links but leave foreign entries alone" {
  system_jq
  stub_mise_node
  MISE_INSTALLS="$HOME/.local/share/mise data's/installs"
  mise_node_version 24.11.2
  export MISE_NODE="$MISE_INSTALLS/node/24.11.2"
  mkdir -p "$HOME/.local/bin"
  ln -s "$MISE_INSTALLS/node/24.11.1/bin/npm" "$HOME/.local/bin/npm"
  ln -s "../share/mise data's/installs/node/24.11.2/bin/npx" "$HOME/.local/bin/npx"
  run bash "$INSTALLER" --apply
  [ "$status" -eq 0 ]
  [ "$(lane_node_cli npm --version)" = $'24.11.2\nnpm-cli.js\n--version' ]
  [ "$(lane_node_cli npx --version)" = $'24.11.2\nnpx-cli.js\n--version' ]

  rm "$HOME/.local/bin/"{npm,npx}
  printf 'local npm\n' >"$HOME/.local/bin/npm"
  ln -s "$TEST_ROOT/foreign-npx" "$HOME/.local/bin/npx"
  run bash "$INSTALLER" --apply
  [ "$status" -eq 0 ]
  [ "$(<"$HOME/.local/bin/npm")" = 'local npm' ]
  assert_symlink_target "$HOME/.local/bin/npx" "$TEST_ROOT/foreign-npx"
}

@test "lane worker migrates a dangling node link and the old npm and npx wrappers" {
  system_jq
  stub_mise_node
  mise_node_version 24.11.2
  export MISE_NODE="$MISE_INSTALLS/node/24.11.2"
  local old="$MISE_INSTALLS/node/24.11.1" name
  mkdir -p "$HOME/.local/bin" "$SHARE/node"
  ln -s "$old/bin/node" "$HOME/.local/bin/node"
  for name in npm npx; do
    printf '#!/bin/bash\nexec %q %q "$@"\n' "$old/bin/node" \
      "$old/lib/node_modules/npm/bin/$name-cli.js" >"$SHARE/node/$name"
    chmod +x "$SHARE/node/$name"
    ln -s "$SHARE/node/$name" "$HOME/.local/bin/$name"
  done

  run bash "$INSTALLER" --check
  [ "$status" -eq 0 ]
  for name in node npm npx; do
    [[ "$output" == *"[dry-run] Would set up $HOME/.local/bin/$name"* ]]
  done
  assert_symlink_target "$HOME/.local/bin/node" "$old/bin/node"
  grep -Fq "$old/bin/node" "$SHARE/node/npm"
  grep -Fq "$old/bin/node" "$SHARE/node/npx"

  run bash "$INSTALLER" --apply
  [ "$status" -eq 0 ]
  assert_symlink_target "$HOME/.local/bin/node" "$SHARE/node/node"
  [ "$(lane_node_cli node)" = 'node 24.11.2' ]
  [ "$(lane_node_cli npm --version)" = $'24.11.2\nnpm-cli.js\n--version' ]
  [ "$(lane_node_cli npx --version)" = $'24.11.2\nnpx-cli.js\n--version' ]
}

@test "node adopts a relative link into another mise Node version" {
  system_jq
  stub_mise_node
  mise_node_version 24.11.2
  export MISE_NODE="$MISE_INSTALLS/node/24.11.2"
  OLD_NODE="$MISE_INSTALLS/node/24.11.1/bin/node"
  mkdir -p "$(dirname "$OLD_NODE")" "$HOME/.local/bin"
  printf '#!/bin/sh\necho old node\n' >"$OLD_NODE"
  chmod +x "$OLD_NODE"
  RELATIVE_NODE=$(python3 -I -c 'import os, sys; print(os.path.relpath(sys.argv[1], sys.argv[2]))' \
    "$OLD_NODE" "$HOME/.local/bin")
  ln -s "$RELATIVE_NODE" "$HOME/.local/bin/node"

  run bash "$INSTALLER" --apply

  [ "$status" -eq 0 ]
  assert_symlink_target "$HOME/.local/bin/node" "$SHARE/node/node"
  [ "$("$HOME/.local/bin/node")" = "node 24.11.2" ]
}

@test "node publication does not overwrite an entry created concurrently" {
  system_jq
  stub_mise_node
  mise_node_version 24.11.1
  export MISE_NODE="$MISE_INSTALLS/node/24.11.1"
  export REAL_PYTHON="$(command -v python3)" RACE_KIND=file
  stub_command python3 '
    if [[ "$2 $3" == "-c "*"os.symlink"* && "$5" == "$HOME/.local/bin/node" &&
      ! -e "$5" && ! -L "$5" ]]; then
      case "$RACE_KIND" in
        symlink) ln -s "$TEST_ROOT/foreign-node" "$5" ;;
        directory) mkdir "$5" ;;
        *) printf "foreign node\n" >"$5" ;;
      esac
    fi
    exec "$REAL_PYTHON" "$@"
  '

  run bash "$INSTALLER" --apply
  [ "$status" -eq 0 ]
  [ ! -L "$HOME/.local/bin/node" ]
  [ "$(cat "$HOME/.local/bin/node")" = "foreign node" ]

  printf '#!/bin/sh\necho foreign node\n' >"$TEST_ROOT/foreign-node"
  for kind in symlink directory; do
    rm -rf "$HOME/.local/bin/node"
    export RACE_KIND="$kind"
    run bash "$INSTALLER" --apply
    [ "$status" -eq 0 ]
    if [[ "$kind" == symlink ]]; then
      [ "$(readlink "$HOME/.local/bin/node")" = "$TEST_ROOT/foreign-node" ]
    else
      [ -d "$HOME/.local/bin/node" ]
      [ ! -e "$HOME/.local/bin/node/node" ]
    fi
  done
}

@test "node lanes already find or a foreign non-symlink is left alone" {
  system_jq
  printf '#!/bin/sh\necho system node\n' >"$SYSTEM_BIN/node"
  chmod +x "$SYSTEM_BIN/node"

  run bash "$INSTALLER" --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"node is already at $SYSTEM_BIN/node; leaving it."* ]]
  [ ! -e "$HOME/.local/bin/node" ]

  rm "$SYSTEM_BIN/node"
  mkdir -p "$HOME/.local/bin"
  printf '#!/bin/sh\necho own node\n' >"$HOME/.local/bin/node"
  chmod +x "$HOME/.local/bin/node"
  stub_mise_node
  mise_node_version 24.11.1
  export MISE_NODE="$MISE_INSTALLS/node/24.11.1"
  run bash "$INSTALLER" --apply
  [ "$status" -eq 0 ]
  [ "$("$HOME/.local/bin/node")" = "own node" ]

  # A link outside mise remains foreign, even while mise has a selected Node.
  rm "$HOME/.local/bin/node"
  FOREIGN_NODE="$TEST_ROOT/foreign-node"
  printf '#!/bin/sh\necho foreign node\n' >"$FOREIGN_NODE"
  chmod +x "$FOREIGN_NODE"
  ln -s "$FOREIGN_NODE" "$HOME/.local/bin/node"
  run bash "$INSTALLER" --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"$HOME/.local/bin/node was not installed by this script; leaving it."* ]]
  [ "$(readlink "$HOME/.local/bin/node")" = "$FOREIGN_NODE" ]

  # A target with parent segments that escapes the installs directory is foreign.
  ESCAPED_NODE="$MISE_INSTALLS/node/../../escape/bin/node"
  mkdir -p "$MISE_INSTALLS/escape/bin"
  printf '#!/bin/sh\necho escaped node\n' >"$MISE_INSTALLS/escape/bin/node"
  chmod +x "$MISE_INSTALLS/escape/bin/node"
  rm "$HOME/.local/bin/node"
  ln -s "$ESCAPED_NODE" "$HOME/.local/bin/node"
  run bash "$INSTALLER" --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"$HOME/.local/bin/node was not installed by this script; leaving it."* ]]
  [ "$(readlink "$HOME/.local/bin/node")" = "$ESCAPED_NODE" ]

  # A custom mise path is not an installs directory. Links to its siblings are
  # external and must remain untouched.
  rm "$HOME/.local/bin/node"
  export MISE_NODE="$TEST_ROOT/custom-node"
  mkdir -p "$MISE_NODE/bin"
  printf '#!/bin/sh\necho custom node\n' >"$MISE_NODE/bin/node"
  chmod +x "$MISE_NODE/bin/node"
  CUSTOM_FOREIGN_NODE="$TEST_ROOT/other-node/bin/node"
  mkdir -p "$(dirname "$CUSTOM_FOREIGN_NODE")"
  printf '#!/bin/sh\necho custom foreign node\n' >"$CUSTOM_FOREIGN_NODE"
  chmod +x "$CUSTOM_FOREIGN_NODE"
  ln -s "$CUSTOM_FOREIGN_NODE" "$HOME/.local/bin/node"
  run bash "$INSTALLER" --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"$HOME/.local/bin/node was not installed by this script; leaving it."* ]]
  [ "$(readlink "$HOME/.local/bin/node")" = "$CUSTOM_FOREIGN_NODE" ]
}

# A fake mise whose `mise where go` names $MISE_GO when that has bin/go, as
# the real one does for an installed Go and fails for a missing one.
stub_mise_go() {
  MISE_INSTALLS="$HOME/.local/share/mise/installs/go"
  stub_command mise '
    [[ "$*" == "where go" && "$PWD" == "$HOME" && -x "$MISE_GO/bin/go" ]] || { echo "go not installed" >&2; exit 1; }
    echo "$MISE_GO"
  '
}

mise_go_version() {
  mkdir -p "$MISE_INSTALLS/$1/bin"
  printf '#!/bin/sh\necho go %s\n' "$1" >"$MISE_INSTALLS/$1/bin/go"
  printf '#!/bin/sh\necho gofmt %s\n' "$1" >"$MISE_INSTALLS/$1/bin/gofmt"
  chmod +x "$MISE_INSTALLS/$1/bin/"*
}

@test "go links to mise's Go only when mise has one, and follows a new mise version" {
  system_jq
  stub_mise_go
  export MISE_GO="$MISE_INSTALLS/1.26.1"
  run bash "$INSTALLER" --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"mise has no Go installed, so no go link. Run mise install go first."* ]]
  [ ! -e "$HOME/.local/bin/go" ]

  mise_go_version 1.26.1
  run bash "$INSTALLER" --check
  [[ "$output" == *"[dry-run] Would link $HOME/.local/bin/go to $MISE_GO/bin/go."* ]]
  [[ "$output" == *"[dry-run] Would link $HOME/.local/bin/gofmt to $MISE_GO/bin/gofmt."* ]]
  [ ! -e "$HOME/.local/bin/go" ]

  run bash "$INSTALLER" --apply
  [ "$status" -eq 0 ]
  [ "$("$HOME/.local/bin/go")" = "go 1.26.1" ]
  [ "$("$HOME/.local/bin/gofmt")" = "gofmt 1.26.1" ]
  run bash "$INSTALLER" --apply
  [[ "$output" == *"go links to $MISE_GO/bin/go."* ]]

  # mise moves to a new patch release; the links follow it.
  mise_go_version 1.26.2
  rm -rf "$MISE_GO"
  export MISE_GO="$MISE_INSTALLS/1.26.2"
  run bash "$INSTALLER" --apply
  [ "$status" -eq 0 ]
  [ "$("$HOME/.local/bin/go")" = "go 1.26.2" ]
  [ "$(readlink "$HOME/.local/bin/gofmt")" = "$MISE_GO/bin/gofmt" ]
  [ -z "$(find "$SHARE" "$HOME/.local/bin" -mindepth 1 -name '.*' ! -path "$HOME/.local/bin/.dotfiles-agy-launcher.lock")" ]
}

@test "a go lanes already find, or a go link it did not make, is left alone" {
  system_jq
  stub_mise_go
  mise_go_version 1.26.1
  export MISE_GO="$MISE_INSTALLS/1.26.1"
  printf '#!/bin/sh\necho system go\n' >"$SYSTEM_BIN/go"
  chmod +x "$SYSTEM_BIN/go"
  run bash "$INSTALLER" --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"go is already at $SYSTEM_BIN/go; leaving it."* ]]
  [ ! -e "$HOME/.local/bin/go" ]
  # gofmt is not in the system folder, so it is linked.
  [ "$(readlink "$HOME/.local/bin/gofmt")" = "$MISE_GO/bin/gofmt" ]

  # A go link the cluster tools made points into lane-worker, not mise.
  rm "$SYSTEM_BIN/go"
  mkdir -p "$SHARE/go-1.26.1/go/bin"
  ln -s "$SHARE/go-1.26.1/go/bin/go" "$HOME/.local/bin/go"
  run bash "$INSTALLER" --apply
  [[ "$output" == *"$HOME/.local/bin/go was not installed by this script; leaving it."* ]]
  [ "$(readlink "$HOME/.local/bin/go")" = "$SHARE/go-1.26.1/go/bin/go" ]

  # Without mise, a go lanes find is reported and nothing changes.
  rm "$STUB_BIN/mise"
  printf '#!/bin/sh\n' >"$SYSTEM_BIN/go"
  chmod +x "$SYSTEM_BIN/go"
  rm "$HOME/.local/bin/go"
  run bash "$INSTALLER" --apply
  [[ "$output" == *"go is already at $SYSTEM_BIN/go; leaving it."* ]]
  [ ! -e "$HOME/.local/bin/go" ]
}

# macOS reports Darwin and arm64 or x86_64. The stub answers uname -s;
# ARTIFACT_ARCH stands in for uname -m.
stub_darwin() {
  stub_command uname 'case "$1" in -s) echo Darwin ;; *) echo "${ARTIFACT_ARCH:-arm64}" ;; esac'
  # Homebrew under a prefix lanes do not see, as on Apple silicon; never the
  # host's own Homebrew.
  export BREW_PREFIX="$TEST_ROOT/homebrew" LANE_WORKER_BREW_CANDIDATES=""
  stub_command brew '
    echo "brew $*" >>"$STATE/brew-calls"
    case "$*" in
      --prefix) echo "$BREW_PREFIX" ;;
      "list --versions azure-cli") [[ ! -x "$BREW_PREFIX/bin/az" ]] || echo "azure-cli 2.93.0" ;;
      "install azure-cli")
        mkdir -p "$BREW_PREFIX/bin"
        printf "#!/bin/sh\necho brew az\n" >"$BREW_PREFIX/bin/az"
        chmod +x "$BREW_PREFIX/bin/az" ;;
      *) exit 1 ;;
    esac
  '
}

@test "macOS on Apple silicon gets the pinned darwin arm64 builds" {
  stub_darwin
  system_jq
  ARTIFACT_ARCH=arm64 run bash "$INSTALLER" --apply

  [ "$status" -eq 0 ]
  [ "$("$HOME/.local/bin/codex")" = "codex-cli apple-darwin aarch64" ]
  [ "$("$HOME/.local/bin/coderabbit")" = "coderabbit darwin arm64" ]
  [ "$("$HOME/.local/bin/agy")" = "agy mac arm64 auto-update=true" ]
  # The macOS git-lfs release is a zip; only the binary is unpacked.
  [ "$("$HOME/.local/bin/git-lfs")" = "git-lfs darwin arm64" ]
  [ "$(find "$SHARE/git-lfs-$GIT_LFS_VERSION" -type f)" = "$SHARE/git-lfs-$GIT_LFS_VERSION/git-lfs-$GIT_LFS_VERSION/git-lfs" ]
  grep -qx "https://example.test/codex/codex-package-aarch64-apple-darwin.tar.gz" "$PAYLOADS/downloads"
  grep -qx "https://example.test/coderabbit/coderabbit-darwin-arm64.zip" "$PAYLOADS/downloads"
  [ "$("$HOME/.local/bin/kubectl")" = "kubectl darwin arm64" ]
  # The Azure CLI comes from Homebrew, linked where lanes look; no uv.
  grep -qx "brew install azure-cli" "$STATE/brew-calls"
  [ "$(readlink "$HOME/.local/bin/az")" = "$BREW_PREFIX/bin/az" ]
  [ "$("$HOME/.local/bin/az")" = "brew az" ]
  [ ! -e "$STATE/uv-calls" ]
  ! grep -q linux "$PAYLOADS/downloads"
  [ ! -e "$TEST_ROOT/forbidden" ]

  rm -f "$PAYLOADS/downloads" "$STATE/brew-calls"
  ARTIFACT_ARCH=arm64 run bash "$INSTALLER" --apply
  [ "$status" -eq 0 ]
  [ ! -e "$PAYLOADS/downloads" ]
  ! grep -q "^brew install" "$STATE/brew-calls"
}

@test "macOS on Intel gets the darwin x86_64 builds, and jq when lanes find none" {
  stub_darwin
  ARTIFACT_ARCH=x86_64 run bash "$INSTALLER" --check
  [ "$status" -eq 0 ]
  [[ "$output" == *"[dry-run] Would install codex $CODEX_VERSION."* ]]
  [ ! -e "$PAYLOADS/downloads" ]

  ARTIFACT_ARCH=x86_64 run bash "$INSTALLER" --apply

  [ "$status" -eq 0 ]
  [ "$("$HOME/.local/bin/codex")" = "codex-cli apple-darwin x86_64" ]
  [ "$("$HOME/.local/bin/coderabbit")" = "coderabbit darwin x64" ]
  [ "$("$HOME/.local/bin/agy")" = "agy mac x64 auto-update=true" ]
  [ "$("$HOME/.local/bin/git-lfs")" = "git-lfs darwin amd64" ]
  [ "$("$HOME/.local/bin/kubectl")" = "kubectl darwin amd64" ]
  grep -qx 'https://example.test/jq/jq-macos-amd64' "$PAYLOADS/downloads"
}

@test "macOS links mise-managed Node for lanes" {
  stub_darwin
  system_jq
  stub_mise_node
  mise_node_version 24.11.1
  export MISE_NODE="$MISE_INSTALLS/node/24.11.1"

  run bash "$INSTALLER" --apply

  [ "$status" -eq 0 ]
  assert_symlink_target "$HOME/.local/bin/node" "$SHARE/node/node"
  [ "$(lane_node_cli node)" = 'node 24.11.1' ]
}

@test "macOS finds Homebrew's mise for Node and Go outside the invoking PATH" {
  stub_darwin
  system_jq
  MISE_INSTALLS="$HOME/.local/share/mise/installs"
  mise_node_version 24.11.1
  export MISE_NODE="$MISE_INSTALLS/node/24.11.1"
  MISE_INSTALLS="$MISE_INSTALLS/go"
  mise_go_version 1.26.1
  export MISE_GO="$MISE_INSTALLS/1.26.1"
  mkdir -p "$BREW_PREFIX/bin"
  write_mise_node_stub "$BREW_PREFIX/bin/mise"
  ! command -v mise

  run bash "$INSTALLER" --apply

  [ "$status" -eq 0 ]
  assert_symlink_target "$HOME/.local/bin/node" "$SHARE/node/node"
  [ "$(lane_node_cli node)" = 'node 24.11.1' ]
  [ "$(lane_node_cli npm --version)" = $'24.11.1\nnpm-cli.js\n--version' ]
  assert_symlink_target "$HOME/.local/bin/go" "$MISE_GO/bin/go"
  assert_symlink_target "$HOME/.local/bin/gofmt" "$MISE_GO/bin/gofmt"

  rm "$HOME/.local/bin/go"
  printf '#!/bin/sh\necho foreign go\n' >"$HOME/.local/bin/go"
  chmod +x "$HOME/.local/bin/go"
  run bash "$INSTALLER" --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"$HOME/.local/bin/go was not installed by this script; leaving it."* ]]
  [ "$("$HOME/.local/bin/go")" = 'foreign go' ]
}

@test "macOS links python to the system python3 like Linux" {
  stub_darwin
  system_jq
  printf '#!/bin/sh\necho system python3\n' >"$SYSTEM_BIN/python3"
  chmod +x "$SYSTEM_BIN/python3"

  run bash "$INSTALLER" --apply

  [ "$status" -eq 0 ]
  [ "$(readlink "$HOME/.local/bin/python")" = "$SYSTEM_BIN/python3" ]
}

@test "macOS without Homebrew says so and installs everything else" {
  stub_darwin
  system_jq
  rm "$STUB_BIN/brew"

  run bash "$INSTALLER" --apply

  [ "$status" -eq 0 ]
  [[ "$output" == *"Homebrew is missing, so no az. Install Homebrew, then rerun."* ]]
  [ ! -e "$HOME/.local/bin/az" ]
  [ -x "$HOME/.local/bin/kubectl" ]
}

@test "macOS leaves an az lanes already find, even with Homebrew's installed" {
  stub_darwin
  system_jq
  printf '#!/bin/sh\necho system az\n' >"$SYSTEM_BIN/az"
  chmod +x "$SYSTEM_BIN/az"
  mkdir -p "$BREW_PREFIX/bin"
  printf '#!/bin/sh\n' >"$BREW_PREFIX/bin/az"
  chmod +x "$BREW_PREFIX/bin/az"

  run bash "$INSTALLER" --apply

  [ "$status" -eq 0 ]
  [[ "$output" == *"Lanes find az at $SYSTEM_BIN/az; not linking Homebrew's."* ]]
  [ ! -e "$HOME/.local/bin/az" ]
  ! grep -q "^brew install" "$STATE/brew-calls"
}

@test "az on Linux: pinned uv unpacked privately, a new pin reinstalls, other installs are left alone" {
  system_jq
  run bash "$INSTALLER" --apply
  [ "$status" -eq 0 ]
  grep -qx "https://example.test/uv/uv-x86_64-unknown-linux-gnu.tar.gz" "$PAYLOADS/downloads"
  # uv itself is not put on anyone's PATH.
  [ ! -e "$HOME/.local/bin/uv" ]
  [ "$(cat "$STATE/uv-calls")" = "uv tool install --quiet azure-cli==$AZURE_CLI_VERSION" ]

  sed -i 's/^AZURE_CLI_VERSION=.*/AZURE_CLI_VERSION=9.9.9/' "$FIXTURE/config/versions.env"
  rm -f "$PAYLOADS/downloads"
  run bash "$INSTALLER" --check
  [[ "$output" == *"[dry-run] Would run: uv tool install azure-cli==9.9.9"* ]]
  run bash "$INSTALLER" --apply
  [ "$status" -eq 0 ]
  [ "$("$HOME/.local/bin/az")" = "az 9.9.9" ]
  [ ! -e "$PAYLOADS/downloads" ]

  # A ~/.local/bin/az that uv did not link is left alone.
  rm "$HOME/.local/bin/az"
  printf '#!/bin/sh\necho own az\n' >"$HOME/.local/bin/az"
  rm "$STATE/uv-calls"
  run bash "$INSTALLER" --apply
  [[ "$output" == *"$HOME/.local/bin/az was not installed by uv; leaving it."* ]]
  [ ! -e "$STATE/uv-calls" ]

  # So is an az lanes already find elsewhere.
  rm "$HOME/.local/bin/az"
  printf '#!/bin/sh\n' >"$SYSTEM_BIN/az"
  chmod +x "$SYSTEM_BIN/az"
  run bash "$INSTALLER" --apply
  [[ "$output" == *"az is already at $SYSTEM_BIN/az; leaving it."* ]]
  [ ! -e "$STATE/uv-calls" ]
}

@test "a uv lanes already find is used instead of the pinned one" {
  system_jq
  cp "$TEST_ROOT/uv-build/uv-x86_64-unknown-linux-gnu/uv" "$SYSTEM_BIN/uv"

  run bash "$INSTALLER" --apply

  [ "$status" -eq 0 ]
  ! grep -q '/uv/uv-' "$PAYLOADS/downloads"
  [ ! -e "$SHARE/uv-$UV_VERSION" ]
  [ "$("$HOME/.local/bin/az")" = "az $AZURE_CLI_VERSION" ]
}

@test "macOS installs pinned kubectl ahead of an out-of-channel system client" {
  stub_darwin
  export ARTIFACT_ARCH=arm64
  local held_minor="${KUBERNETES_CHANNEL##*.}" other_minor other_version
  for other_minor in "$((held_minor + 1))" "$((held_minor - 1))"; do
    other_version="${KUBERNETES_CHANNEL%.*}.$other_minor.1"
    printf '#!/bin/sh\ntest "$*" = "version --client" || exit 1\nprintf "Client Version: %s\\nKustomize Version: v5.7.1\\n"\n' "$other_version" >"$SYSTEM_BIN/kubectl"
    chmod +x "$SYSTEM_BIN/kubectl"

    run bash "$INSTALLER" --check
    [ "$status" -eq 0 ]
    [[ "$output" == *"[dry-run] Would install kubectl $KUBECTL_VERSION."* ]]
    [ ! -e "$HOME/.local/bin/kubectl" ]
  done

  run bash "$INSTALLER" --apply
  [ "$status" -eq 0 ]
  run env PATH="$HOME/.local/bin:$LANE_WORKER_SYSTEM_PATH" kubectl
  [ "$status" -eq 0 ]
  [ "$output" = 'kubectl darwin arm64' ]
  [[ "$("$SYSTEM_BIN/kubectl" version --client)" == "Client Version: $other_version"* ]]
}

@test "kubectl installation preserves a user-bin entry created during download" {
  printf '#!/bin/sh\necho "Client Version: v0.0.1"\n' >"$SYSTEM_BIN/kubectl"
  chmod +x "$SYSTEM_BIN/kubectl"
  FIXTURE_KUBECTL_RACE=1 run bash "$INSTALLER" --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *'appeared before it could be linked; leaving it.'* ]]
  [ ! -L "$HOME/.local/bin/kubectl" ]
  [ "$(cat "$HOME/.local/bin/kubectl")" = custom ]
}

@test "Linux leaves a kubectl from the held minor on the lane PATH" {
  printf '#!/bin/sh\ntest "$*" = "version --client" || exit 1\nprintf "Client Version: %s.99+k3s1\\n"\n' "$KUBERNETES_CHANNEL" >"$SYSTEM_BIN/kubectl"
  chmod +x "$SYSTEM_BIN/kubectl"

  run bash "$INSTALLER" --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"kubectl is already at $SYSTEM_BIN/kubectl; leaving it."* ]]
  [ ! -e "$HOME/.local/bin/kubectl" ]
}

@test "kubectl follows the Kubernetes channel and the Azure CLI pin is exact" {
  source "$REPO_ROOT/config/versions.env"
  [[ "$KUBECTL_VERSION" == "$KUBERNETES_CHANNEL".* ]]
  [[ "$KUBECTL_RELEASE_BASE" == */"$KUBECTL_VERSION"/bin ]]
  [[ "$AZURE_CLI_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
}

@test "another OS or architecture stops before any change" {
  stub_command uname 'case "$1" in -s) echo FreeBSD ;; *) echo amd64 ;; esac'
  run bash "$INSTALLER" --apply
  [ "$status" -ne 0 ]
  [[ "$output" == *"Linux and macOS only."* ]]

  stub_darwin
  ARTIFACT_ARCH=ppc run bash "$INSTALLER" --apply
  [ "$status" -ne 0 ]
  [[ "$output" == *"unsupported architecture: ppc"* ]]
  [ ! -e "$PAYLOADS/downloads" ]
  [ ! -e "$HOME/.local/bin" ]
}

@test "the installer avoids Bash 4 and GNU-only constructs, since macOS runs it with bash 3.2" {
  run grep -nE 'declare -A|local -A|mapfile|readarray|mv -T|\$\{[A-Za-z_]+(,,|\^\^)' "$REPO_ROOT/tools/lane-worker/install.sh"
  [ "$status" -eq 1 ]
}

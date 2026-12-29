#!/usr/bin/env bats

load test_helper

setup() {
  AZ_BIN="$(resolve_host_tool az 2>/dev/null || true)"
  CLOUD_INIT_BIN="$(resolve_host_tool cloud-init 2>/dev/null || true)"
  setup_dotfiles_test
  SRC="$REPO_ROOT/tools/worker-vm"
  WORKER_TEMPLATE="$SRC/worker.bicep"
  NETWORK_TEMPLATE="$SRC/network.bicep"
  export RENDERED="$TEST_ROOT/cloud-init.yaml"
}

compile_bicep() {
  "$AZ_BIN" bicep build --file "$1" --outfile "$2"
}

require_bicep() {
  [[ -n "$AZ_BIN" ]] || skip 'Azure CLI with Bicep is not installed'
}

require_cloud_init() {
  [[ -n "$CLOUD_INIT_BIN" ]] || skip 'cloud-init schema is not installed'
}

render_cloud_init() {
  bash "$SRC/render-cloud-init.sh" "$1" worker 0123456789abcdef0123456789abcdef01234567 >"$RENDERED"
}

@test "worker template references an existing network and creates no public IP or role grant" {
  require_bicep
  run compile_bicep "$WORKER_TEMPLATE" "$TEST_ROOT/worker.json"
  [ "$status" -eq 0 ]
  run jq -e '
    .resources | map(.type) as $types |
    ($types | index("Microsoft.Compute/virtualMachines") != null) and
    ($types | index("Microsoft.Network/networkInterfaces") != null) and
    ($types | index("Microsoft.Network/publicIPAddresses") == null) and
    ($types | index("Microsoft.Network/virtualNetworks") == null) and
    (all(.[]; (.type | test("roleAssignments|roleDefinitions"; "i") | not))) and
    ([.[] | select(.type == "Microsoft.Network/networkInterfaces")
      | .properties.ipConfigurations[] | has("publicIPAddress")] | all(. == false)) and
    ([.[] | select(.type == "Microsoft.Network/networkSecurityGroups")][0]
      | .properties.securityRules | length == 1 and (.[0].properties
        | .direction == "Inbound" and .access == "Deny" and .protocol == "*"))
  ' "$TEST_ROOT/worker.json"
  [ "$status" -eq 0 ]
  run jq -e '
    .parameters | has("vmName") and has("profile") and has("vmSize") and
      has("osDiskSizeGB") and has("osDiskSku") and has("ubuntuImageVersion") and
      has("vnetId") and has("subnetId") and has("natGatewayId") and
      (.ubuntuImageVersion.defaultValue? == null) and
      ((.vnetId.type == "string") and (.subnetId.type == "string") and (.natGatewayId.type == "string"))
  ' "$TEST_ROOT/worker.json"
  [ "$status" -eq 0 ]
  run jq -e '[.resources[] | select(.type == "Microsoft.Network/networkInterfaces")][0].properties.ipConfigurations[0].properties.subnet.id | contains("natGateway.id") and contains("natGatewayId")' "$TEST_ROOT/worker.json"
  [ "$status" -eq 0 ]
}

@test "worker template pins the reviewed VM security and disk shape" {
  require_bicep
  run compile_bicep "$WORKER_TEMPLATE" "$TEST_ROOT/worker.json"
  [ "$status" -eq 0 ]
  run jq -e '
    [.resources[] | select(.type == "Microsoft.Compute/virtualMachines")][0] as $vm |
    ($vm.identity.type == "SystemAssigned") and
    ($vm.properties.securityProfile.securityType == "TrustedLaunch") and
    ($vm.properties.securityProfile.uefiSettings.secureBootEnabled == true) and
    ($vm.properties.securityProfile.uefiSettings.vTpmEnabled == true) and
    ($vm.properties.diagnosticsProfile.bootDiagnostics.enabled == true) and
    ($vm.properties.storageProfile.imageReference | .publisher == "Canonical" and .offer == "ubuntu-24_04-lts" and .sku == "server" and .version == "[variables('\''pinnedUbuntuImageVersion'\'')]") and
    (.variables.pinnedUbuntuImageVersion | contains("parameters('\''ubuntuImageVersion'\'')") and contains("latest")) and
    ($vm.properties.osProfile.customData == "[base64(variables('\''validatedCloudInit'\''))]") and
    (.variables.validatedCloudInit | contains("parameters('\''profile'\'')") and contains("parameters('\''adminUsername'\'')") and contains("@WORKER_PROFILE@")) and
    ($vm.properties.storageProfile.osDisk.diskSizeGB == "[parameters('\''osDiskSizeGB'\'')]") and
    ($vm.properties.storageProfile.osDisk.managedDisk.storageAccountType == "[parameters('\''osDiskSku'\'')]") and
    (.parameters.vmSize.defaultValue == "Standard_D16as_v5" and .parameters.vmSize.allowedValues == ["Standard_D16as_v5"]) and
    (.parameters.osDiskSizeGB.defaultValue == 256) and
    (.parameters.osDiskSku.defaultValue == "Premium_LRS") and
    (.parameters.profile.allowedValues == ["general", "heavy"])
  ' "$TEST_ROOT/worker.json"
  [ "$status" -eq 0 ]
}

@test "network template creates one outbound-only NAT network and no VM" {
  require_bicep
  run compile_bicep "$NETWORK_TEMPLATE" "$TEST_ROOT/network.json"
  [ "$status" -eq 0 ]
  run jq -e '
    .resources | map(.type) as $types |
    ($types | map(select(test("^Microsoft.Network/(virtualNetworks|networkSecurityGroups|publicIPAddresses|natGateways)$"))) | length == 4) and
    ($types | any(test("^Microsoft.Compute/")) | not) and
    ([.[] | select(.type == "Microsoft.Network/networkSecurityGroups")][0].properties.securityRules
      | length == 1 and (.[0].properties | .direction == "Inbound" and .access == "Deny")) and
    ([.[] | select(.type == "Microsoft.Network/natGateways")][0].properties.publicIpAddresses | length == 1) and
    ([.[] | select(.type == "Microsoft.Network/virtualNetworks")][0].properties.subnets[0].properties
      | .defaultOutboundAccess == false and has("natGateway") and has("networkSecurityGroup"))
  ' "$TEST_ROOT/network.json"
  [ "$status" -eq 0 ]
}

@test "rendered cloud-init validates its profile and pins the public revision" {
  render_cloud_init heavy
  [ "$(head -n 1 "$RENDERED")" = "#cloud-config" ]
  grep -Fq 'profile=heavy' "$RENDERED"
  grep -Fq 'revision=0123456789abcdef0123456789abcdef01234567' "$RENDERED"
  grep -Fq 'tools/lane-worker/install.sh" --apply' "$RENDERED"
  grep -Fq 'profile server' "$RENDERED"
  grep -Fq 'GIT_CONFIG_GLOBAL=' "$RENDERED"
  grep -Fq 'user="worker"' "$RENDERED"
  yq -r '.runcmd[0][2]' "$RENDERED" >"$TEST_ROOT/runcmd.sh"
  bash -n "$TEST_ROOT/runcmd.sh"
  bash -n "$SRC/install-heavy.sh"
  bash -n "$SRC/install-claude.sh"
  forge_line=$(grep -nF 'touch "$home/.dotfiles-controller-forge"' "$RENDERED" | cut -d: -f1)
  bootstrap_line=$(grep -nF 'libexec/bootstrap --non-interactive' "$RENDERED" | cut -d: -f1)
  [ "$forge_line" -lt "$bootstrap_line" ]
  claude_line=$(grep -nF 'tools/worker-vm/install-claude.sh' "$RENDERED" | cut -d: -f1)
  lane_line=$(grep -nF 'tools/lane-worker/install.sh" --apply' "$RENDERED" | cut -d: -f1)
  sandbox_line=$(grep -nF 'tools/lane-worker/codex-sandbox.sh" --apply' "$RENDERED" | cut -d: -f1)
  [ "$claude_line" -lt "$lane_line" ]
  [ "$lane_line" -lt "$sandbox_line" ]

  run bash "$SRC/render-cloud-init.sh" unsafe worker 0123456789abcdef0123456789abcdef01234567
  [ "$status" -eq 2 ]
  run bash "$SRC/render-cloud-init.sh" general worker main
  [ "$status" -eq 2 ]
}

@test "both VM profiles provision Chromium system packages" {
  local profile runcmd
  for profile in general heavy; do
    render_cloud_init "$profile"
    runcmd=$(yq -r '.runcmd[0][2]' "$RENDERED")
    grep -Fxq 'sudo -H -u "$user" bash "$home/.dotfiles/tools/lane-worker/chromium-deps.sh" --apply' <<<"$runcmd"
    # The step must not be inside the heavy-only branch.
    [[ "$runcmd" == *chromium-deps.sh*'if [[ "$profile" == heavy ]]; then'* ]]
  done
}

chromium_fixture() {
  export OS_RELEASE_FILE="$TEST_ROOT/os-release"
  printf 'ID=%s\nVERSION_ID="%s"\n' "$1" "$2" >"$OS_RELEASE_FILE"
  export APT_CALLS="$TEST_ROOT/apt-calls" DOTFILES_APT_LOCK_TIMEOUT=600
  stub_command uname 'echo Linux'
  stub_command dpkg '[[ "$*" == "--compare-versions 24.04 ge 24.04" ]]'
  stub_command dpkg-query 'case " $INSTALLED_PACKAGES " in *" ${@: -1} "*) echo "hold ok installed" ;; *) exit 1 ;; esac'
  stub_command sudo 'printf "%s\n" "$*" >>"$APT_CALLS"'
  export INSTALLED_PACKAGES=''
}

chromium_deps() {
  bash "$REPO_ROOT/tools/lane-worker/chromium-deps.sh" "$@"
}

@test "Ubuntu 24.04 Chromium setup checks first and installs only missing t64 packages" {
  chromium_fixture ubuntu 24.04
  INSTALLED_PACKAGES=libgbm1
  run chromium_deps --check
  [ "$status" -eq 0 ]
  [[ "$output" == *'Would install libasound2t64.'* ]]
  assert_file_absent "$APT_CALLS"

  run chromium_deps --apply
  [ "$status" -eq 0 ]
  [ "$(<"$APT_CALLS")" = "$(printf '%s\n' 'apt-get update -o DPkg::Lock::Timeout=600' 'apt-get install -o DPkg::Lock::Timeout=600 -y --no-install-recommends libasound2t64')" ]

  INSTALLED_PACKAGES='libasound2t64 libgbm1'
  : >"$APT_CALLS"
  run chromium_deps --apply
  [ "$status" -eq 0 ]
  [ ! -s "$APT_CALLS" ]
}

@test "Ubuntu 22.04 Chromium setup uses the original ALSA package and adds missing GBM" {
  chromium_fixture ubuntu 22.04
  run chromium_deps --apply
  [ "$status" -eq 0 ]
  grep -Fxq 'apt-get install -o DPkg::Lock::Timeout=600 -y --no-install-recommends libasound2 libgbm1' "$APT_CALLS"
}

@test "Chromium setup skips Azure Linux without invoking APT" {
  chromium_fixture azurelinux 3.0
  stub_command dpkg 'echo "unexpected dpkg invocation"; exit 1'
  run chromium_deps --apply
  [ "$status" -eq 0 ]
  [ "$output" = 'chromium-deps: Skipping system packages: only Ubuntu workers are supported.' ]
  assert_file_absent "$APT_CALLS"
}

@test "both VM profiles provision Rex as the worker after its user manager starts" {
  local profile runcmd manager_line rex_line
  for profile in general heavy; do
    render_cloud_init "$profile"
    runcmd=$(yq -r '.runcmd[0][2]' "$RENDERED")
    manager_line=$(grep -nFx 'systemctl start "user@$(id -u "$user").service"' <<<"$runcmd" | cut -d: -f1)
    rex_line=$(grep -nFx 'sudo -H -u "$user" XDG_RUNTIME_DIR="/run/user/$uid" bash "$home/.dotfiles/tools/worker-vm/install-rex.sh"' <<<"$runcmd" | cut -d: -f1)
    [[ -n "$manager_line" && -n "$rex_line" && "$manager_line" -lt "$rex_line" ]]
  done
}

@test "worker Rex setup uses the pinned installer and starts both native units with the tailnet drop-in" {
  local checkout="$TEST_ROOT/checkout"
  export CALLS="$TEST_ROOT/rex-calls"
  export UNIT_DIR="$HOME/.config/systemd/user"
  mkdir -p "$checkout/libexec/lib" "$checkout/tools/worker-vm" "$HOME/.local/bin"
  cp "$REPO_ROOT/libexec/lib/"{artifacts,vm-setup}.sh "$checkout/libexec/lib/"
  cp "$SRC/install-rex.sh" "$SRC/rex.service.conf" "$checkout/tools/worker-vm/"
  printf '%s\n' '[[ "$*" == install ]] || exit 1' 'echo pinned-install >>"$CALLS"' >"$checkout/libexec/rex"
  cat >"$HOME/.local/bin/rex" <<'EOF'
#!/usr/bin/env bash
set -eu
[[ "$*" == 'server install' ]]
grep -Fxq 'ExecStart=' "$UNIT_DIR/rex.service.d/tailnet.conf"
grep -Fxq 'ExecStart=%h/.local/bin/rex server run --log-format text --log-level warn --tailscale --tailscale-hostname %l-rex --extra-listen tailnet://:7297' "$UNIT_DIR/rex.service.d/tailnet.conf"
echo 'rex server install' >>"$CALLS"
touch "$UNIT_DIR/rex.service" "$UNIT_DIR/rex.socket"
EOF
  chmod +x "$HOME/.local/bin/rex"
  stub_command systemctl 'printf "systemctl %s\n" "$*" >>"$CALLS"'

  run bash "$checkout/tools/worker-vm/install-rex.sh"
  [ "$status" -eq 0 ]
  [ "$(<"$CALLS")" = "$(printf '%s\n' 'pinned-install' 'rex server install' 'systemctl --user daemon-reload' 'systemctl --user enable --now rex.socket rex.service')" ]

  : >"$CALLS"
  run bash "$checkout/tools/worker-vm/install-rex.sh"
  [ "$status" -eq 0 ]
  [ "$(<"$CALLS")" = "$(printf '%s\n' 'pinned-install' 'systemctl --user daemon-reload' 'systemctl --user enable --now rex.socket rex.service')" ]
}

@test "rendered cloud-init passes its schema validator" {
  require_cloud_init
  render_cloud_init heavy
  run "$CLOUD_INIT_BIN" schema --config-file "$RENDERED"
  [ "$status" -eq 0 ]
}

@test "rendered cloud-init has no secrets or sign-ins" {
  render_cloud_init heavy
  run grep -Ein 'tskey-[A-Za-z0-9]|ghp_[A-Za-z0-9]|github_pat_|AZURE_CLIENT_SECRET|client[_ -]?secret|access[_ -]?token|auth[_ -]?token|private[_ -]?key|tailscale[[:space:]]+up|gh[[:space:]]+auth[[:space:]]+login|az[[:space:]]+login|claude.*login|copilot.*login' "$RENDERED"
  [ "$status" -eq 1 ]
  grep -Fq 'tools/worker-vm/install-heavy.sh"' "$RENDERED"
  grep -Fq 'docker-ce docker-ce-cli containerd.io' "$SRC/install-heavy.sh"
  grep -Fq 'KIND_LINUX_AMD64_SHA256' "$SRC/install-heavy.sh"
}

@test "system configuration is profile-specific and idempotent" {
  local root="$TEST_ROOT/root"
  local home="$root/home/worker"
  mkdir -p "$home"
  install -d -m 0755 "$root/etc/docker"
  printf '{"proxy":"keep"}\n' >"$root/etc/docker/daemon.json"
  chmod 0600 "$root/etc/docker/daemon.json"
  bash "$SRC/configure-system.sh" --root "$root" --home "$home" --user worker --profile general
  local journal="$root/etc/systemd/journald.conf.d/worker-vm.conf"
  grep -Fxq 'SystemKeepFree=2G' "$journal"
  grep -Fxq 'RuntimeMaxUse=100M' "$journal"
  printf 'SystemMaxUse=512M\n' >>"$journal"
  [ -f "$home/.config/systemd/user/worker-vm-maintenance.timer" ]
  grep -Fq 'Environment=PATH=%h/.local/bin:%h/.local/share/mise/shims:' "$home/.config/systemd/user/worker-vm-maintenance.service"
  [ ! -e "$root/etc/systemd/system/worker-heavy.slice" ]
  bash "$SRC/configure-system.sh" --root "$root" --home "$home" --user worker --profile heavy
  [ -f "$root/etc/systemd/system/worker-heavy.slice" ]
  [ -f "$root/etc/systemd/system/docker.service.d/worker-heavy.conf" ]
  grep -Fq 'MemoryHigh=40G' "$root/etc/systemd/system/worker-heavy.slice"
  grep -Fq 'MemoryMax=48G' "$root/etc/systemd/system/worker-heavy.slice"
  jq -e '."cgroup-parent" == "worker-heavy.slice" and .proxy == "keep"' "$root/etc/docker/daemon.json"
  [ "$(stat -c %a "$root/etc/docker/daemon.json")" = 600 ]
  before=$(sha256sum "$root/etc/systemd/system/worker-heavy.slice" | cut -d' ' -f1)
  bash "$SRC/configure-system.sh" --root "$root" --home "$home" --user worker --profile heavy
  after=$(sha256sum "$root/etc/systemd/system/worker-heavy.slice" | cut -d' ' -f1)
  [ "$before" = "$after" ]
  grep -Fxq 'SystemMaxUse=512M' "$journal"
}

@test "disk guard warns at 70 and refuses heavy work before all work" {
  stub_command df 'printf "Filesystem 1024-blocks Used Available Capacity Mounted on\\n/dev/test 100 20 80 %s /\\n" "${DF_PERCENT:-69%}"'
  DF_PERCENT=70% run bash "$SRC/disk-guard.sh" --workload code
  [ "$status" -eq 0 ]
  [[ "$output" == *"warning"* ]]
  DF_PERCENT=80% run bash "$SRC/disk-guard.sh" --workload heavy
  [ "$status" -eq 2 ]
  [[ "$output" == *"refusing new heavy work"* ]]
  DF_PERCENT=80% run bash "$SRC/disk-guard.sh" --workload code
  [ "$status" -eq 0 ]
  DF_PERCENT=85% run bash "$SRC/disk-guard.sh" --workload code
  [ "$status" -eq 2 ]
  [[ "$output" == *"refusing all new work"* ]]
  stub_command df 'exit 1'
  run bash "$SRC/disk-guard.sh" --workload code
  [ "$status" -eq 2 ]
  [[ "$output" == *"could not read"* ]]
}

@test "pruning preserves caches and active or in-use test folders" {
  local old_cache="$TEST_ROOT/home/.cache/project/old" recent_cache="$TEST_ROOT/home/.cache/project/recent"
  local old_test="$TEST_ROOT/home/lanes-test/old" active_test="$TEST_ROOT/home/lanes-test/active"
  local recent_test="$TEST_ROOT/home/lanes-test/recent" deep_recent="$TEST_ROOT/home/lanes-test/deep-recent"
  mkdir -p "$old_cache" "$(dirname "$recent_cache")" "$old_test" "$active_test" "$recent_test" "$deep_recent"
  printf old >"$old_cache/file"
  printf recent >"$recent_cache"
  touch -d '40 days ago' "$old_cache/file"
  touch -d '20 days ago' "$old_test"
  touch -d '20 days ago' "$active_test"
  touch "$active_test/.active"
  touch -d '20 days ago' "$active_test/.active" "$active_test"
  mkdir -p "$deep_recent/nested"
  printf recent >"$deep_recent/nested/output"
  touch -d '20 days ago' "$deep_recent/nested" "$deep_recent"
  mkdir -p "$TEST_ROOT/home/lanes-test/in-use"
  touch -d '20 days ago' "$TEST_ROOT/home/lanes-test/in-use"
  ln -s "$REPO_ROOT" "$TEST_ROOT/home/.dotfiles"
  stub_command go ':'
  stub_command uv ':'
  stub_command npm ':'
  stub_command docker 'touch "$HOME/docker-called"'
  bash -c 'cd "$1"; sleep 60' _ "$TEST_ROOT/home/lanes-test/in-use" &
  busy_pid=$!
  sleep .1
  bash "$SRC/prune.sh" --home "$TEST_ROOT/home" --apply
  [ -e "$old_cache/file" ]
  [ -e "$recent_cache" ]
  [ ! -e "$old_test" ]
  [ -e "$active_test" ]
  [ -e "$deep_recent" ]
  [ -e "$TEST_ROOT/home/lanes-test/in-use" ]
  kill "$busy_pid"
  wait "$busy_pid" 2>/dev/null || true
  [ -e "$recent_test" ]
  [ ! -e "$TEST_ROOT/home/docker-called" ]

  run bash "$SRC/prune.sh" --home / --apply
  [ "$status" -eq 2 ]
  [[ "$output" == *"unsafe home"* ]]
}

@test "runbook names deployment, pairing and manual sign-in ownership without private values" {
  grep -Fq 'az deployment group what-if' "$SRC/README.md"
  grep -Fq 'az deployment group create' "$SRC/README.md"
  grep -Fq 'git rev-parse origin/main' "$SRC/README.md"
  grep -Fq 'systemctl show worker-heavy.slice' "$SRC/README.md"
  grep -Fq 'Tailscale sign-in (Tom)' "$SRC/README.md"
  grep -Fq 'host key pin (coordinator)' "$SRC/README.md"
  grep -Fq 'controller GitHub mode (coordinator)' "$SRC/README.md"
  grep -Fq 'command -v lane' "$SRC/README.md"
  grep -Fq 'Stop dispatch to the old worker' "$SRC/README.md"
  grep -Fq 'first lane try (coordinator)' "$SRC/README.md"
  grep -Fq 'journalctl --user -u rex.service' "$SRC/README.md"
  grep -Fq 'lane machine backend rex --server unix:///run/user/1000/rex/server.sock --yes' "$SRC/README.md"
  private_pattern=$(printf 'W%s|worker-%s|worker-%s|cluster-%s|coordinator-%s|subscription id [^P<]|[.]ts[.]net|private project' 680 1 2 1 1)
  run grep -Ein "$private_pattern" "$SRC/README.md" "$SRC"/*.sh "$SRC"/*.yaml "$SRC"/*.bicep
  [ "$status" -eq 1 ]
}

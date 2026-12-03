#!/usr/bin/env bats

load test_helper

setup() {
  setup_dotfiles_test
  SRC="$REPO_ROOT/tools/coordinator-vm"
  TEMPLATE="$SRC/azuredeploy.json"
  export CALLS="$TEST_ROOT/calls"
  : >"$CALLS"
}

teardown() {
  rm -f "${FAKE_HERDR_START_GATE:-}" "${FAKE_REX_NEW_GATE:-}"
  if [[ -f "${FAKE_REX_CLIENT_PID_FILE:-}" ]]; then
    kill "$(cat "$FAKE_REX_CLIENT_PID_FILE")" 2>/dev/null || true
  fi
  if [[ -n "${rollback_pid:-}" ]]; then
    kill "$rollback_pid" 2>/dev/null || true
  fi
  if [[ -n "${move_pid:-}" ]]; then
    kill "$move_pid" 2>/dev/null || true
  fi
  if [[ -f "${TEST_ROOT:-}/herdr-test-pid" ]]; then
    kill "$(cat "$TEST_ROOT/herdr-test-pid")" 2>/dev/null || true
  fi
  if [[ -f "${TEST_ROOT:-}/rex-test-pid" ]]; then
    kill "$(cat "$TEST_ROOT/rex-test-pid")" 2>/dev/null || true
  fi
  if [[ -f "${TEST_ROOT:-}/herdr-new-test-pid" ]]; then
    kill "$(cat "$TEST_ROOT/herdr-new-test-pid")" 2>/dev/null || true
  fi
}

# Every resource in the template, at both scopes.
resources() {
  jq -c '[.resources[], (.resources[] | .properties.template.resources // [] | .[])]' "$TEMPLATE"
}

write_public_key() {
  ssh-keygen -q -t ed25519 -N '' -C test -f "$TEST_ROOT/key"
}

# A checkout cloned from a stand-in for the public repository.
make_checkout() {
  export PUBLISHED="$TEST_ROOT/published"
  CHECKOUT="$TEST_ROOT/checkout"
  git init -q -b main "$PUBLISHED"
  git -C "$PUBLISHED" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m base
  git clone -q "$PUBLISHED" "$CHECKOUT"
  mkdir -p "$CHECKOUT/tools"
  cp -R "$SRC" "$CHECKOUT/tools/coordinator-vm"
  DEPLOY="$CHECKOUT/tools/coordinator-vm/deploy.sh"
}

stub_deploy_tools() {
  # Keep the rendered parameters: deploy.sh removes its own copy on exit.
  # GROUP_LOCATION, when set, is the region of an existing group named
  # RG-COORDINATOR. GROUP_EXISTS replaces the answer to "group exists".
  stub_command az '
printf "%s\n" "$*" >>"$CALLS"
group=$(printf "%s" "$6" | tr "[:lower:]" "[:upper:]")
case "$1 $2" in
  "group exists")
    if [ -n "${GROUP_EXISTS+set}" ]; then printf "%s" "$GROUP_EXISTS"
    elif [ -n "${GROUP_LOCATION:-}" ] && [ "$group" = RG-COORDINATOR ]; then echo true
    else echo false; fi
    exit 0 ;;
  "group show") [ "$group" = RG-COORDINATOR ] || exit 3; printf "%s\n" "${GROUP_LOCATION:-}"; exit 0 ;;
esac
for arg in "$@"; do
  case "$arg" in @*) cp "${arg#@}" "$TEST_ROOT/parameters.json" ;; esac
done'
  # The identity lookups are stubbed, and a fetch of the public URL reads the
  # local stand-in instead. Everything else is real Git.
  stub_command git '
case "$*" in
  *"--get user.name") printf "%s\n" "${GIT_NAME-Test Person}" ;;
  *"--get user.email") printf "%s\n" "${GIT_EMAIL-test@example.com}" ;;
  *" ls-remote https://github.com/gambtho/dotfiles.git refs/heads/main")
    printf "ls-remote\n" >>"$CALLS"
    exec /usr/bin/git "$1" "$2" ls-remote "$PUBLISHED" refs/heads/main
    ;;
  *" fetch --quiet --no-write-fetch-head https://github.com/gambtho/dotfiles.git main")
    exec /usr/bin/git "$1" "$2" fetch --quiet --no-write-fetch-head "$PUBLISHED" main
    ;;
  # Anything else that would reach a network fails the test.
  *" fetch "* | *" ls-remote "* | *" clone "* | *" pull "* | *" push "*) exit 97 ;;
  *) exec /usr/bin/git "$@" ;;
esac'
  make_checkout
}

@test "the VM has no public IP and the only security rule denies all inbound" {
  run jq -e '
    (map(select(.type == "Microsoft.Network/networkInterfaces")) | length == 1
      and (.[0].properties.ipConfigurations | length == 1
        and (.[0].properties | has("publicIPAddress") | not)))
    and (map(select(.type == "Microsoft.Network/networkSecurityGroups")) | length == 1
      and (.[0].properties.securityRules | length == 1 and (.[0].properties
        | .direction == "Inbound" and .access == "Deny" and .protocol == "*"
          and .sourceAddressPrefix == "*" and .sourcePortRange == "*"
          and .destinationAddressPrefix == "*" and .destinationPortRange == "*")))
    and (map(select(.type == "Microsoft.Network/virtualNetworks"))[0].properties.subnets
      | length == 1 and (.[0].properties.networkSecurityGroup.id | contains("variables(\u0027nsgName\u0027)")))
  ' <<<"$(resources)"
  [ "$status" -eq 0 ]
}

@test "the one public IP belongs to the outbound NAT gateway" {
  run jq -e '
    (map(select(.type == "Microsoft.Network/publicIPAddresses")) | length == 1
      and .[0].name == "[variables(\u0027natIpName\u0027)]")
    and (map(select(.type == "Microsoft.Network/natGateways"))[0].properties.publicIpAddresses
      | length == 1 and (.[0].id | contains("variables(\u0027natIpName\u0027)")))
    and (map(select(.type == "Microsoft.Network/virtualNetworks"))[0].properties.subnets
      | length == 1 and (.[0].properties
        | .defaultOutboundAccess == false and (.natGateway.id | contains("variables(\u0027natName\u0027)"))))
  ' <<<"$(resources)"
  [ "$status" -eq 0 ]
}

@test "the VM matches the agreed shape" {
  run jq -e '
    map(select(.type == "Microsoft.Compute/virtualMachines")) | length == 1 and (.[0]
      | .identity.type == "SystemAssigned"
        and .properties.securityProfile.encryptionAtHost == true
        and .properties.storageProfile.imageReference.offer == "ubuntu-24_04-lts"
        and .properties.osProfile.linuxConfiguration.disablePasswordAuthentication == true)
  ' <<<"$(resources)"
  [ "$status" -eq 0 ]
  run jq -e '.parameters | .vmSize.defaultValue == "Standard_D4as_v5" and .osDiskSizeGB.defaultValue == 128' "$TEMPLATE"
  [ "$status" -eq 0 ]
}

@test "the template declares no role grants and no secret parameters" {
  run jq -e 'all(.[]; .type | test("roleAssignments|roleDefinitions"; "i") | not)' <<<"$(resources)"
  [ "$status" -eq 0 ]
  run jq -e '[.. | objects | select(.type? == "securestring" or .type? == "secureObject")] | length == 0' "$TEMPLATE"
  [ "$status" -eq 0 ]
}

@test "the template holds no backup vault: the VM is rebuilt from code" {
  run jq -e 'all(.[]; .type | test("RecoveryServices|DataProtection"; "i") | not)' <<<"$(resources)"
  [ "$status" -eq 0 ]
  run jq -e '.parameters | keys | all(test("backup"; "i") | not)' "$TEMPLATE"
  [ "$status" -eq 0 ]
}

@test "cloud-init names no credential and hands off to the provision script" {
  # A keyword scan, not proof. The one allowed match is the comment saying so.
  run grep -ciE 'password|passwd|token|authkey|secret|private key' "$SRC/cloud-init.yaml"
  [ "$status" -eq 0 ]
  [ "$output" = 1 ]
  grep -q 'No secrets here' "$SRC/cloud-init.yaml"
  run grep -c 'tools/coordinator-vm/provision.sh' "$SRC/cloud-init.yaml"
  [ "$output" = 1 ]
  [ "$(head -n 1 "$SRC/cloud-init.yaml")" = "#cloud-config" ]
  # deploy.sh fills exactly these values.
  [ "$(grep -oE '@[A-Z_]+@' "$SRC/cloud-init.yaml" | sort | tr '\n' ' ')" = "@DOTFILES_REVISION@ @GIT_EMAIL@ @GIT_NAME@ " ]
}

@test "deploy previews by default and never creates unless asked" {
  stub_deploy_tools
  write_public_key
  run bash "$DEPLOY" --subscription sub-id --ssh-key "$TEST_ROOT/key.pub"
  [ "$status" -eq 0 ]
  # No fetch, and only a read before the preview: a preview touches nothing.
  [ "$(wc -l <"$CALLS")" -eq 2 ]
  [ "$(head -n 1 "$CALLS")" = "group exists --subscription sub-id --name rg-coordinator --output tsv" ]
  grep -q '^deployment sub what-if --subscription sub-id --location eastus2 --name coordinator-vm-eastus2 ' "$CALLS"
  run jq -r '.parameters | .adminUsername.value, .location.value, .resourceGroupName.value, .vmName.value, (.adminSshPublicKey.value | split(" ")[0])' "$TEST_ROOT/parameters.json"
  [ "$output" = $'tng\neastus2\nrg-coordinator\ncoordinator\nssh-ed25519' ]
  # The script's defaults are the template's.
  run jq -r '.parameters | .resourceGroupName.defaultValue, .vmName.defaultValue' "$TEMPLATE"
  [ "$output" = $'rg-coordinator\ncoordinator' ]
  run jq -r '.parameters.cloudInit.value' "$TEST_ROOT/parameters.json"
  [[ "$output" == *"name = Test Person"* ]]
  [[ "$output" == *"email = test@example.com"* ]]
  [[ "$output" == *"checkout --detach $(git -C "$CHECKOUT" rev-parse HEAD) &&"* ]]
  [ -z "$(grep -oE '@[A-Z_]+@' <<<"$output")" ]
}

@test "deploy creates only when the mode says create" {
  stub_deploy_tools
  write_public_key
  run bash "$DEPLOY" create --subscription sub-id --admin-user coordinatoradmin --ssh-key "$TEST_ROOT/key.pub" --location westus3
  [ "$status" -eq 0 ]
  [ "$(head -n 1 "$CALLS")" = ls-remote ]
  grep -q '^deployment sub create --subscription sub-id --location westus3 --name coordinator-vm-westus3 ' "$CALLS"
  # The script and cloud-init must name the same repository.
  grep -Fq 'git clone https://github.com/gambtho/dotfiles.git ' "$SRC/cloud-init.yaml"
}

@test "deploy passes the resource group and VM name to the template" {
  stub_deploy_tools
  write_public_key
  run bash "$DEPLOY" what-if --subscription sub-id --ssh-key "$TEST_ROOT/key.pub" \
    --location westus3 --resource-group rg-coordinator-westus3 --vm-name coordinator2
  [ "$status" -eq 0 ]
  [[ "$output" == *"what-if VM coordinator2 in resource group rg-coordinator-westus3, westus3."* ]]
  grep -q '^group exists --subscription sub-id --name rg-coordinator-westus3 --output tsv$' "$CALLS"
  run jq -r '.parameters | .resourceGroupName.value, .vmName.value, .location.value' "$TEST_ROOT/parameters.json"
  [ "$output" = $'rg-coordinator-westus3\ncoordinator2\nwestus3' ]
  # Every parameter deploy.sh sets is one the template declares.
  run jq -e --slurpfile t "$TEMPLATE" '.parameters | keys - ($t[0].parameters | keys) == []' "$TEST_ROOT/parameters.json"
  [ "$status" -eq 0 ]

  run bash "$DEPLOY" --subscription sub-id --ssh-key "$TEST_ROOT/key.pub" --resource-group ''
  [ "$status" -eq 2 ]
  run bash "$DEPLOY" --subscription sub-id --ssh-key "$TEST_ROOT/key.pub" --vm-name
  [ "$status" -eq 2 ]
}

@test "deploy refuses a resource group that exists in another region" {
  stub_deploy_tools
  write_public_key
  local mode
  for mode in what-if create; do
    : >"$CALLS"
    GROUP_LOCATION=eastus2 run bash "$DEPLOY" "$mode" --subscription sub-id --ssh-key "$TEST_ROOT/key.pub" \
      --location westus3 --resource-group RG-COORDINATOR
    [ "$status" -eq 1 ]
    [[ "$output" == *"resource group RG-COORDINATOR already exists in eastus2, not westus3"* ]]
    [[ "$output" == *"--resource-group"* ]]
    grep -q '^group show --subscription sub-id --name RG-COORDINATOR --query location --output tsv$' "$CALLS"
    # Only reads reached Azure.
    run grep -v -e '^ls-remote$' -e '^group exists ' -e '^group show ' "$CALLS"
    [ "$status" -eq 1 ]
  done

  # The old group does not stand in the way of a new one.
  GROUP_LOCATION=eastus2 run bash "$DEPLOY" create --subscription sub-id --ssh-key "$TEST_ROOT/key.pub" \
    --location westus3 --resource-group rg-coordinator-westus3
  [ "$status" -eq 0 ]
  grep -q '^deployment sub create .* --name coordinator-vm-westus3 ' "$CALLS"

  # An answer it cannot read stops it; a CRLF one is still read.
  : >"$CALLS"
  GROUP_EXISTS='' run bash "$DEPLOY" --subscription sub-id --ssh-key "$TEST_ROOT/key.pub"
  [ "$status" -eq 1 ]
  [[ "$output" == *"could not tell whether resource group rg-coordinator exists"* ]]
  GROUP_EXISTS=$'true\r' GROUP_LOCATION='' run bash "$DEPLOY" --subscription sub-id --ssh-key "$TEST_ROOT/key.pub" --resource-group RG-COORDINATOR
  [ "$status" -eq 1 ]
  [[ "$output" == *"could not read the region of resource group RG-COORDINATOR"* ]]
  GROUP_EXISTS=$'false\r' run bash "$DEPLOY" --subscription sub-id --ssh-key "$TEST_ROOT/key.pub" --location ' '
  [ "$status" -eq 2 ]
  ! grep -q '^deployment ' "$CALLS"

  # The same region, however it is written, is a rebuild and goes ahead.
  : >"$CALLS"
  GROUP_LOCATION=eastus2 run bash "$DEPLOY" create --subscription sub-id --ssh-key "$TEST_ROOT/key.pub" --location 'East US 2'
  [ "$status" -eq 0 ]
  grep -q '^deployment sub create .* --name coordinator-vm-eastus2 ' "$CALLS"
}

@test "deploy refuses to create from a commit the public main does not have" {
  stub_deploy_tools
  write_public_key
  # On the checkout's own origin/main, as in a fork, but not on the public main.
  git -C "$CHECKOUT" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m unpublished
  git -C "$CHECKOUT" update-ref refs/remotes/origin/main HEAD
  run bash "$DEPLOY" create --subscription sub-id --admin-user coordinatoradmin --ssh-key "$TEST_ROOT/key.pub"
  [ "$status" -eq 1 ]
  [[ "$output" == *"on main of https://github.com/gambtho/dotfiles.git"* ]]
  [ "$(cat "$CALLS")" = ls-remote ]
  # A preview from the same commit is still allowed.
  run bash "$DEPLOY" what-if --subscription sub-id --admin-user coordinatoradmin --ssh-key "$TEST_ROOT/key.pub"
  [ "$status" -eq 0 ]
}

@test "deploy refuses unusable keys, an unsafe Git identity and missing options" {
  stub_deploy_tools
  write_public_key
  local key
  # The private half, a truncated key, an ECDSA key and a short RSA key.
  printf 'ssh-ed25519 AAAA test\n' >"$TEST_ROOT/truncated.pub"
  ssh-keygen -q -t ecdsa -N '' -f "$TEST_ROOT/ecdsa"
  ssh-keygen -q -t rsa -b 1024 -N '' -f "$TEST_ROOT/short"
  for key in key truncated.pub ecdsa.pub short.pub; do
    run bash "$DEPLOY" --subscription sub-id --admin-user coordinatoradmin --ssh-key "$TEST_ROOT/$key"
    [ "$status" -eq 1 ]
    [[ "$output" == *"is not one ED25519 or RSA"* ]]
  done

  GIT_NAME='Bad: "name"' run bash "$DEPLOY" --subscription sub-id --admin-user coordinatoradmin --ssh-key "$TEST_ROOT/key.pub"
  [ "$status" -eq 1 ]
  GIT_NAME='Alice @GIT_EMAIL@' run bash "$DEPLOY" --subscription sub-id --admin-user coordinatoradmin --ssh-key "$TEST_ROOT/key.pub"
  [ "$status" -eq 1 ]
  GIT_EMAIL='' run bash "$DEPLOY" --subscription sub-id --admin-user coordinatoradmin --ssh-key "$TEST_ROOT/key.pub"
  [ "$status" -eq 1 ]

  run bash "$DEPLOY" create --admin-user coordinatoradmin --ssh-key "$TEST_ROOT/key.pub"
  [ "$status" -eq 2 ]
  [ ! -s "$CALLS" ]
}

# A stand-in checkout for provision.sh: bootstrap and dot-install only record
# that they ran.
make_provision_checkout() {
  local checkout="$HOME/.dotfiles"
  mkdir -p "$checkout/tools/coordinator-vm" "$checkout/libexec/lib" "$checkout/bin" "$checkout/core/git" "$checkout/config" "$checkout/ai/claude"
  cp "$SRC/provision.sh" "$SRC/coordinator-herdr.service" "$SRC/rex-release.conf" \
    "$SRC/rex.service.conf" "$checkout/tools/coordinator-vm/"
  cp "$REPO_ROOT/libexec/lib/artifacts.sh" "$checkout/libexec/lib/"
  cp "$REPO_ROOT/config/versions.env" "$checkout/config/"
  printf '#!/usr/bin/env bash\nprintf "bootstrap %%s global=%%s\\n" "$*" "${GIT_CONFIG_GLOBAL:-}" >>"$CALLS"\n' >"$checkout/libexec/bootstrap"
  printf '#!/usr/bin/env bash\nprintf "dot-install\\n" >>"$CALLS"\n' >"$checkout/bin/dot-install"
  printf '#!/usr/bin/env bash\nprintf "claude-skills\\n" >>"$CALLS"\n' >"$checkout/ai/claude/install.sh"
  stub_command systemctl '
printf "systemctl %s\n" "$*" >>"$CALLS"
case "$*" in
  "--user is-active --quiet rex.service") [ "${FAKE_REX_ACTIVE:-0}" = 1 ] ;;
  "--user is-enabled rex.service") printf "%s\n" "${FAKE_REX_SYSTEMD_STATE:-enabled}" ;;
esac'
  mkdir -p "$HOME/.local/bin"
  cat >"$HOME/.local/bin/rex" <<'EOF'
#!/usr/bin/env bash
printf 'rex %s\n' "$*" >>"$CALLS"
if [ "${1:-} ${2:-}" = 'server install' ]; then
  [ -n "${XDG_RUNTIME_DIR:-}" ] || exit 98
  cmp "$HOME/.dotfiles/tools/coordinator-vm/rex.service.conf" "$XDG_CONFIG_HOME/systemd/user/rex.service.d/50-coordinator-vm.conf" >/dev/null 2>&1 || exit 99
fi
[ "${1:-}" != version ] || printf 'rex 0.1.0-preview.27\n'
exit 0
EOF
  chmod +x "$HOME/.local/bin/rex"
  stub_command sleep ':'
}

@test "provision bootstraps the server profile, installs, then enables the Herdr service" {
  local checkout="$HOME/.dotfiles"
  make_provision_checkout
  # Already installed: this test is about the Herdr service.
  mkdir -p "$HOME/.local/bin"
  printf '#!/bin/sh\n' >"$HOME/.local/bin/claude"
  printf '#!/bin/sh\n' >"$HOME/.local/bin/uv"
  chmod +x "$HOME/.local/bin/claude" "$HOME/.local/bin/uv"
  stub_command curl 'exit 97'

  # dot-install can succeed without Herdr; provisioning must not.
  run bash "$checkout/tools/coordinator-vm/provision.sh" "$TEST_ROOT/identity"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Herdr was not installed"* ]]
  [ "$(tail -n 1 "$CALLS")" = claude-skills ]

  : >"$CALLS"
  printf '#!/bin/sh\n[ "${HERDR_DOWN:-0}" != 1 ]\n' >"$HOME/.local/bin/herdr"
  chmod +x "$HOME/.local/bin/herdr"
  run bash "$checkout/tools/coordinator-vm/provision.sh" "$TEST_ROOT/identity"
  [ "$status" -eq 0 ]
  [ "$(cat "$CALLS")" = "bootstrap --non-interactive --profile server global=$TEST_ROOT/identity
dot-install
claude-skills
systemctl --user daemon-reload
systemctl --user enable --now coordinator-herdr.service
systemctl --user is-active --quiet rex.service
rex version
rex version
rex server install
systemctl --user daemon-reload
systemctl --user enable rex.service
systemctl --user is-enabled rex.service
systemctl --user disable --now rex.socket
rex skill setup --agent claude" ]
  cmp "$SRC/coordinator-herdr.service" "$XDG_CONFIG_HOME/systemd/user/coordinator-herdr.service"
  # Not through mise: that would install the whole global toolset at boot.
  grep -Fxq 'ExecStart=%h/.local/bin/herdr server' "$SRC/coordinator-herdr.service"
  # Restored panes must come up at a shell, not the keyring prompt.
  grep -Fxq 'Environment="DOTFILES_KEYRING_PROMPT=0"' "$SRC/coordinator-herdr.service"

  HERDR_DOWN=1 run bash "$checkout/tools/coordinator-vm/provision.sh" "$TEST_ROOT/identity"
  [ "$status" -eq 1 ]
  [[ "$output" == *"did not answer"* ]]

  # A rerun after bootstrap wrote the local identity no longer needs the file.
  : >"$CALLS"
  touch "$checkout/core/git/gitconfig.local.symlink"
  run bash "$checkout/tools/coordinator-vm/provision.sh" "$TEST_ROOT/identity"
  [ "$status" -eq 0 ]
  grep -Fxq 'bootstrap --non-interactive --profile server global=' "$CALLS"
}

@test "provision installs Claude Code with its installer and a digest-checked uv" {
  local checkout="$HOME/.dotfiles" tarball="$TEST_ROOT/uv.tar.gz" target
  make_provision_checkout
  mkdir -p "$HOME/.local/bin"
  printf '#!/bin/sh\n' >"$HOME/.local/bin/herdr"
  chmod +x "$HOME/.local/bin/herdr"
  case "$(uname -m)" in
    x86_64) target=x86_64-unknown-linux-gnu ;;
    *) target=aarch64-unknown-linux-gnu ;;
  esac
  mkdir -p "$TEST_ROOT/uv-src/uv-$target"
  printf '#!/bin/sh\necho uv\n' >"$TEST_ROOT/uv-src/uv-$target/uv"
  printf '#!/bin/sh\necho uvx\n' >"$TEST_ROOT/uv-src/uv-$target/uvx"
  chmod +x "$TEST_ROOT/uv-src/uv-$target/"*
  tar -czf "$tarball" -C "$TEST_ROOT/uv-src" "uv-$target"
  sed -i -E "s/^(UV_LINUX_(X86_64|AARCH64)_SHA256)=.*/\\1=$(sha256sum "$tarball" | cut -d' ' -f1)/" "$checkout/config/versions.env"
  export TARBALL="$tarball"
  stub_command curl '
url=""; out=""
while [ $# -gt 0 ]; do
  case "$1" in --output) out=$2; shift ;; https://*) url=$1 ;; esac
  shift
done
printf "curl %s\n" "$url" >>"$CALLS"
case "$url" in
  https://claude.ai/install.sh)
    printf "mkdir -p \"\$HOME/.local/bin\"; printf \"#!/bin/sh\\n\" >\"\$HOME/.local/bin/claude\"; chmod +x \"\$HOME/.local/bin/claude\"\n" >"$out" ;;
  https://github.com/astral-sh/uv/releases/download/*) cp "$TARBALL" "$out" ;;
  *) exit 97 ;;
esac'

  run bash "$checkout/tools/coordinator-vm/provision.sh" "$TEST_ROOT/identity"
  [ "$status" -eq 0 ]
  grep -Fxq 'curl https://claude.ai/install.sh' "$CALLS"
  claude_line=$(grep -n -F 'curl https://claude.ai/install.sh' "$CALLS" | cut -d: -f1)
  skills_line=$(grep -n -F 'claude-skills' "$CALLS" | cut -d: -f1)
  [ "$skills_line" -gt "$claude_line" ]
  # shellcheck source=config/versions.env
  source "$REPO_ROOT/config/versions.env"
  grep -Fxq "curl $UV_RELEASE_BASE/uv-$target.tar.gz" "$CALLS"
  [ -x "$HOME/.local/bin/claude" ]
  [ "$("$HOME/.local/bin/uv")" = uv ]
  [ "$("$HOME/.local/bin/uvx")" = uvx ]

  # A rerun downloads nothing.
  : >"$CALLS"
  run bash "$checkout/tools/coordinator-vm/provision.sh" "$TEST_ROOT/identity"
  [ "$status" -eq 0 ]
  run grep -c '^curl' "$CALLS"
  [ "$output" = 0 ]

  # A uv download that does not match its digest is refused.
  rm "$HOME/.local/bin/uv"
  printf 'tampered' >>"$tarball"
  run bash "$checkout/tools/coordinator-vm/provision.sh" "$TEST_ROOT/identity"
  [ "$status" -ne 0 ]
  [[ "$output" == *"checksum mismatch"* ]]
  [ ! -e "$HOME/.local/bin/uv" ]
}

@test "provision installs the pinned Rex binary and manages its server beside Herdr" {
  local checkout="$HOME/.dotfiles" tarball="$TEST_ROOT/rex.tar.gz" pin_arch target digest
  make_provision_checkout
  mkdir -p "$HOME/.local/bin" "$TEST_ROOT/rex-src"
  for tool in claude uv herdr; do
    printf '#!/bin/sh\nexit 0\n' >"$HOME/.local/bin/$tool"
    chmod +x "$HOME/.local/bin/$tool"
  done
  rm -f "$HOME/.local/bin/rex"
  cat >"$TEST_ROOT/rex-src/rex" <<'EOF'
#!/usr/bin/env bash
printf 'rex %s\n' "$*" >>"$CALLS"
[ "${1:-}" != version ] || printf 'rex 0.1.0-preview.27\n'
exit 0
EOF
  chmod +x "$TEST_ROOT/rex-src/rex"
  tar -czf "$tarball" -C "$TEST_ROOT/rex-src" rex
  case "$(uname -m)" in
    x86_64)
      pin_arch=AMD64
      target=amd64
      ;;
    *)
      pin_arch=ARM64
      target=arm64
      ;;
  esac
  digest=$(sha256sum "$tarball" | cut -d' ' -f1)
  sed -i -E "s/^(REX_LINUX_${pin_arch}_SHA256)=.*/\\1=$digest/" "$checkout/tools/coordinator-vm/rex-release.conf"
  export TARBALL="$tarball"
  stub_command curl '
url=""; out=""
while [ $# -gt 0 ]; do
  case "$1" in --output) out=$2; shift ;; https://*) url=$1 ;; esac
  shift
done
printf "curl %s\n" "$url" >>"$CALLS"
case "$url" in https://blob.superlogical.com/download/rex/preview/*/rex-linux-*.tar.gz) cp "$TARBALL" "$out" ;; *) exit 97 ;; esac'

  run bash "$checkout/tools/coordinator-vm/provision.sh" "$TEST_ROOT/identity"
  [ "$status" -eq 0 ]
  # shellcheck source=tools/coordinator-vm/rex-release.conf
  source "$SRC/rex-release.conf"
  grep -Fxq "curl $REX_RELEASE_BASE/rex-linux-$target.tar.gz" "$CALLS"
  grep -Fxq 'rex server install' "$CALLS"
  grep -Fxq 'rex skill setup --agent claude' "$CALLS"
  grep -Fxq 'systemctl --user disable --now rex.socket' "$CALLS"
  grep -Fxq 'systemctl --user enable rex.service' "$CALLS"
  run grep -Fxq 'rex server status' "$CALLS"
  [ "$status" -ne 0 ]
  cmp "$SRC/rex.service.conf" "$XDG_CONFIG_HOME/systemd/user/rex.service.d/50-coordinator-vm.conf"
  cmp "$SRC/coordinator-herdr.service" "$XDG_CONFIG_HOME/systemd/user/coordinator-herdr.service"
  run "$HOME/.local/bin/rex" version
  [ "$output" = 'rex 0.1.0-preview.27' ]

  # A rerun on the pinned build does not download or self-update Rex.
  : >"$CALLS"
  run bash "$checkout/tools/coordinator-vm/provision.sh" "$TEST_ROOT/identity"
  [ "$status" -eq 0 ]
  run grep -q '^curl .*rex-linux-' "$CALLS"
  [ "$status" -ne 0 ]

  : >"$CALLS"
  FAKE_REX_ACTIVE=1 run bash "$checkout/tools/coordinator-vm/provision.sh" "$TEST_ROOT/identity"
  [ "$status" -eq 0 ]
  run grep -Fxq 'rex server install' "$CALLS"
  [ "$status" -ne 0 ]
  run grep -Fxq 'systemctl --user disable --now rex.socket' "$CALLS"
  [ "$status" -ne 0 ]
  grep -Fxq 'systemctl --user is-enabled rex.service' "$CALLS"

  printf 'stale\n' >"$XDG_CONFIG_HOME/systemd/user/rex.service.d/50-coordinator-vm.conf"
  FAKE_REX_ACTIVE=1 run bash "$checkout/tools/coordinator-vm/provision.sh" "$TEST_ROOT/identity"
  [ "$status" -ne 0 ]
  [[ "$output" == *"Rex is active and its drop-in changed"* ]]
  cp "$SRC/rex.service.conf" "$XDG_CONFIG_HOME/systemd/user/rex.service.d/50-coordinator-vm.conf"

  cat >"$HOME/.local/bin/rex" <<'EOF'
#!/bin/sh
[ "${1:-}" != version ] || printf 'rex 0.1.0-preview.26\n'
exit 0
EOF
  chmod +x "$HOME/.local/bin/rex"
  : >"$CALLS"
  FAKE_REX_ACTIVE=1 run bash "$checkout/tools/coordinator-vm/provision.sh" "$TEST_ROOT/identity"
  [ "$status" -ne 0 ]
  [[ "$output" == *"Rex is active with a different binary"* ]]
  run grep '^curl .*rex-linux-' "$CALLS"
  [ "$status" -ne 0 ]

  FAKE_REX_SYSTEMD_STATE=static run bash "$checkout/tools/coordinator-vm/provision.sh" "$TEST_ROOT/identity"
  [ "$status" -ne 0 ]
  [[ "$output" == *"rex.service is not enabled"* ]]

  # A changed archive is refused before it replaces the pinned binary.
  rm "$HOME/.local/bin/rex"
  printf 'tampered' >>"$tarball"
  run bash "$checkout/tools/coordinator-vm/provision.sh" "$TEST_ROOT/identity"
  [ "$status" -ne 0 ]
  [[ "$output" == *"checksum mismatch"* ]]
  [ ! -e "$HOME/.local/bin/rex" ]
  grep -Fxq 'systemctl --user enable --now coordinator-herdr.service' "$CALLS"
}

@test "install-lanes needs OWNER/REPO, uv and a GitHub sign-in, then installs from main with Relay" {
  local script="$SRC/install-lanes.sh"
  stub_command uv 'printf "uv %s\n" "$*" >>"$CALLS"; [ "${NO_LANE:-0}" = 1 ] || { mkdir -p "$HOME/.local/bin"; : >"$HOME/.local/bin/lane"; chmod +x "$HOME/.local/bin/lane"; }'
  stub_command gh 'printf "gh %s\n" "$*" >>"$CALLS"; [ "${GH_SIGNED_OUT:-0}" != 1 ]'

  run bash "$script"
  [ "$status" -eq 2 ]
  run bash "$script" 'not a repo'
  [ "$status" -eq 2 ]
  [ ! -s "$CALLS" ]

  GH_SIGNED_OUT=1 run bash "$script" owner/lanes
  [ "$status" -eq 1 ]
  [[ "$output" == *"gh auth login"* ]]
  [ "$(cat "$CALLS")" = "gh auth status --hostname github.com" ]

  : >"$CALLS"
  run bash "$script" owner/lanes
  [ "$status" -eq 0 ]
  [ "$(cat "$CALLS")" = "gh auth status --hostname github.com
uv tool install --reinstall --python 3.11 developerlanes[relay] @ git+https://github.com/owner/lanes.git@main" ]
  [[ "$output" == *"lane doctor"* ]]

  rm "$HOME/.local/bin/lane"
  NO_LANE=1 run bash "$script" owner/lanes
  [ "$status" -eq 1 ]

  run make -s -C "$REPO_ROOT" coordinator-lanes
  [ "$status" -eq 2 ]
  [[ "$output" == *"LANES_REPO=OWNER/REPO"* ]]
  # The value reaches the script as data, never as shell text.
  run make -s -C "$REPO_ROOT" coordinator-lanes 'LANES_REPO=$(touch '"$TEST_ROOT"'/injected)'
  [ "$status" -eq 2 ]
  [ ! -e "$TEST_ROOT/injected" ]
}

@test "Rex is pinned to one reviewed preview build for Linux architectures" {
  local release="$SRC/rex-release.conf"
  [ -f "$release" ]
  # shellcheck source=tools/coordinator-vm/rex-release.conf
  source "$release"
  [ "$REX_VERSION" = 0.1.0-preview.27 ]
  [ "$REX_COMMIT" = e48af6d4128c107af629ecf395bd41f43d8d3670 ]
  [ "$REX_LINUX_AMD64_SHA256" = b8914c5c0fb57304c45289417781c1ae152d9d265a34c7f0f9813cc251043c1c ]
  [ "$REX_LINUX_ARM64_SHA256" = 2a8b44f37c6a74e516a355029bd24696371fa9e4a041050e06859af3f5c66883 ]
  [ "$REX_RELEASE_BASE" = "https://blob.superlogical.com/download/rex/preview/$REX_COMMIT" ]
}

@test "the Rex unit drop-in is owner-only and carries the Herdr terminal environment" {
  local dropin="$SRC/rex.service.conf"
  [ -f "$dropin" ]
  grep -Fxq 'ExecStart=%h/.local/bin/rex server run --log-format text --extra-listen tailnet://:7297' "$dropin"
  grep -Fxq 'Environment="SHELL=/usr/bin/zsh"' "$dropin"
  grep -Fxq 'Environment="PATH=%h/.local/bin:%h/.local/share/mise/shims:/usr/local/bin:/usr/bin:/bin"' "$dropin"
  grep -Fxq 'Environment="DOTFILES_KEYRING_PROMPT=0"' "$dropin"
  grep -Fxq 'UMask=0077' "$dropin"
  grep -Fxq 'Restart=on-failure' "$dropin"
  run grep -Eq 'allow-anonymous|tailnet-allow-identified|tailscale-allow-tailnet-members|--tailscale([ =]|$)|keyring' "$dropin"
  [ "$status" -ne 0 ]
  grep -Fxq 'ExecStart=%h/.local/bin/herdr server' "$SRC/coordinator-herdr.service"
}

make_move_stubs() {
  export FAKE_CALLS="$TEST_ROOT/move-calls"
  export FAKE_WORKSPACE_PRESENT="$TEST_ROOT/herdr-workspace-present"
  export FAKE_HERDR_CREATED="$TEST_ROOT/herdr-workspace-created"
  export FAKE_REX_SESSION_PRESENT="$TEST_ROOT/rex-session-present"
  export FAKE_REX_SHARED_SESSION_PRESENT="$TEST_ROOT/rex-shared-session-present"
  export FAKE_REX_DOWN_FILE="$TEST_ROOT/rex-down"
  export FAKE_REX_PID_FILE="$TEST_ROOT/rex-test-pid"
  export FAKE_HERDR_PROCESS="$TEST_ROOT/herdr-process"
  export FAKE_HERDR_PID_FILE="$TEST_ROOT/herdr-test-pid"
  export FAKE_HERDR_NEW_PID_FILE="$TEST_ROOT/herdr-new-test-pid"
  export FAKE_HERDR_START_GATE="$TEST_ROOT/herdr-start-gate"
  export FAKE_HERDR_START_SEEN="$TEST_ROOT/herdr-start-seen"
  export FAKE_REX_NEW_GATE="$TEST_ROOT/rex-new-gate"
  export FAKE_REX_NEW_SEEN="$TEST_ROOT/rex-new-seen"
  export FAKE_REX_CLIENT_PID_FILE="$TEST_ROOT/rex-client-pid"
  export FAKE_SESSION_LIST_COUNT_FILE="$TEST_ROOT/rex-session-list-count"
  export FAKE_SESSION_KNOWN=1
  export FAKE_PROJECT_CWD="$TEST_ROOT"
  export FAKE_PROCESS_COPIES=0
  : >"$FAKE_CALLS"
  touch "$FAKE_WORKSPACE_PRESENT"
  /bin/sleep 60 >/dev/null 2>&1 &
  printf '%s\n' "$!" >"$FAKE_HERDR_PID_FILE"
  stub_command herdr '
printf "herdr %s\n" "$*" >>"$FAKE_CALLS"
case "$*" in
  "agent list")
    if [ "${FAKE_SESSION_KNOWN:-1}" = 1 ] && [ -e "$FAKE_HERDR_CREATED" ] && [ -e "$FAKE_HERDR_PROCESS" ]; then
      printf "{\"result\":{\"agents\":[{\"agent\":\"claude\",\"workspace_id\":\"w8\",\"pane_id\":\"w8:p1\",\"cwd\":\"%s\",\"agent_session\":{\"value\":\"11111111-1111-4111-8111-111111111111\"}}]}}\n" "$FAKE_PROJECT_CWD"
    elif [ "${FAKE_SESSION_KNOWN:-1}" = 1 ]; then
      printf "{\"result\":{\"agents\":[{\"agent\":\"claude\",\"workspace_id\":\"w7\",\"pane_id\":\"w7:p1\",\"cwd\":\"%s\",\"agent_session\":{\"value\":\"11111111-1111-4111-8111-111111111111\"}}]}}\n" "$FAKE_PROJECT_CWD"
    else
      printf "{\"result\":{\"agents\":[]}}\n"
    fi ;;
  "workspace list")
    if [ -e "$FAKE_HERDR_CREATED" ]; then
      printf "{\"result\":{\"workspaces\":[{\"workspace_id\":\"w8\",\"label\":\"demo\"}]}}\n"
    elif [ -e "$FAKE_WORKSPACE_PRESENT" ]; then
      printf "{\"result\":{\"workspaces\":[{\"workspace_id\":\"w7\",\"label\":\"demo\"}]}}\n"
    else
      printf "{\"result\":{\"workspaces\":[]}}\n"
    fi ;;
  "pane process-info --pane w7:p1")
    if kill -0 "$(cat "$FAKE_HERDR_PID_FILE")" 2>/dev/null; then printf "{\"result\":{\"process_info\":{\"foreground_processes\":[{\"name\":\"claude\",\"pid\":%s}]}}}\n" "$(cat "$FAKE_HERDR_PID_FILE")"
    elif [ -f "$FAKE_HERDR_NEW_PID_FILE" ]; then printf "{\"result\":{\"process_info\":{\"foreground_processes\":[{\"name\":\"claude\",\"pid\":%s}]}}}\n" "$(cat "$FAKE_HERDR_NEW_PID_FILE")"
    else printf "{\"result\":{\"process_info\":{\"foreground_processes\":[]}}}\n"; fi ;;
  "pane process-info --pane w8:p1")
    if [ -f "$FAKE_HERDR_NEW_PID_FILE" ] && [ "${FAKE_HERDR_AMBIGUOUS:-0}" = 1 ]; then printf "{\"result\":{\"process_info\":{\"foreground_processes\":[{\"name\":\"claude\",\"pid\":%s},{\"name\":\"claude\",\"pid\":99999998}]}}}\n" "$(cat "$FAKE_HERDR_NEW_PID_FILE")"
    elif [ -f "$FAKE_HERDR_NEW_PID_FILE" ]; then printf "{\"result\":{\"process_info\":{\"foreground_processes\":[{\"name\":\"claude\",\"pid\":%s}]}}}\n" "$(cat "$FAKE_HERDR_NEW_PID_FILE")"
    else printf "{\"result\":{\"process_info\":{\"foreground_processes\":[]}}}\n"; fi ;;
  "pane list --workspace w8") printf "{\"result\":{\"panes\":[{\"pane_id\":\"w8:p1\",\"cwd\":\"%s\"}]}}\n" "$FAKE_PROJECT_CWD" ;;
  "workspace close w7")
    [ "${FAKE_RESTORE_REMAINS:-0}" = 1 ] || rm -f "$FAKE_WORKSPACE_PRESENT"
    [ "${FAKE_HERDR_PID_STAYS:-0}" = 1 ] || kill "$(cat "$FAKE_HERDR_PID_FILE")" 2>/dev/null ;;
  "workspace close w8")
    rm -f "$FAKE_HERDR_CREATED"
    kill "$(cat "$FAKE_HERDR_NEW_PID_FILE")" 2>/dev/null ;;
  "workspace create "*)
    touch "$FAKE_HERDR_CREATED"
    [ "${FAKE_HERDR_CREATE_LOST:-0}" != 1 ] || exit 1
    printf "{\"result\":{\"workspace\":{\"workspace_id\":\"w8\"},\"root_pane\":{\"pane_id\":\"w8:p1\"}}}\n" ;;
  "agent start "*)
    [ "${FAKE_HERDR_START_FAIL:-0}" != 1 ] || exit 1
    touch "$FAKE_HERDR_START_SEEN"
    while [ -e "$FAKE_HERDR_START_GATE" ]; do /bin/sleep 0.05; done
    touch "$FAKE_HERDR_PROCESS"
    /bin/sleep 60 >/dev/null 2>&1 &
    printf "%s\n" "$!" >"$FAKE_HERDR_NEW_PID_FILE"
    [ "${FAKE_HERDR_START_LOST:-0}" != 1 ] || exit 1 ;;
  *) exit 97 ;;
esac'
  stub_command rex '
printf "rex %s\n" "$*" >>"$FAKE_CALLS"
case "$*" in
  "session new "*)
    if [ -e "$FAKE_REX_NEW_GATE" ]; then
      printf "%s\n" "$$" >"$FAKE_REX_CLIENT_PID_FILE"
    fi
    touch "$FAKE_REX_SHARED_SESSION_PRESENT" "$FAKE_REX_SESSION_PRESENT" "$FAKE_REX_NEW_SEEN"
    while [ -e "$FAKE_REX_NEW_GATE" ]; do /bin/sleep 0.05; done
    /bin/sleep 60 >/dev/null 2>&1 &
    printf "%s\n" "$!" >"$FAKE_REX_PID_FILE"
    [ "${FAKE_REX_NEW_FAIL:-0}" != 1 ] || exit 1
    if [ "${FAKE_REX_SESSION_REPLY_LEGACY:-0}" = 1 ]; then
      printf "{\"session_id\":\"session:rex-1\",\"initial_windows\":[{\"block_ids\":[\"block:rex-1\"]}]}\n"
    else
      printf "{\"session_id\":\"session:rex-1\",\"window_id\":\"window:rex-1\",\"block_ids\":[\"block:rex-1\"]}\n"
    fi ;;
  "window new "*)
    touch "$FAKE_REX_SHARED_SESSION_PRESENT" "$FAKE_REX_SESSION_PRESENT"
    /bin/sleep 60 >/dev/null 2>&1 &
    printf "%s\n" "$!" >"$FAKE_REX_PID_FILE"
    [ "${FAKE_REX_NEW_FAIL:-0}" != 1 ] || exit 1
    if [ "${FAKE_REX_WINDOW_REPLY_OMITS_SESSION:-0}" = 1 ]; then
      printf "{\"window_id\":\"window:rex-1\",\"block_ids\":[\"block:rex-1\"]}\n"
    elif [ "${FAKE_REX_WINDOW_REPLY_WRONG_SESSION:-0}" = 1 ]; then
      printf "{\"session_id\":\"session:rex-2\",\"window_id\":\"window:rex-1\",\"block_ids\":[\"block:rex-1\"]}\n"
    elif [ "${FAKE_REX_WINDOW_REPLY_UNKNOWN:-0}" = 1 ]; then
      printf "{\"session_id\":\"session:rex-1\",\"window_id\":\"window:unknown\"}\n"
    elif [ "${FAKE_REX_WINDOW_REPLY_WRONG_WINDOW:-0}" = 1 ]; then
      printf "{\"session_id\":\"session:rex-1\",\"window_id\":\"window:unknown\",\"block_ids\":[\"block:rex-1\"]}\n"
    else
      printf "{\"session_id\":\"session:rex-1\",\"window_id\":\"window:rex-1\",\"block_ids\":[\"block:rex-1\"]}\n"
    fi ;;
  "window ls -s session:rex-1 --json")
    if [ -e "$FAKE_REX_SESSION_PRESENT" ] && [ "${FAKE_REX_WINDOW_REPLACED:-0}" = 1 ]; then
      printf "{\"windows\":[{\"window_id\":\"window:rex-new\",\"label\":\"demo\",\"layers\":[{\"blocks\":[{\"block_id\":\"block:rex-new\"}]}]}]}\n"
    elif [ -e "$FAKE_REX_SESSION_PRESENT" ] && [ "${FAKE_REX_LEGACY_COORDINATORS_SESSION:-0}" = 1 ]; then
      printf "{\"windows\":[{\"window_id\":\"window:rex-1\",\"label\":\"coordinator · claude\",\"layers\":[{\"blocks\":[{\"block_id\":\"block:rex-1\"}]}]}]}\n"
    elif [ -e "$FAKE_REX_SESSION_PRESENT" ] && [ "${FAKE_REX_LEGACY_SESSION:-0}" = 1 ]; then
      printf "{\"windows\":[{\"window_id\":\"window:rex-1\",\"label\":\"coordinator · claude\",\"layers\":[{\"blocks\":[{\"block_id\":\"block:rex-1\"}]}]}]}\n"
    elif [ -e "$FAKE_REX_SESSION_PRESENT" ]; then
      printf "{\"windows\":[{\"window_id\":\"window:rex-1\",\"label\":\"demo\",\"layers\":[{\"blocks\":[{\"block_id\":\"block:rex-1\"}]}]}]}\n"
    else printf "{\"windows\":[]}\n"; fi ;;
  "window ls -s session:rex-2 --json")
    if [ "${FAKE_REX_WRONG_SESSION_PRESENT:-0}" = 1 ]; then printf "{\"windows\":[]}\n"
    else printf "{\"windows\":[{\"window_id\":\"window:rex-2\",\"label\":\"demo\",\"layers\":[{\"blocks\":[{\"block_id\":\"block:rex-2\"}]}]}]}\n"; fi ;;
  "block ls -s session:rex-1 --json") printf "{\"blocks\":[{\"block_id\":\"block:rex-1\"}]}\n" ;;
  "api call -s session:rex-1 com.superlogical.terminal.process "*)
    printf "{\"foreground\":{\"pid\":%s,\"name\":\"%s\",\"cwd\":\"%s\"}}\n" "$(cat "$FAKE_REX_PID_FILE")" "${FAKE_REX_PROCESS_NAME:-claude}" "$FAKE_PROJECT_CWD" ;;
  "session ls --json")
    [ ! -e "$FAKE_REX_DOWN_FILE" ] || exit 1
    count=0
    [ ! -f "$FAKE_SESSION_LIST_COUNT_FILE" ] || count=$(cat "$FAKE_SESSION_LIST_COUNT_FILE")
    count=$((count + 1))
    printf "%s\n" "$count" >"$FAKE_SESSION_LIST_COUNT_FILE"
    if [ "${FAKE_PENDING_CREATE_AFTER_LOCK:-0}" = 1 ] && [ "$count" -ge 2 ]; then
      mkdir -p "$XDG_STATE_HOME/dotfiles/coordinator-runtime"
      printf "{\"project\":\"other\",\"runtime\":\"rex-window-moving\",\"rex_session\":\"\",\"rex_create_requested\":true}\n" \
        >"$XDG_STATE_HOME/dotfiles/coordinator-runtime/other.json"
    fi
    if [ "${FAKE_REX_LIST_MALFORMED:-0}" = 1 ]; then printf "not-json\n"
    elif [ "${FAKE_REX_LEGACY_SESSION:-0}" = 1 ]; then printf "{\"sessions\":[{\"session_id\":\"session:rex-1\",\"label\":\"demo\"}]}\n"
    elif [ "${FAKE_REX_WRONG_SESSION_PRESENT:-0}" = 1 ]; then printf "{\"sessions\":[{\"session_id\":\"session:rex-1\",\"label\":\"coordinators\"},{\"session_id\":\"session:rex-2\",\"label\":\"other\"}]}\n"
    elif [ "${FAKE_REX_REPLACEMENT:-0}" = 1 ]; then printf "{\"sessions\":[{\"session_id\":\"session:rex-2\",\"label\":\"coordinators\"}]}\n"
    elif [ -e "$FAKE_REX_SESSION_PRESENT" ] || [ -e "$FAKE_REX_SHARED_SESSION_PRESENT" ]; then printf "{\"sessions\":[{\"session_id\":\"session:rex-1\",\"label\":\"coordinators\"}]}\n"
    else printf "{\"sessions\":[]}\n"; fi ;;
  "window close window:rex-1 -s session:rex-1")
    if [ "${FAKE_REX_RESTORE_REMAINS:-0}" != 1 ]; then
      rm -f "$FAKE_REX_SESSION_PRESENT"
      [ ! -f "$FAKE_REX_PID_FILE" ] || kill "$(cat "$FAKE_REX_PID_FILE")" 2>/dev/null
    fi
    [ "${FAKE_REX_WINDOW_CLOSE_LOST:-0}" != 1 ] || exit 1 ;;
  "session kill session:rex-1" | "session kill session:rex-2")
    rm -f "$FAKE_REX_SHARED_SESSION_PRESENT"
    if [ "${FAKE_REX_RESTORE_REMAINS:-0}" != 1 ]; then
      rm -f "$FAKE_REX_SESSION_PRESENT"
      [ ! -f "$FAKE_REX_PID_FILE" ] || kill "$(cat "$FAKE_REX_PID_FILE")" 2>/dev/null
    fi ;;
  *) exit 97 ;;
esac'
  stub_command pgrep '
printf "pgrep %s\n" "$*" >>"$FAKE_CALLS"
i=0
copies=${FAKE_PROCESS_COPIES:-0}
[ ! -e "$FAKE_REX_SESSION_PRESENT" ] || [ "${FAKE_REX_REPLACEMENT:-0}" = 1 ] || [ "${FAKE_HIDE_REX_CMDLINE:-0}" = 1 ] || copies=$((copies + 1))
[ ! -e "$FAKE_HERDR_PROCESS" ] || [ "${FAKE_HIDE_HERDR_CMDLINE:-0}" = 1 ] || copies=$((copies + 1))
while [ "$i" -lt "$copies" ]; do printf "%s\n" "$((9000 + i))"; i=$((i + 1)); done
[ "$copies" -gt 0 ] || exit 1'
  stub_command systemctl '
printf "systemctl %s\n" "$*" >>"$FAKE_CALLS"
if [ "$*" = "--user start rex.service" ]; then rm -f "$FAKE_REX_DOWN_FILE"; fi'
  stub_command sleep ':'
}

@test "coordinator runtime reserves the shared session label" {
  make_move_stubs
  run bash "$SRC/coordinator-runtime.sh" move --project coordinators \
    --cwd "$TEST_ROOT" --herdr-workspace w7 \
    --claude-session 11111111-1111-4111-8111-111111111111
  [ "$status" -ne 0 ]
  [[ "$output" == *"reserved Rex session label"* ]]

  run bash "$SRC/coordinator-runtime.sh" rollback --project coordinators
  [ "$status" -ne 0 ]
  [[ "$output" == *"no move record exists"* ]]
}

@test "rollback releases the shared Rex lock before recovering Herdr" {
  make_move_stubs
  run bash "$SRC/coordinator-runtime.sh" move --project demo --cwd "$TEST_ROOT" \
    --herdr-workspace w7 --claude-session 11111111-1111-4111-8111-111111111111 --yes
  [ "$status" -eq 0 ]
  touch "$FAKE_HERDR_START_GATE"

  bash "$SRC/coordinator-runtime.sh" rollback --project demo --yes &
  rollback_pid=$!
  for _ in {1..100}; do
    [ -e "$FAKE_HERDR_START_SEEN" ] && break
    /bin/sleep 0.05
  done
  [ -e "$FAKE_HERDR_START_SEEN" ]
  run flock -n "$XDG_STATE_HOME/dotfiles/coordinator-runtime/.shared-rex-session.lock" true
  lock_status=$status
  rm -f "$FAKE_HERDR_START_GATE"
  wait "$rollback_pid"
  rollback_pid=
  [ "$lock_status" -eq 0 ]
}

@test "rollback recovers a legacy coordinators project without locking itself" {
  make_move_stubs
  run bash "$SRC/coordinator-runtime.sh" move --project demo --cwd "$TEST_ROOT" \
    --herdr-workspace w7 --claude-session 11111111-1111-4111-8111-111111111111 --yes
  [ "$status" -eq 0 ]
  state="$XDG_STATE_HOME/dotfiles/coordinator-runtime/demo.json"
  legacy_state="$XDG_STATE_HOME/dotfiles/coordinator-runtime/coordinators.json"
  jq '.project = "coordinators" | .runtime = "rex" | del(.rex_window)' "$state" >"$legacy_state"
  chmod 0600 "$legacy_state"

  FAKE_REX_LEGACY_COORDINATORS_SESSION=1 run \
    bash "$SRC/coordinator-runtime.sh" rollback --project coordinators --yes
  [ "$status" -eq 0 ]
  [ -e "$FAKE_HERDR_PROCESS" ]
}

@test "move refuses a coordinators session owned by a legacy coordinator project" {
  make_move_stubs
  touch "$FAKE_REX_SHARED_SESSION_PRESENT" "$FAKE_REX_SESSION_PRESENT"

  FAKE_REX_LEGACY_COORDINATORS_SESSION=1 FAKE_HIDE_REX_CMDLINE=1 run \
    bash "$SRC/coordinator-runtime.sh" move --project demo --cwd "$TEST_ROOT" \
    --herdr-workspace w7 --claude-session 11111111-1111-4111-8111-111111111111
  [ "$status" -ne 0 ]
  [[ "$output" == *"legacy project named coordinators"* ]]
}

@test "coordinator move dry-run records the intended one-owner handoff without changes" {
  make_move_stubs
  run bash "$SRC/coordinator-runtime.sh" move --project demo --cwd "$TEST_ROOT" \
    --herdr-workspace w7 --claude-session 11111111-1111-4111-8111-111111111111
  [ "$status" -eq 0 ]
  [[ "$output" == *"DRY RUN"* ]]
  [[ "$output" == *"herdr workspace close w7"* ]]
  [[ "$output" == *'rex session new coordinators --cwd'* ]]
  [[ "$output" == *'--window demo'* ]]
  [ -e "$FAKE_WORKSPACE_PRESENT" ]
  [ ! -e "$FAKE_REX_SESSION_PRESENT" ]
  run grep -Eq 'workspace close|session new|session kill' "$FAKE_CALLS"
  [ "$status" -ne 0 ]
}

@test "move retains the shared Rex lock through session creation" {
  make_move_stubs
  touch "$FAKE_REX_NEW_GATE"

  bash "$SRC/coordinator-runtime.sh" move --project demo --cwd "$TEST_ROOT" \
    --herdr-workspace w7 --claude-session 11111111-1111-4111-8111-111111111111 --yes &
  move_pid=$!
  for _ in {1..100}; do
    [ -e "$FAKE_REX_NEW_SEEN" ] && break
    /bin/sleep 0.05
  done
  [ -e "$FAKE_REX_NEW_SEEN" ]
  kill "$move_pid" 2>/dev/null || true
  wait "$move_pid" 2>/dev/null || true
  move_pid=
  run flock -n "$XDG_STATE_HOME/dotfiles/coordinator-runtime/.shared-rex-session.lock" true
  lock_status=$status
  rm -f "$FAKE_REX_NEW_GATE"
  [ "$lock_status" -ne 0 ]
}

@test "move refuses while another project has a pending shared-session create" {
  make_move_stubs

  FAKE_PENDING_CREATE_AFTER_LOCK=1 run bash "$SRC/coordinator-runtime.sh" \
    move --project demo --cwd "$TEST_ROOT" --herdr-workspace w7 \
    --claude-session 11111111-1111-4111-8111-111111111111 --yes
  [ "$status" -ne 0 ]
  [[ "$output" == *"pending Rex create for other"* ]]
  [ -e "$FAKE_WORKSPACE_PRESENT" ]
  [ ! -e "$FAKE_REX_SESSION_PRESENT" ]
}

@test "an interrupted window create records its planned session for peers" {
  make_move_stubs
  touch "$FAKE_REX_SHARED_SESSION_PRESENT"

  FAKE_REX_NEW_FAIL=1 run bash "$SRC/coordinator-runtime.sh" move \
    --project demo --cwd "$TEST_ROOT" --herdr-workspace w7 \
    --claude-session 11111111-1111-4111-8111-111111111111 --yes
  [ "$status" -ne 0 ]
  grep -Fq '"rex_session": "session:rex-1"' \
    "$XDG_STATE_HOME/dotfiles/coordinator-runtime/demo.json"
}

@test "coordinator move and rollback preserve one owner and the Rex session id" {
  make_move_stubs
  run bash "$SRC/coordinator-runtime.sh" move --project demo --cwd "$TEST_ROOT" \
    --herdr-workspace w7 --claude-session 11111111-1111-4111-8111-111111111111 --yes
  [ "$status" -eq 0 ]
  [ ! -e "$FAKE_WORKSPACE_PRESENT" ]
  [ -e "$FAKE_REX_SESSION_PRESENT" ]
  grep -Fq '"rex_session": "session:rex-1"' "$XDG_STATE_HOME/dotfiles/coordinator-runtime/demo.json"
  grep -Fq '"rex_window": "window:rex-1"' "$XDG_STATE_HOME/dotfiles/coordinator-runtime/demo.json"
  grep -Fq '"runtime": "rex-window"' "$XDG_STATE_HOME/dotfiles/coordinator-runtime/demo.json"

  : >"$FAKE_CALLS"
  run bash "$SRC/coordinator-runtime.sh" rollback --project demo
  [ "$status" -eq 0 ]
  [[ "$output" == *"DRY RUN"* ]]
  [ -e "$FAKE_REX_SESSION_PRESENT" ]
  [ ! -s "$FAKE_CALLS" ]

  run bash "$SRC/coordinator-runtime.sh" rollback --project demo --yes
  [ "$status" -eq 0 ]
  [ ! -e "$FAKE_REX_SESSION_PRESENT" ]
  [ -e "$FAKE_REX_SHARED_SESSION_PRESENT" ]
  [ -e "$FAKE_HERDR_CREATED" ]
  grep -Fq 'window close window:rex-1 -s session:rex-1' "$FAKE_CALLS"
  run grep -q 'rex session kill' "$FAKE_CALLS"
  [ "$status" -ne 0 ]
  [ -e "$FAKE_HERDR_PROCESS" ]
  grep -Fq '"runtime": "herdr"' "$XDG_STATE_HOME/dotfiles/coordinator-runtime/demo.json"
  [ "$(stat -c '%a' "$XDG_STATE_HOME/dotfiles/coordinator-runtime")" = 700 ]
  [ "$(stat -c '%a' "$XDG_STATE_HOME/dotfiles/coordinator-runtime/demo.json")" = 600 ]
}

@test "coordinator move resolves the legacy session create reply" {
  make_move_stubs
  FAKE_REX_SESSION_REPLY_LEGACY=1 run bash "$SRC/coordinator-runtime.sh" \
    move --project demo --cwd "$TEST_ROOT" --herdr-workspace w7 \
    --claude-session 11111111-1111-4111-8111-111111111111 --yes
  [ "$status" -eq 0 ]
  grep -Fq '"rex_window": "window:rex-1"' \
    "$XDG_STATE_HOME/dotfiles/coordinator-runtime/demo.json"
}

@test "coordinator move reuses the shared coordinators session" {
  make_move_stubs
  touch "$FAKE_REX_SHARED_SESSION_PRESENT"

  run bash "$SRC/coordinator-runtime.sh" move --project demo --cwd "$TEST_ROOT" \
    --herdr-workspace w7 --claude-session 11111111-1111-4111-8111-111111111111 --yes
  [ "$status" -eq 0 ]
  grep -Fq 'rex window new -s session:rex-1 demo --cwd' "$FAKE_CALLS"
  run grep -q 'rex session new coordinators' "$FAKE_CALLS"
  [ "$status" -ne 0 ]
  grep -Fq '"rex_window": "window:rex-1"' \
    "$XDG_STATE_HOME/dotfiles/coordinator-runtime/demo.json"
}

@test "coordinator move refuses a terminal outside its reported window" {
  make_move_stubs
  touch "$FAKE_REX_SHARED_SESSION_PRESENT"

  FAKE_REX_WINDOW_REPLY_WRONG_WINDOW=1 run bash "$SRC/coordinator-runtime.sh" \
    move --project demo --cwd "$TEST_ROOT" --herdr-workspace w7 \
    --claude-session 11111111-1111-4111-8111-111111111111 --yes
  [ "$status" -ne 0 ]
  [[ "$output" == *"reported Rex window does not contain its terminal"* ]]
  state="$XDG_STATE_HOME/dotfiles/coordinator-runtime/demo.json"
  grep -Fq '"rex_session": "session:rex-1"' "$state"
  run grep -Fq '"rex_window": "window:unknown"' "$state"
  [ "$status" -ne 0 ]
  grep -Fq '"rex_block": "block:rex-1"' "$state"

  run bash "$SRC/coordinator-runtime.sh" rollback --project demo --yes
  [ "$status" -eq 0 ]
  [ -e "$FAKE_HERDR_PROCESS" ]
}

@test "coordinator move reports an unresolvable Rex window identity" {
  make_move_stubs
  touch "$FAKE_REX_SHARED_SESSION_PRESENT"

  FAKE_REX_WINDOW_REPLY_UNKNOWN=1 run bash "$SRC/coordinator-runtime.sh" move \
    --project demo --cwd "$TEST_ROOT" --herdr-workspace w7 \
    --claude-session 11111111-1111-4111-8111-111111111111 --yes
  [ "$status" -ne 0 ]
  [[ "$output" == *"did not return a session, window and terminal id"* ]]
  run grep -Fq '"rex_window": "window:unknown"' \
    "$XDG_STATE_HOME/dotfiles/coordinator-runtime/demo.json"
  [ "$status" -ne 0 ]

  run bash "$SRC/coordinator-runtime.sh" rollback --project demo --yes
  [ "$status" -eq 0 ]
  [ -e "$FAKE_HERDR_PROCESS" ]
}

@test "coordinator move uses the pinned session when a window reply omits it" {
  make_move_stubs
  touch "$FAKE_REX_SHARED_SESSION_PRESENT"

  FAKE_REX_WINDOW_REPLY_OMITS_SESSION=1 run bash "$SRC/coordinator-runtime.sh" move \
    --project demo --cwd "$TEST_ROOT" --herdr-workspace w7 \
    --claude-session 11111111-1111-4111-8111-111111111111 --yes
  [ "$status" -eq 0 ]
  grep -Fq '"rex_session": "session:rex-1"' \
    "$XDG_STATE_HOME/dotfiles/coordinator-runtime/demo.json"
}

@test "rollback recovers a vanished Rex window before its PID was recorded" {
  make_move_stubs
  FAKE_REX_PROCESS_NAME=sh run bash "$SRC/coordinator-runtime.sh" move \
    --project demo --cwd "$TEST_ROOT" --herdr-workspace w7 \
    --claude-session 11111111-1111-4111-8111-111111111111 --yes
  [ "$status" -ne 0 ]
  state="$XDG_STATE_HOME/dotfiles/coordinator-runtime/demo.json"
  grep -Fq '"rex_pid": ""' "$state"
  rm -f "$FAKE_REX_SESSION_PRESENT"
  kill "$(cat "$FAKE_REX_PID_FILE")" 2>/dev/null || true

  run bash "$SRC/coordinator-runtime.sh" rollback --project demo --yes
  [ "$status" -eq 0 ]
  [ -e "$FAKE_HERDR_PROCESS" ]
}

@test "rollback refuses a replacement project window after the recorded PID exits" {
  make_move_stubs
  run bash "$SRC/coordinator-runtime.sh" move --project demo --cwd "$TEST_ROOT" \
    --herdr-workspace w7 --claude-session 11111111-1111-4111-8111-111111111111 --yes
  [ "$status" -eq 0 ]
  kill "$(cat "$FAKE_REX_PID_FILE")" 2>/dev/null || true

  FAKE_REX_WINDOW_REPLACED=1 FAKE_HIDE_REX_CMDLINE=1 run \
    bash "$SRC/coordinator-runtime.sh" rollback --project demo --yes
  [ "$status" -ne 0 ]
  [[ "$output" == *"project-labelled Rex window"* ]]
  [ ! -e "$FAKE_HERDR_PROCESS" ]
}

@test "rollback resumes after closing the window when its reply was lost" {
  make_move_stubs
  run bash "$SRC/coordinator-runtime.sh" move --project demo --cwd "$TEST_ROOT" \
    --herdr-workspace w7 --claude-session 11111111-1111-4111-8111-111111111111 --yes
  [ "$status" -eq 0 ]

  FAKE_REX_WINDOW_CLOSE_LOST=1 run bash "$SRC/coordinator-runtime.sh" \
    rollback --project demo --yes
  [ "$status" -ne 0 ]
  [[ "$output" == *"Rex did not finish closing the project window"* ]]
  [ ! -e "$FAKE_REX_SESSION_PRESENT" ]

  run bash "$SRC/coordinator-runtime.sh" rollback --project demo --yes
  [ "$status" -eq 0 ]
  [ -e "$FAKE_HERDR_PROCESS" ]
  [ -e "$FAKE_REX_SHARED_SESSION_PRESENT" ]
}

@test "rollback finds the stable window when the reported session is wrong but live" {
  make_move_stubs
  touch "$FAKE_REX_SHARED_SESSION_PRESENT"

  FAKE_REX_WINDOW_REPLY_WRONG_SESSION=1 FAKE_REX_WRONG_SESSION_PRESENT=1 run \
    bash "$SRC/coordinator-runtime.sh" move --project demo --cwd "$TEST_ROOT" \
    --herdr-workspace w7 --claude-session 11111111-1111-4111-8111-111111111111 --yes
  [ "$status" -ne 0 ]

  FAKE_REX_WRONG_SESSION_PRESENT=1 FAKE_HIDE_REX_CMDLINE=1 run \
    bash "$SRC/coordinator-runtime.sh" rollback --project demo --yes
  [ "$status" -eq 0 ]
  grep -Fq 'window close window:rex-1 -s session:rex-1' "$FAKE_CALLS"
}

@test "rollback uses the actual window identity after a mismatched Rex reply" {
  make_move_stubs
  touch "$FAKE_REX_SHARED_SESSION_PRESENT"

  FAKE_REX_WINDOW_REPLY_WRONG_SESSION=1 run bash "$SRC/coordinator-runtime.sh" \
    move --project demo --cwd "$TEST_ROOT" --herdr-workspace w7 \
    --claude-session 11111111-1111-4111-8111-111111111111 --yes
  [ "$status" -ne 0 ]
  grep -Fq '"rex_session": "session:rex-1"' \
    "$XDG_STATE_HOME/dotfiles/coordinator-runtime/demo.json"
  grep -Fq '"rex_window": "window:rex-1"' \
    "$XDG_STATE_HOME/dotfiles/coordinator-runtime/demo.json"

  run bash "$SRC/coordinator-runtime.sh" rollback --project demo --yes
  [ "$status" -eq 0 ]
  grep -Fq 'window close window:rex-1 -s session:rex-1' "$FAKE_CALLS"
}

@test "rollback adopts an unrecorded legacy session after a lost create reply" {
  make_move_stubs
  run bash "$SRC/coordinator-runtime.sh" move --project demo --cwd "$TEST_ROOT" \
    --herdr-workspace w7 --claude-session 11111111-1111-4111-8111-111111111111 --yes
  [ "$status" -eq 0 ]
  state="$XDG_STATE_HOME/dotfiles/coordinator-runtime/demo.json"
  legacy="$TEST_ROOT/lost-legacy-create.json"
  jq '.runtime = "moving" | .rex_session = "" | .rex_window = "" | .rex_block = "" |
      .rex_pid = "" | .rex_pid_start = ""' "$state" >"$legacy"
  chmod 0600 "$legacy"
  mv "$legacy" "$state"

  FAKE_REX_LEGACY_SESSION=1 FAKE_HIDE_REX_CMDLINE=1 run \
    bash "$SRC/coordinator-runtime.sh" rollback --project demo --yes
  [ "$status" -eq 0 ]
  grep -Fq 'window close window:rex-1 -s session:rex-1' "$FAKE_CALLS"
  [ -e "$FAKE_HERDR_PROCESS" ]
}

@test "rollback finds a hand-moved legacy record by project window label" {
  make_move_stubs
  run bash "$SRC/coordinator-runtime.sh" move --project demo --cwd "$TEST_ROOT" \
    --herdr-workspace w7 --claude-session 11111111-1111-4111-8111-111111111111 --yes
  [ "$status" -eq 0 ]
  state="$XDG_STATE_HOME/dotfiles/coordinator-runtime/demo.json"
  legacy="$TEST_ROOT/legacy-demo.json"
  jq '.rex_session = "session:old-project" | del(.rex_window)' "$state" >"$legacy"
  chmod 0600 "$legacy"
  mv "$legacy" "$state"

  run bash "$SRC/coordinator-runtime.sh" rollback --project demo --yes
  [ "$status" -eq 0 ]
  grep -Fq 'window close window:rex-1 -s session:rex-1' "$FAKE_CALLS"
  [ -e "$FAKE_REX_SHARED_SESSION_PRESENT" ]
  [ ! -e "$FAKE_REX_SESSION_PRESENT" ]
}

@test "rollback closes a legacy session's recorded project window only" {
  make_move_stubs
  run bash "$SRC/coordinator-runtime.sh" move --project demo --cwd "$TEST_ROOT" \
    --herdr-workspace w7 --claude-session 11111111-1111-4111-8111-111111111111 --yes
  [ "$status" -eq 0 ]
  state="$XDG_STATE_HOME/dotfiles/coordinator-runtime/demo.json"
  legacy="$TEST_ROOT/legacy-live-demo.json"
  jq 'del(.rex_window)' "$state" >"$legacy"
  chmod 0600 "$legacy"
  mv "$legacy" "$state"

  FAKE_REX_LEGACY_SESSION=1 run bash "$SRC/coordinator-runtime.sh" rollback --project demo --yes
  [ "$status" -eq 0 ]
  grep -Fq 'window close window:rex-1 -s session:rex-1' "$FAKE_CALLS"
  run grep -q 'rex session kill' "$FAKE_CALLS"
  [ "$status" -ne 0 ]
}

@test "move ignores an empty legacy project session after rollback" {
  make_move_stubs
  run bash "$SRC/coordinator-runtime.sh" move --project demo --cwd "$TEST_ROOT" \
    --herdr-workspace w7 --claude-session 11111111-1111-4111-8111-111111111111 --yes
  [ "$status" -eq 0 ]
  state="$XDG_STATE_HOME/dotfiles/coordinator-runtime/demo.json"
  legacy="$TEST_ROOT/legacy-empty-demo.json"
  jq 'del(.rex_window)' "$state" >"$legacy"
  chmod 0600 "$legacy"
  mv "$legacy" "$state"
  FAKE_REX_LEGACY_SESSION=1 run bash "$SRC/coordinator-runtime.sh" \
    rollback --project demo --yes
  [ "$status" -eq 0 ]
  [ ! -e "$FAKE_REX_SESSION_PRESENT" ]

  FAKE_REX_LEGACY_SESSION=1 FAKE_HIDE_HERDR_CMDLINE=1 run \
    bash "$SRC/coordinator-runtime.sh" move --project demo --cwd "$TEST_ROOT" \
    --herdr-workspace w8 --claude-session 11111111-1111-4111-8111-111111111111 --yes
  [ "$status" -eq 0 ]
  grep -Fq 'rex session new coordinators --cwd' "$FAKE_CALLS"
}

@test "move uses Rex process identity when Claude hides its command line" {
  make_move_stubs
  FAKE_HIDE_REX_CMDLINE=1 run bash "$SRC/coordinator-runtime.sh" move --project demo --cwd "$TEST_ROOT" \
    --herdr-workspace w7 --claude-session 11111111-1111-4111-8111-111111111111 --yes
  [ "$status" -eq 0 ]
  grep -Fq '"rex_pid":' "$XDG_STATE_HOME/dotfiles/coordinator-runtime/demo.json"
}

@test "rollback uses Herdr process identity when Claude hides its command line" {
  make_move_stubs
  run bash "$SRC/coordinator-runtime.sh" move --project demo --cwd "$TEST_ROOT" \
    --herdr-workspace w7 --claude-session 11111111-1111-4111-8111-111111111111 --yes
  [ "$status" -eq 0 ]

  FAKE_HIDE_HERDR_CMDLINE=1 run bash "$SRC/coordinator-runtime.sh" rollback --project demo --yes
  [ "$status" -eq 0 ]
  [ -f "$FAKE_HERDR_NEW_PID_FILE" ]
}

@test "move refuses a Rex block whose foreground is no longer Claude" {
  make_move_stubs
  FAKE_REX_PROCESS_NAME=sh run bash "$SRC/coordinator-runtime.sh" move --project demo --cwd "$TEST_ROOT" \
    --herdr-workspace w7 --claude-session 11111111-1111-4111-8111-111111111111 --yes
  [ "$status" -ne 0 ]
  [[ "$output" == *"resumed Claude process"* ]]
  [ ! -e "$FAKE_WORKSPACE_PRESENT" ]
}

@test "move saves the Herdr process identity and refuses while it survives" {
  make_move_stubs
  FAKE_HERDR_PID_STAYS=1 run bash "$SRC/coordinator-runtime.sh" move --project demo --cwd "$TEST_ROOT" \
    --herdr-workspace w7 --claude-session 11111111-1111-4111-8111-111111111111 --yes
  [ "$status" -ne 0 ]
  [[ "$output" == *"Herdr Claude process is still alive"* ]]
  grep -Fq '"herdr_pid":' "$XDG_STATE_HOME/dotfiles/coordinator-runtime/demo.json"
  [ ! -e "$FAKE_REX_SESSION_PRESENT" ]

  run bash "$SRC/coordinator-runtime.sh" rollback --project demo --yes
  [ "$status" -ne 0 ]
  [[ "$output" == *"original Herdr Claude process is still alive"* ]]
  [ ! -e "$FAKE_HERDR_CREATED" ]
}

@test "move refuses before closing Herdr when Rex is down" {
  make_move_stubs
  touch "$FAKE_REX_DOWN_FILE"
  run bash "$SRC/coordinator-runtime.sh" move --project demo --cwd "$TEST_ROOT" \
    --herdr-workspace w7 --claude-session 11111111-1111-4111-8111-111111111111 --yes
  [ "$status" -ne 0 ]
  [[ "$output" == *"Rex server or session state could not be verified"* ]]
  [ -e "$FAKE_WORKSPACE_PRESENT" ]
  [ ! -e "$FAKE_REX_SESSION_PRESENT" ]
  [ ! -e "$XDG_STATE_HOME/dotfiles/coordinator-runtime/demo.json" ]
}

@test "rollback refreshes a stale Rex PID before closing the window" {
  make_move_stubs
  run bash "$SRC/coordinator-runtime.sh" move --project demo --cwd "$TEST_ROOT" \
    --herdr-workspace w7 --claude-session 11111111-1111-4111-8111-111111111111 --yes
  [ "$status" -eq 0 ]
  kill "$(cat "$FAKE_REX_PID_FILE")"
  wait "$(cat "$FAKE_REX_PID_FILE")" 2>/dev/null || true
  /bin/sleep 60 >/dev/null 2>&1 &
  printf '%s\n' "$!" >"$FAKE_REX_PID_FILE"
  : >"$FAKE_CALLS"

  run bash "$SRC/coordinator-runtime.sh" rollback --project demo --yes
  [ "$status" -eq 0 ]
  grep -q 'rex api call -s session:rex-1 com.superlogical.terminal.process' "$FAKE_CALLS"
}

@test "rollback refuses a live Herdr pane for another Claude session" {
  make_move_stubs
  run bash "$SRC/coordinator-runtime.sh" move --project demo --cwd "$TEST_ROOT" \
    --herdr-workspace w7 --claude-session 11111111-1111-4111-8111-111111111111 --yes
  [ "$status" -eq 0 ]
  touch "$FAKE_HERDR_CREATED" "$FAKE_HERDR_PROCESS"
  /bin/sleep 60 >/dev/null 2>&1 &
  printf '%s\n' "$!" >"$FAKE_HERDR_NEW_PID_FILE"

  FAKE_SESSION_KNOWN=0 FAKE_HIDE_HERDR_CMDLINE=1 run bash "$SRC/coordinator-runtime.sh" rollback --project demo --yes
  [ "$status" -ne 0 ]
  [[ "$output" == *"not the recorded session"* ]]
}

@test "rollback does not adopt a Rex label unless create was requested" {
  make_move_stubs
  FAKE_HERDR_PID_STAYS=1 run bash "$SRC/coordinator-runtime.sh" move --project demo --cwd "$TEST_ROOT" \
    --herdr-workspace w7 --claude-session 11111111-1111-4111-8111-111111111111 --yes
  [ "$status" -ne 0 ]
  kill "$(cat "$FAKE_HERDR_PID_FILE")"
  wait "$(cat "$FAKE_HERDR_PID_FILE")" 2>/dev/null || true
  touch "$FAKE_REX_SESSION_PRESENT"

  FAKE_REX_REPLACEMENT=1 run bash "$SRC/coordinator-runtime.sh" rollback --project demo --yes
  [ "$status" -ne 0 ]
  [[ "$output" == *"unrecorded Rex project window"* ]]
  [ -e "$FAKE_REX_SESSION_PRESENT" ]
  [ "$(grep -c 'rex session kill' "$FAKE_CALLS")" -eq 0 ]
}

@test "rollback never adopts a different Rex session with the old label" {
  make_move_stubs
  run bash "$SRC/coordinator-runtime.sh" move --project demo --cwd "$TEST_ROOT" \
    --herdr-workspace w7 --claude-session 11111111-1111-4111-8111-111111111111 --yes
  [ "$status" -eq 0 ]

  FAKE_REX_REPLACEMENT=1 run bash "$SRC/coordinator-runtime.sh" rollback --project demo --yes
  [ "$status" -ne 0 ]
  [[ "$output" == *"project-labelled Rex window exists but does not match"* ]]
  [ -e "$FAKE_REX_SESSION_PRESENT" ]
  [ "$(grep -c 'rex session kill' "$FAKE_CALLS")" -eq 0 ]
}

@test "rollback restarts Claude when Herdr kept only its stale workspace record" {
  make_move_stubs
  FAKE_RESTORE_REMAINS=1 run bash "$SRC/coordinator-runtime.sh" move --project demo --cwd "$TEST_ROOT" \
    --herdr-workspace w7 --claude-session 11111111-1111-4111-8111-111111111111 --yes
  [ "$status" -ne 0 ]
  [ -e "$FAKE_WORKSPACE_PRESENT" ]
  [ ! -e "$FAKE_HERDR_PROCESS" ]

  run bash "$SRC/coordinator-runtime.sh" rollback --project demo --yes
  [ "$status" -eq 0 ]
  [ -e "$FAKE_HERDR_PROCESS" ]
  [ ! -e "$FAKE_HERDR_CREATED" ]
}

@test "rollback refuses while Rex is down so the operator can gate its restore" {
  make_move_stubs
  run bash "$SRC/coordinator-runtime.sh" move --project demo --cwd "$TEST_ROOT" \
    --herdr-workspace w7 --claude-session 11111111-1111-4111-8111-111111111111 --yes
  [ "$status" -eq 0 ]
  touch "$FAKE_REX_DOWN_FILE"

  run bash "$SRC/coordinator-runtime.sh" rollback --project demo --yes
  [ "$status" -ne 0 ]
  [[ "$output" == *"Rex server or session state could not be verified"* ]]
  [ -e "$FAKE_REX_SESSION_PRESENT" ]
  [ ! -e "$FAKE_HERDR_CREATED" ]
  run grep -q '^systemctl ' "$FAKE_CALLS"
  [ "$status" -ne 0 ]
}

@test "an interrupted move remains recoverable through the rollback command" {
  make_move_stubs
  FAKE_REX_NEW_FAIL=1 run bash "$SRC/coordinator-runtime.sh" move --project demo --cwd "$TEST_ROOT" \
    --herdr-workspace w7 --claude-session 11111111-1111-4111-8111-111111111111 --yes
  [ "$status" -ne 0 ]
  grep -Fq '"runtime": "rex-window-moving"' "$XDG_STATE_HOME/dotfiles/coordinator-runtime/demo.json"
  [ -e "$FAKE_REX_SESSION_PRESENT" ]

  run bash "$SRC/coordinator-runtime.sh" rollback --project demo --yes
  [ "$status" -eq 0 ]
  [ ! -e "$FAKE_REX_SESSION_PRESENT" ]
  [ -e "$FAKE_HERDR_PROCESS" ]
}

@test "an interrupted rollback reuses its Herdr workspace" {
  make_move_stubs
  run bash "$SRC/coordinator-runtime.sh" move --project demo --cwd "$TEST_ROOT" \
    --herdr-workspace w7 --claude-session 11111111-1111-4111-8111-111111111111 --yes
  [ "$status" -eq 0 ]

  FAKE_HERDR_START_FAIL=1 run bash "$SRC/coordinator-runtime.sh" rollback --project demo --yes
  [ "$status" -ne 0 ]
  grep -Fq '"pane_id": "w8:p1"' "$XDG_STATE_HOME/dotfiles/coordinator-runtime/demo.json"

  run bash "$SRC/coordinator-runtime.sh" rollback --project demo --yes
  [ "$status" -eq 0 ]
  [ -e "$FAKE_HERDR_PROCESS" ]
  [ "$(grep -c 'herdr workspace create' "$FAKE_CALLS")" -eq 1 ]
}

@test "rollback refuses an ambiguous live Herdr pane instead of starting another agent" {
  make_move_stubs
  run bash "$SRC/coordinator-runtime.sh" move --project demo --cwd "$TEST_ROOT" \
    --herdr-workspace w7 --claude-session 11111111-1111-4111-8111-111111111111 --yes
  [ "$status" -eq 0 ]
  FAKE_HERDR_START_LOST=1 run bash "$SRC/coordinator-runtime.sh" rollback --project demo --yes
  [ "$status" -ne 0 ]

  FAKE_HERDR_AMBIGUOUS=1 run bash "$SRC/coordinator-runtime.sh" rollback --project demo --yes
  [ "$status" -ne 0 ]
  [[ "$output" == *"multiple Claude processes"* ]]
}

@test "rollback recovers after Claude started but its reply was lost" {
  make_move_stubs
  run bash "$SRC/coordinator-runtime.sh" move --project demo --cwd "$TEST_ROOT" \
    --herdr-workspace w7 --claude-session 11111111-1111-4111-8111-111111111111 --yes
  [ "$status" -eq 0 ]

  FAKE_HERDR_START_LOST=1 run bash "$SRC/coordinator-runtime.sh" rollback --project demo --yes
  [ "$status" -ne 0 ]

  run bash "$SRC/coordinator-runtime.sh" rollback --project demo --yes
  [ "$status" -eq 0 ]
  grep -Fq '"runtime": "herdr"' "$XDG_STATE_HOME/dotfiles/coordinator-runtime/demo.json"
}

@test "rollback recovers a Herdr workspace whose create reply was lost" {
  make_move_stubs
  run bash "$SRC/coordinator-runtime.sh" move --project demo --cwd "$TEST_ROOT" \
    --herdr-workspace w7 --claude-session 11111111-1111-4111-8111-111111111111 --yes
  [ "$status" -eq 0 ]

  FAKE_HERDR_CREATE_LOST=1 run bash "$SRC/coordinator-runtime.sh" rollback --project demo --yes
  [ "$status" -ne 0 ]

  run bash "$SRC/coordinator-runtime.sh" rollback --project demo --yes
  [ "$status" -eq 0 ]
  [ -e "$FAKE_HERDR_PROCESS" ]
  [ "$(grep -c 'herdr workspace create' "$FAKE_CALLS")" -eq 1 ]
}

@test "rollback fails closed on malformed or surviving Rex restore state" {
  make_move_stubs
  run bash "$SRC/coordinator-runtime.sh" move --project demo --cwd "$TEST_ROOT" \
    --herdr-workspace w7 --claude-session 11111111-1111-4111-8111-111111111111 --yes
  [ "$status" -eq 0 ]

  FAKE_REX_LIST_MALFORMED=1 run bash "$SRC/coordinator-runtime.sh" rollback --project demo --yes
  [ "$status" -ne 0 ]
  [[ "$output" == *"Rex server or session state could not be verified"* ]]

  touch "$FAKE_REX_SESSION_PRESENT"
  FAKE_REX_RESTORE_REMAINS=1 run bash "$SRC/coordinator-runtime.sh" rollback --project demo --yes
  [ "$status" -ne 0 ]
  [[ "$output" == *"Rex project window is still present"* ]]

  run bash "$SRC/coordinator-runtime.sh" rollback --project demo --yes
  [ "$status" -eq 0 ]
  [ -e "$FAKE_HERDR_PROCESS" ]
}

@test "coordinator move refuses unknown sessions duplicate processes and a surviving Herdr restore" {
  make_move_stubs
  FAKE_SESSION_KNOWN=0 run bash "$SRC/coordinator-runtime.sh" move --project demo --cwd "$TEST_ROOT" \
    --herdr-workspace w7 --claude-session 11111111-1111-4111-8111-111111111111 --yes
  [ "$status" -ne 0 ]
  [[ "$output" == *"session id is unknown"* ]]

  mkdir -p "$TEST_ROOT/other"
  FAKE_PROJECT_CWD="$TEST_ROOT/other" run bash "$SRC/coordinator-runtime.sh" move --project demo --cwd "$TEST_ROOT" \
    --herdr-workspace w7 --claude-session 11111111-1111-4111-8111-111111111111 --yes
  [ "$status" -ne 0 ]
  [[ "$output" == *"does not match Herdr's coordinator folder"* ]]

  FAKE_SESSION_KNOWN=1 FAKE_PROCESS_COPIES=2 run bash "$SRC/coordinator-runtime.sh" move --project demo --cwd "$TEST_ROOT" \
    --herdr-workspace w7 --claude-session 11111111-1111-4111-8111-111111111111 --yes
  [ "$status" -ne 0 ]
  [[ "$output" == *"two copies"* ]]

  touch "$FAKE_WORKSPACE_PRESENT"
  FAKE_RESTORE_REMAINS=1 run bash "$SRC/coordinator-runtime.sh" move --project demo --cwd "$TEST_ROOT" \
    --herdr-workspace w7 --claude-session 11111111-1111-4111-8111-111111111111 --yes
  [ "$status" -ne 0 ]
  [[ "$output" == *"Herdr restore record is still present"* ]]
  [ ! -e "$FAKE_REX_SESSION_PRESENT" ]
}

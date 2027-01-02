#!/usr/bin/env bats

load test_helper

setup() {
  setup_dotfiles_test
  SRC="$REPO_ROOT/tools/coordinator-vm"
  TEMPLATE="$SRC/azuredeploy.json"
  export CALLS="$TEST_ROOT/calls"
  : >"$CALLS"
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
  cp "$SRC/provision.sh" "$SRC/rex.service.conf" "$checkout/tools/coordinator-vm/"
  cp "$REPO_ROOT/libexec/rex" "$checkout/libexec/"
  cp "$REPO_ROOT/libexec/lib/"{artifacts,vm-setup}.sh "$checkout/libexec/lib/"
  cp "$REPO_ROOT/config/versions.env" "$checkout/config/"
  cat >>"$checkout/config/versions.env" <<'EOF'
REX_VERSION=1.0.1
REX_COMMIT=fd6318a2a8b1aeb29f554dc25d55aaaa8febbdb0
REX_RELEASE_BASE=https://example.test/rex/stable
REX_LINUX_AMD64_SHA256=placeholder
REX_LINUX_ARM64_SHA256=placeholder
EOF
  printf '#!/usr/bin/env bash\nprintf "bootstrap %%s global=%%s\\n" "$*" "${GIT_CONFIG_GLOBAL:-}" >>"$CALLS"\n' >"$checkout/libexec/bootstrap"
  printf '#!/usr/bin/env bash\n[[ "${DOTFILES_REX_PROVISIONING:-0}" == 1 ]] || exit 98\nprintf "dot-install\\n" >>"$CALLS"\n' >"$checkout/bin/dot-install"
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
[ "${1:-}" != version ] || printf 'rex 1.0.1\n'
exit 0
EOF
  chmod +x "$HOME/.local/bin/rex"
}

@test "provision bootstraps the server profile and enables Rex without Herdr" {
  local checkout="$HOME/.dotfiles"
  make_provision_checkout
  printf '#!/bin/sh\n' >"$HOME/.local/bin/claude"
  printf '#!/bin/sh\n' >"$HOME/.local/bin/uv"
  chmod +x "$HOME/.local/bin/claude" "$HOME/.local/bin/uv"
  stub_command curl 'exit 97'

  run bash "$checkout/tools/coordinator-vm/provision.sh" "$TEST_ROOT/identity"
  [ "$status" -eq 0 ]
  [ "$(cat "$CALLS")" = "bootstrap --non-interactive --profile server global=$TEST_ROOT/identity
dot-install
claude-skills
rex version
systemctl --user is-active --quiet rex.service
rex server install
systemctl --user daemon-reload
systemctl --user enable rex.service
systemctl --user is-enabled rex.service
systemctl --user disable --now rex.socket
rex skill setup --agent claude" ]
  [ ! -e "$HOME/.local/bin/herdr" ]
  [ ! -e "$XDG_CONFIG_HOME/systemd/user/coordinator-herdr.service" ]
  [ ! -e "$SRC/coordinator-herdr.service" ]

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

@test "provision installs the pinned Rex binary and enables its service" {
  local checkout="$HOME/.dotfiles" tarball="$TEST_ROOT/rex.tar.gz" pin_arch target digest
  make_provision_checkout
  mkdir -p "$HOME/.local/bin" "$TEST_ROOT/rex-src"
  for tool in claude uv; do
    printf '#!/bin/sh\nexit 0\n' >"$HOME/.local/bin/$tool"
    chmod +x "$HOME/.local/bin/$tool"
  done
  rm -f "$HOME/.local/bin/rex"
  cat >"$TEST_ROOT/rex-src/rex" <<'EOF'
#!/usr/bin/env bash
printf 'rex %s\n' "$*" >>"$CALLS"
[ "${1:-}" != version ] || printf 'rex 1.0.1\n'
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
  sed -i -E "s/^(REX_LINUX_${pin_arch}_SHA256)=.*/\\1=$digest/" "$checkout/config/versions.env"
  export TARBALL="$tarball"
  stub_command curl '
url=""; out=""
while [ $# -gt 0 ]; do
  case "$1" in --output) out=$2; shift ;; https://*) url=$1 ;; esac
  shift
done
printf "curl %s\n" "$url" >>"$CALLS"
case "$url" in https://example.test/rex/stable/rex-linux-*.tar.gz) cp "$TARBALL" "$out" ;; *) exit 97 ;; esac'

  run bash "$checkout/tools/coordinator-vm/provision.sh" "$TEST_ROOT/identity"
  [ "$status" -eq 0 ]
  # shellcheck source=config/versions.env
  source "$checkout/config/versions.env"
  grep -Fxq "curl $REX_RELEASE_BASE/rex-linux-$target.tar.gz" "$CALLS"
  grep -Fxq 'rex server install' "$CALLS"
  grep -Fxq 'rex skill setup --agent claude' "$CALLS"
  grep -Fxq 'systemctl --user disable --now rex.socket' "$CALLS"
  grep -Fxq 'systemctl --user enable rex.service' "$CALLS"
  run grep -Fxq 'rex server status' "$CALLS"
  [ "$status" -ne 0 ]
  cmp "$SRC/rex.service.conf" "$XDG_CONFIG_HOME/systemd/user/rex.service.d/50-coordinator-vm.conf"
  run "$HOME/.local/bin/rex" version
  [ "$output" = 'rex 1.0.1' ]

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
  [ "$status" -eq 0 ]
  [[ "$output" == *"Rex restart pending:"* ]]
  grep -q '^curl .*rex-linux-' "$CALLS"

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

@test "Rex is pinned to stable 1.0.1 for Linux architectures in the canonical manifest" {
  local release="$REPO_ROOT/config/versions.env"
  [ -f "$release" ]
  # shellcheck source=config/versions.env
  source "$release"
  [ "$REX_VERSION" = 1.0.1 ]
  [ "$REX_COMMIT" = fd6318a2a8b1aeb29f554dc25d55aaaa8febbdb0 ]
  [ "$REX_LINUX_AMD64_SHA256" = 5edbd023e837b88cc376b547ac0c8408091930ba61cb941e5b429da1e22a19ac ]
  [ "$REX_LINUX_ARM64_SHA256" = 8668f9a895c444e18c6df83094e290cdb920c5ae7cbc92eb4d3e12fc10d05cea ]
  [ "$REX_RELEASE_BASE" = "https://blob.superlogical.com/download/rex/stable/$REX_COMMIT" ]
}

@test "the Rex unit drop-in defines its terminal environment and an owner-only listener" {
  local dropin="$SRC/rex.service.conf"
  [ -f "$dropin" ]
  grep -Fxq 'ExecStart=%h/.local/bin/rex server run --log-format text --log-level warn --extra-listen tailnet://:7297' "$dropin"
  grep -Fxq 'Environment="SHELL=%h/.local/bin/fish"' "$dropin"
  grep -Fxq 'Environment="PATH=%h/.local/bin:%h/.local/share/mise/shims:/usr/local/bin:/usr/bin:/bin"' "$dropin"
  grep -Fxq 'Environment="DOTFILES_KEYRING_PROMPT=0"' "$dropin"
  grep -Fxq 'UMask=0077' "$dropin"
  grep -Fxq 'Restart=on-failure' "$dropin"
  run grep -Eq '^[^#]*((allow-anonymous|tailnet-allow-identified|tailscale-allow-tailnet-members|--tailscale)([ =]|$)|keyring)' "$dropin"
  [ "$status" -ne 0 ]
}

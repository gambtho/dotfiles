# Worker VM

This folder builds one named Ubuntu 24.04 worker in an existing Azure network.
A second, small template can create the shared NAT network once. The VM template
never creates a network and never assigns an Azure role.

The two profiles are:

- `general`: `Standard_D16as_v5`, 64 GiB, 256-GiB Premium SSD, worker tooling.
- `heavy`: the same VM and disk shape, plus Docker Engine and the pinned `kind`
  binary, with Docker in a 40-GiB soft / 48-GiB hard systemd memory slice.

The template gives every VM a system-assigned identity, Trusted Launch, Secure
Boot, vTPM, managed boot diagnostics and no public IP. The custom data installs
Tailscale and starts Rex with its own tailnet listener. Neither is enrolled
by cloud-init. The custom data contains no Tailscale key and performs no
GitHub, model or Azure sign-in.

| Role | Authority and work |
|---|---|
| Tom | Approves and runs the live Azure change, Tailscale sign-in and final retirement |
| coordinator | Pins the host key, pairs the worker, configures controller GitHub/forge mode and runs acceptance lanes |
| Azure operator preparing the handoff | Runs local checks and prepares values; this runbook gives no live-change authority |

## Files

| File | Purpose |
|---|---|
| `replacement.bicep` | A new dedicated NAT network and one D8 general worker in a single deployment |
| `deploy-replacement.sh` | Preview or deploy the bootstrap only in an empty resource group |
| `worker.bicep` | One VM, NIC and deny-all-inbound NSG in an existing subnet |
| `network.bicep` | One-time VNet, subnet, NSG, static IP and NAT Gateway |
| `cloud-init.yaml` | Secret-free, reviewable first boot with profile/revision placeholders |
| `render-cloud-init.sh` | Validates and renders the profile, admin and revision placeholders |
| `configure-system.sh` | Worker-specific journal settings, maintenance timer and heavy slice setup |
| `install-rex.sh` | Installs pinned Rex and enables its user units with a tailnet listener |
| `disk-guard.sh` | Warns at 70%; refuses heavy work at 80% and all new work at 85% |
| `prune.sh` | Weekly native cache cleanup and active-aware test-folder pruning |

## Pick the image version

Select an exact Canonical `Ubuntu-24_04-lts` `server` image version available to
the target subscription and region. Do not use `latest`. Record the version in
the deployment parameters so a later build remains reviewable.

Placeholder values below are intentionally public and operator-owned:

- `<SUBSCRIPTION>`: subscription identifier or name.
- `<LOCATION>`: Azure region, such as the existing fleet region.
- `<NETWORK_RG>` and `<WORKER_RG>`: existing resource-group choices.
- `<VNET_ID>`, `<SUBNET_ID>`, `<NAT_GATEWAY_ID>`: exact existing resource IDs.
- `<VM_NAME>`: a distinct build name, not an old machine's in-use name.
- `<PINNED_UBUNTU_IMAGE_VERSION>`: exact image version selected above.
- `<ADMIN_USER>` and `<PATH_TO_ADMIN_KEY.pub>`: a local admin and its public SSH key.

## Offline checks

Run all builds and schema checks before a preview or create. These commands do
not contact Azure:

```sh
az bicep build --file tools/worker-vm/network.bicep
az bicep build --file tools/worker-vm/worker.bicep
bash tools/worker-vm/render-cloud-init.sh general <ADMIN_USER> <PINNED_40_HEX_REVISION> \
  >worker-cloud-init.yaml
cloud-init schema --config-file worker-cloud-init.yaml
bats tests/worker_vm.bats
```

The `render-cloud-init.sh` revision must be one lowercase, 40-character Git commit.
Use a commit on the public `https://github.com/gambtho/dotfiles` `main` branch that
already contains the exact reviewed files. Fetch that branch, then compare the
remote-tracking SHA with the separately approved revision before rendering. Do not
render a local lane or worktree-only commit. The rendered file is safe to inspect
and contains no sign-in material.

## Bootstrap a new network with one D8 worker

Use `replacement.bicep` only for a dedicated new network. It uses the existing
network and worker modules and the `general` cloud-init profile. It creates one
`Standard_D8as_v5` (32 GiB) VM with a 128-GiB Premium SSD. It does not change the
default D16 profile or allow the heavy profile on a D8.

Use the worker parameter preparation below, but keep only `location`, `vmName`,
`ubuntuImageVersion`, `adminUsername`, `adminSshPublicKey` and `cloudInit`.
Add `vnetName` for the dedicated new network and `addressPrefix` and
`subnetAddressPrefix` for the approved CIDRs. Optionally set `subnetName`. Do not
pass IDs for an existing network. Use the operator's public SSH key.

Compile `replacement.bicep` as well as both modules. Azure requires the resource
group to exist even for what-if; if absent, get approval before creating the
empty group. Use a group reserved for this deployment with no concurrent changes.
Run the preview first. Run `create` only after the owner approves the full diff:

```sh
bash tools/worker-vm/deploy-replacement.sh what-if <SUBSCRIPTION> <WORKER_RG> worker-parameters.json
bash tools/worker-vm/deploy-replacement.sh create <SUBSCRIPTION> <WORKER_RG> worker-parameters.json
```

Expect only creates: one VM, one NIC without a public IP, two deny-inbound NSGs,
and one VNet/subnet with its NAT gateway and one NAT-only public IP. The VM's OS
disk is created from the pinned image. Both commands check the group is empty.
Do not bypass that check or retry a partial deployment over existing resources:
review the existing state and use the existing-network path if keeping it.

Use **First boot** below for verification, manual Tailscale enrollment, host-key
pinning and pairing. Reboot once when no lanes are active, then check the same
host key and paired status before the workload trial. Use the existing-network
worker template for subsequent replacements; the network module treats its
subnet list as authoritative.

## Create the shared network once

Only the owner of the live Azure change runs these commands. Use a dedicated VNet
for this fleet: incremental deployment treats this file's inline subnet list as
the desired subnet set. The template creates no VM and is separate so normal
worker replacements do not recreate or move the NAT path.

```sh
az deployment group what-if \
  --subscription <SUBSCRIPTION> \
  --resource-group <NETWORK_RG> \
  --template-file tools/worker-vm/network.bicep \
  --parameters location=<LOCATION>

az deployment group create \
  --subscription <SUBSCRIPTION> \
  --resource-group <NETWORK_RG> \
  --template-file tools/worker-vm/network.bicep \
  --parameters location=<LOCATION> \
  --name worker-network-<LOCATION>
```

After the approved creation, read these outputs from the deployment and use them
verbatim for every VM: `vnetId`, `subnetId` and `natGatewayId`. Check provider-side
IP allowlists before the first real workload. A successful template does not prove
that GitHub, model, registry or package authentication accepts the new source IP.

## Preview and create one worker

Render one profile and build a parameter file. `jq` reads the reviewed cloud-init
file directly into the parameter JSON:

Run from the root of a checkout whose `origin` is
`https://github.com/gambtho/dotfiles`:

```sh
(
set -e
PROFILE=general
case "$(git remote get-url origin)" in
  https://github.com/gambtho/dotfiles | https://github.com/gambtho/dotfiles.git) ;;
  *) printf '%s\n' 'origin is not the public dotfiles repository.' >&2; exit 1 ;;
esac
git fetch --no-tags origin main
DOTFILES_REVISION="$(git rev-parse origin/main)"
REVIEWED_REVISION="<APPROVED_40_HEX_REVISION>"
test "$DOTFILES_REVISION" = "$REVIEWED_REVISION" || {
  printf '%s\n' 'Remote main does not match the approved revision.' >&2
  exit 1
}
bash tools/worker-vm/render-cloud-init.sh "$PROFILE" <ADMIN_USER> "$DOTFILES_REVISION" \
  >worker-cloud-init.yaml
ADMIN_KEY_FILE="<PATH_TO_ADMIN_KEY.pub>"
ADMIN_KEY="$(cat "$ADMIN_KEY_FILE")"
jq -n \
  --arg location '<LOCATION>' \
  --arg vmName '<VM_NAME>' \
  --arg profile "$PROFILE" \
  --arg vmSize 'Standard_D16as_v5' \
  --argjson osDiskSizeGB 256 \
  --arg osDiskSku 'Premium_LRS' \
  --arg imageVersion '<PINNED_UBUNTU_IMAGE_VERSION>' \
  --arg adminUsername '<ADMIN_USER>' \
  --arg adminKey "$ADMIN_KEY" \
  --rawfile cloudInit worker-cloud-init.yaml \
  --arg vnetId '<VNET_ID>' \
  --arg subnetId '<SUBNET_ID>' \
  --arg natGatewayId '<NAT_GATEWAY_ID>' \
  '{
    "$schema": "https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#",
    contentVersion: "1.0.0.0",
    parameters: {
      location: {value: $location},
      vmName: {value: $vmName},
      profile: {value: $profile},
      vmSize: {value: $vmSize},
      osDiskSizeGB: {value: $osDiskSizeGB},
      osDiskSku: {value: $osDiskSku},
      ubuntuImageVersion: {value: $imageVersion},
      adminUsername: {value: $adminUsername},
      adminSshPublicKey: {value: $adminKey},
      cloudInit: {value: $cloudInit},
      vnetId: {value: $vnetId},
      subnetId: {value: $subnetId},
      natGatewayId: {value: $natGatewayId}
    }
  }' >worker-parameters.json
)
```

Review the parameter file. The only machine-readable SSH value should be the
public half. Keep the private key on the operator's machine. Then Tom approves
and runs the live commands:

```sh
az deployment group what-if \
  --subscription <SUBSCRIPTION> \
  --resource-group <WORKER_RG> \
  --template-file tools/worker-vm/worker.bicep \
  --parameters @worker-parameters.json

az deployment group create \
  --subscription <SUBSCRIPTION> \
  --resource-group <WORKER_RG> \
  --template-file tools/worker-vm/worker.bicep \
  --parameters @worker-parameters.json \
  --name <VM_NAME>
```

For `heavy`, change `PROFILE=heavy`; the VM, disk and security shape stay the same.
The template has no role-assignment resource. The VM identity starts with no Azure
role. The principal tools come from the repository's `server` package/mise profiles
and `tools/lane-worker/install.sh`: shell and Git runtimes, Pi and the pinned worker
review tools, Azure CLI and the lane-worker commands.

## First boot

cloud-init clones the public repository at the selected revision, runs the
headless `server` profile and enables weekly maintenance. Both VM profiles
install the pinned Rex binary and start its user service with a local Unix
socket and a separate `<VM_NAME>-rex` tailnet listener on port 7297. The service
starts on reboot without an interactive login. Its tailnet listener needs the
owner to approve the Rex device the first time. Cloud-init marks the account
for controller GitHub mode before bootstrap, so dotfiles do not add GitHub or
Gist credential helpers. The lane-worker installer exposes mise's `node`, `npm`,
and `npx` in `~/.local/bin`, where worker enrollment can find them without mise's
shell setup. Rex logs warnings and errors, not per-request INFO. On an existing
worker, `dot-update` refreshes the Rex drop-in without restarting the service.
If it reports a pending restart, run `make rex-restart` once the lane sessions
are idle.

Before the lane-worker install, cloud-init runs the same reviewed
Claude Code installer used by the coordinator VM and re-pins the skills plugin.
After that install, it applies the
repository's scoped Codex AppArmor fix and leaves sign-in manual. The installer is unpinned upstream; the repository helper downloads its script to a file rather
than piping it directly to a shell.
The heavy profile adds Docker Engine from its signed repository and the
repository-pinned `kind` binary, then places Docker in the memory-bounded slice.
It does not run the separately opt-in cluster-tools installer. The scripts are safe
to rerun. **First-boot verification (Tom)** runs before the manual enrollment
steps. It also confirms the scoped Codex sandbox check completed under the worker
account:

```sh
az vm run-command invoke \
  --subscription <SUBSCRIPTION> \
  --resource-group <WORKER_RG> \
  --name <VM_NAME> \
  --command-id RunShellScript \
  --scripts 'cloud-init status --long; journalctl -u cloud-final --no-pager -n 80'
```

Required post-boot steps, in order:

1. **Tailscale sign-in (Tom):** use Azure as the first-access path. Ask for a
   manual link and current status, approve the displayed device, and confirm its
   exact name:

   ```sh
   az vm run-command invoke \
     --subscription <SUBSCRIPTION> --resource-group <WORKER_RG> --name <VM_NAME> \
     --command-id RunShellScript \
     --scripts 'tailscale up --timeout 20s; tailscale status'
   ```

   This folder supplies no auth key, and cloud-init never runs `tailscale up`.
2. **host key pin (coordinator):** read the Ed25519 fingerprint from Azure, then
   compare it with the fingerprint on the coordinator's first Tailscale connection:

   ```sh
   az vm run-command invoke \
     --subscription <SUBSCRIPTION> --resource-group <WORKER_RG> --name <VM_NAME> \
     --command-id RunShellScript \
     --scripts 'ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub'
   ```

   On the coordinator, open the first interactive connection as
   `ssh <ADMIN_USER>@<VM_NAME>`. Accept the host key only if the displayed
   fingerprint exactly matches Azure; that writes the verified entry to the
   coordinator's standard `~/.ssh/known_hosts`. Then run `ssh-keygen -F <VM_NAME>`
   and record the match. Never reuse the replaced machine's pin.
3. **Rex device approval (Tom):** after the worker's host key is pinned, read
   the Rex service journal over SSH as `<ADMIN_USER>`:

   ```sh
   journalctl --user -u rex.service --boot --no-pager
   ```

   Open the Tailscale login link printed by Rex and approve `<VM_NAME>-rex`
   as a separate device from `<VM_NAME>`. Don't share the login link. Confirm
   the exact device name and check `rex server status` as the worker user.
4. **lane machine add and join (coordinator):** the dotfiles lane-worker installer
   does not install the private `lane` executable. The coordinator must provision
   the approved lane package through its established worker-delivery channel, then
   run `command -v lane` on the worker before continuing. Use the project's
   `lane machine add` flow on the controller and `lane machine join` flow on the
   worker for this distinct VM. Confirm the fresh worker UUID, host pin and Tailscale
   reachability before publishing work.
5. **Rex backend (coordinator):** after pairing, run this on the worker as
   `<ADMIN_USER>` to select Rex for new lanes:

   ```sh
   lane machine backend rex --server unix:///run/user/1000/rex/server.sock --yes
   ```

   If the worker user's UID isn't 1000, substitute the output of `id -u` for
   `1000` in the path.
6. **controller GitHub mode (coordinator):** verify the controller supplies Git and
   publication (controller forge mode in the pairing tooling). The worker must have
   no GitHub, model or Azure user sign-in. On the worker, `gh auth status` and
   `az account show` must report no authenticated user; installed Pi/model clients
   must likewise show no user login according to their own status command.
   On an existing controller-mode worker, run `touch ~/.dotfiles-controller-forge`
   as the worker user before the next `dot-install`. If updating a checkout
   pinned to a revision, check out the new approved revision first. The install
   removes the dotfiles-managed GitHub and Gist helpers without changing any
   credentials or helpers configured separately. Then run
   `make -C ~/.dotfiles lane-worker` to refresh the worker's tool links.
7. **first lane try (coordinator):** choose one approved low-risk `<PROJECT>` lane,
   as named in the private handoff, run `lane --host <VM_NAME> status <PROJECT>`
   before and after it, and read its report.
   Record `works`, `doesn't`, or `not tried` with the reason. Reboot once and repeat
   the read-only health/status check. Check `systemctl --user is-active rex.socket
   rex.service` before running `rex server status`. A heavy profile also needs one
   representative Docker/kind operation after reboot; a network hello-world is
   not enough.

Before the first real lane, check Tailscale, the exact project status command, the
pinned Git clone path, package mirrors and every required model or registry
operation from the new NAT source. Run `test -r /dev/tpmrm0` on the worker to
confirm that the vTPM device reaches the guest; template settings alone are not
guest evidence. Stop on any mismatch; do not make an old worker match a failing
replacement.

## Disk and maintenance policy

Call the guard as `<ADMIN_USER>`, which is the worker account and owns
`~/.dotfiles`, before admitting a new workload. It measures
the filesystem containing `--path` (the root filesystem by default), returns 0 for
admitted work, and returns 2 for refused or unreadable state. Admission must stop on
exit 2:

```sh
~/.dotfiles/tools/worker-vm/disk-guard.sh --workload code
~/.dotfiles/tools/worker-vm/disk-guard.sh --workload heavy
```

The script warns at 70 percent used, refuses a new heavy workload at 80 percent,
and refuses all new work at 85 percent. The weekly timer runs as `<ADMIN_USER>`.
It uses the repository's native cache pruner for Go, uv and npm with Docker cleanup
disabled for this worker timer, then scans only `~/lanes-test` for immediate child folders whose own mtime and regular files
are all older than 14 days. A child with an `.active` marker, a recent deep file, a
process whose working directory or executable is inside it, a symlinked root or a
foreign owner is preserved. Docker images, containers and volumes are not removed
by this timer; manage them through a separate, explicit heavy-worker maintenance
decision. The pruning script does not touch Git worktrees or lane control state.

Check the installed policy with:

```sh
cat /etc/worker-vm/profile
systemctl --user status worker-vm-maintenance.timer
systemctl show worker-heavy.slice -p MemoryHigh -p MemoryMax   # heavy profile
jq -r '."cgroup-parent"' /etc/docker/daemon.json                 # heavy profile
```

## Replace, verify, retire

Build the replacement beside the old VM with a distinct Azure and pairing name.
Keep the old VM, disk, Tailscale device and host key until the replacement has all
of these:

- clean cloud-init and a normal reboot;
- verified host key, Tailscale identity and vTPM state;
- healthy lane pairing and controller forge mode;
- one real lane report, plus the representative heavy operation for that profile;
- empty old-machine state observed through `lane --host <OLD_VM_NAME> status <PROJECT>`, with no running, queued or blocked task and no representative workload still active.

**Replacement decision (Tom):** approve the live build and Tailscale enrollment.
**Pairing and try (coordinator):** pin the host, add/join the machine, set controller
mode and run the acceptance lane.
The coordinator records the prepared values, validation results, pairing evidence,
first-lane result and approvals in the lane report. Stop dispatch to the old worker,
recheck for running, queued and blocked work, and keep the old host eligible for
rollback until the replacement's accepted work has drained and retirement is
separately approved.
**Retirement (Tom):** after the replacement passes and the old machine is observed
empty, select the exact old VM, its NIC/NSG/OS disk and Tailscale device to retire.
Do not include the shared VNet, subnet, NAT Gateway or public IP unless a separate
dependency-reviewed network retirement is approved. Do not infer retirement approval
from a green VM or PR.

Rollback means route no new work to the replacement and continue on the retained
old machine. A failed replacement is not repaired by copying its host key,
Tailscale state or TPM-sealed state from the old VM.

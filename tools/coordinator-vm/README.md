# Coordinator VM

One small always-on Linux VM in Azure that runs project coordinator sessions.
Everything needed to build it again is in this folder.

| File | What it is |
|---|---|
| `azuredeploy.json` | The Azure resources, as one subscription-level template |
| `deploy.sh` | Previews the template (`what-if`, the default) or creates it (`create`) |
| `cloud-init.yaml` | First boot: basic packages, a clone of this repository, `provision.sh` |
| `provision.sh` | Runs bootstrap and `dot-install` with the `server` profile, installs Claude Code, uv and pinned Rex, then enables Herdr and Rex side by side |
| `install-lanes.sh` | After the GitHub sign-in, installs lanes from its main branch with the Relay extra (`make coordinator-lanes`) |
| `coordinator-herdr.service` | User service that starts one Herdr session at boot |
| `rex-release.conf` | Exact preview build and SHA-256 digests for coordinator-only Rex installs |
| `rex.service.conf` | Rex drop-in: Herdr's terminal environment plus one owner-only tailnet listener |
| `coordinator-runtime.sh` | Dry-run-first one-project move and rollback between Herdr and Rex |
| `dotfiles-keyring-unlock.service` | Template for the system service that unlocks the keyring at boot; `make keyring-seal` installs it |

## What gets created

- A resource group (`rg-coordinator`, or `--resource-group NAME`) holding everything below.
- An Ubuntu 24.04 LTS VM, `Standard_D4as_v5` (4 vCPU, 16 GB), with a 128 GB
  Premium SSD, Trusted Launch and encryption at host.
- A network interface with **no public IP**, and a security group whose only
  rule denies all inbound traffic.
- A NAT gateway with one public IP, for outbound traffic only. New Azure
  networks no longer give a VM outbound access by default, and the box needs to
  reach package mirrors, GitHub, Azure Relay and Tailscale. Nothing can connect
  inward through it.
- A system-assigned identity with no role assignments. The template contains
  none, and nothing here adds any.

There is no backup or snapshot. The VM is rebuilt from this folder, and the
state worth keeping (each project's coordinator folder) is pushed to Git.
Sign-ins, pairings and the lanes registry are redone on a rebuild.

A plain JSON template rather than Bicep or a script of `az` commands: `what-if`
can preview a template before the resource group exists, a script cannot, and
JSON needs no extra compiler on the machine that deploys. `az bicep decompile`
turns it into Bicep if you prefer that later.

## Before you create it

1. Sign in with `az login` to the tenant that owns the subscription.
2. Register encryption at host once per subscription, and wait for `Registered`:

   ```sh
   az feature register --subscription SUBSCRIPTION_ID --namespace Microsoft.Compute --name EncryptionAtHost
   az feature show --subscription SUBSCRIPTION_ID --namespace Microsoft.Compute --name EncryptionAtHost --query properties.state
   ```

3. Check the VM size is offered to your subscription in the region you want
   (`az vm list-skus --subscription SUBSCRIPTION_ID -l REGION --size Standard_D4as_v5 --all`). The default
   region is `eastus2`.
4. Make a new SSH key pair for the admin account and pass its **public** half
   to `deploy.sh`. The private key stays on your own machine; commit neither.

## Preview and create

```sh
bash tools/coordinator-vm/deploy.sh what-if --subscription SUBSCRIPTION_ID --ssh-key ~/.ssh/KEY.pub
bash tools/coordinator-vm/deploy.sh create  --subscription SUBSCRIPTION_ID --ssh-key ~/.ssh/KEY.pub
```

`what-if` changes nothing. The admin account is `tng`; `--admin-user NAME`
picks another, and then replaces `tng` in the SSH commands below.
`--resource-group NAME` (default `rg-coordinator`) and `--vm-name NAME`
(default `coordinator`) name the group and the VM; the commands below use the
defaults. Both modes first check, read-only, whether the group already exists,
and stop if it is in a region other than `--location`. Both read your global Git name and email and write
them into cloud-init, because bootstrap needs a Git identity. cloud-init is
stored with the VM and readable by anyone who can read the VM, so it holds no
secrets.

The VM checks out the commit your checkout is on, so `create` fetches the
public repository's `main` and refuses a commit that is not on it. On the VM, `~/.dotfiles` starts detached at that
commit; `git -C ~/.dotfiles switch main` when you want it to follow main.

## First boot

cloud-init takes a while (it builds language runtimes). Its log is
`/var/log/coordinator-provision.log`; `cloud-init status --long` shows the
result. When it finishes, `~/.local/bin` holds `claude`, `uv` and `rex` as
well as Herdr. Claude Code comes from its official installer, which is not pinned;
Claude Code updates itself after that. uv is a pinned, digest-checked release
from `config/versions.env`. Rex is a separately pinned, digest-checked preview
archive listed in `rex-release.conf`: there is no stable channel yet, and the
archive-only install has no package channel or self-update path to move off the
pin. Full machines and lane workers do not install this Rex build. Full
machines no longer install Claude Code either (see `ai/README.md`); this VM
does because running Claude Code coordinator sessions is its job, and only this
recipe does it. Nothing below is automatic. **Lanes** marks a `lane` command; **Manual**
marks everything else.

### 1. Get a first shell (Manual)

The VM has no inbound path, so the first sign-in goes through Azure:

```sh
az vm run-command invoke --subscription SUBSCRIPTION_ID -g rg-coordinator -n coordinator --command-id RunShellScript \
  --scripts 'cloud-init status --long; tail -n 5 /var/log/coordinator-provision.log'
```

Repeat until it reports `status: done` and the log ends with "Provisioning
finished". Only then ask Tailscale for a sign-in link:

```sh
az vm run-command invoke --subscription SUBSCRIPTION_ID -g rg-coordinator -n coordinator --command-id RunShellScript \
  --scripts 'tailscale up --timeout 20s; tailscale status'
```

The output contains a Tailscale sign-in link. Open it, approve the machine,
then `ssh -i ~/.ssh/KEY tng@coordinator` over Tailscale, naming the private
half of the key you deployed. If the link
does not appear, use the Azure serial console instead; it needs a password on
the account first (portal: **Reset password**).

### 2. Sign in (Manual)

| Sign-in | Command |
|---|---|
| Tailscale | done in step 1 |
| GitHub | `make -C ~/.dotfiles keyring-init` in a human terminal if the login keyring is absent (`make -C ~/.dotfiles keyring-check`), then `gh auth login --hostname github.com --web --scopes read:public_key`, swapping `read:public_key` for a read-only scope no other machine uses (see "Signing in on more than one machine" in the top-level README) |
| Azure | `az login --use-device-code`, as yourself. Azure Relay needs a user sign-in; the VM's own identity has no roles |
| Claude Code | run `claude` and sign in; `provision.sh` installed it |

Your tenant may block device-code sign-in. If `az login --use-device-code` is
refused, sign in with the browser on your own machine through a forwarded port:

1. On the VM, run `BROWSER=echo az login`. With no browser to open, it prints
   the sign-in address instead and waits.
2. Find `redirect_uri=http%3A%2F%2Flocalhost%3APORT` in that address. The port
   changes every time.
3. In a second terminal on your own machine, forward that port:
   `ssh -i ~/.ssh/KEY -N -L PORT:localhost:PORT tng@coordinator`.
4. Open the printed address in your own browser and sign in. The last
   redirect, to `localhost:PORT`, now reaches `az` on the VM.

Run `gh` from a login shell (an interactive `ssh`, or `zsh -lc '...'`), so the
`gh` shim in `~/.dotfiles/bin` runs. A plain `ssh coordinator 'gh ...'` runs the
real `gh`. Do not run `gh auth setup-git`: the tracked Git config already makes
`gh` Git's credential helper, and the real `gh` writes that setting into the
tracked file, which leaves `~/.dotfiles` dirty. The shim sends it to
`~/.gitconfig.local` instead, and warns if `gh auth login` changes the tracked
file. If `git -C ~/.dotfiles status` shows `core/git/gitconfig.symlink`
changed, check `git -C ~/.dotfiles diff`. If the file had no other changes
before, undo it with `git -C ~/.dotfiles checkout -- core/git/gitconfig.symlink`;
otherwise drop only the helper lines with `git -C ~/.dotfiles checkout -p`.

### 3. Install lanes and start a fresh registry

- **Manual:** after the GitHub sign-in, install lanes from its main branch
  with the Relay extra, naming the private repository it is published from:
  `make -C ~/.dotfiles coordinator-lanes LANES_REPO=OWNER/REPO`. It uses the
  uv that `provision.sh` installed and Python 3.11, which uv downloads, and puts
  `lane` in `~/.local/bin`. Run it again to move to the current main.
- **Lanes:** `lane doctor`. The registry is the default `~/.developerlanes`;
  do not copy one from another machine.
- **Manual:** clone the first project's coordinator folder from its private
  repository. Coordinator folders only: no code clones or worktrees on this box.
- **Lanes:** `lane init` in that folder.

### 4. Let your own machine reach the VM over Azure Relay

- **Manual:** create two Hybrid Connections in your Relay namespace, both with
  client authorization required: `coordinator-owner-ssh` and
  `coordinator-task-status`. Give your user Azure Relay Listener and Azure
  Relay Sender on each connection, not on the namespace.
- **Lanes**, on the VM, inside the Herdr session: preview, read it, then repeat
  with `--yes`.

  ```sh
  lane machine setup coordinator --relay-id OWNER_SSH_CONNECTION_ARM_ID --tenant TENANT_ID \
    --status-relay sb://NAMESPACE.servicebus.windows.net/coordinator-task-status \
    --subscription SUBSCRIPTION_ID --project PROJECT
  ```

- **Manual:** make a new client key on your own machine, copy its public half
  to the VM, and compare fingerprints over a channel you trust.
- **Lanes**, on the VM: `lane machine pair --client-key client-key.pub --fingerprint SHA256:...`
  writes an offer. **Manual:** copy the offer back.
- **Lanes**, on your machine: `lane machine pair coordinator --from worker-offer.json --identity /path/to/client-key --fingerprint SHA256:...`,
  then `lane connect coordinator --check`, then `lane connect coordinator`.

### 5. Save your workers on the VM

For each worker the coordinators will use:

- **Lanes:** `lane host add WORKER --relay sb://.../STATUS_CONNECTION --tenant TENANT_ID --subscription SUBSCRIPTION_ID`,
  and again with `--start` and with `--answer --owner-identity /path/to/key`
  for the grants you want this box to hold.
- **Manual:** the answer key is a new key made on the VM. Its public half must
  be trusted on each worker (`lane machine pair --client-key ... --answer` there).
  Never copy a private key between machines.
- **Lanes:** `lane --host WORKER status PROJECT` to check.

### 6. Rex beside Herdr

`provision.sh` keeps `coordinator-herdr.service` installed and enabled, and
also runs `rex server install` as the admin user. It then enables `rex.service`
for future boots and leaves its first start to the operator, because Tailscale
has not been enrolled during first-boot provisioning. A remote tailnet
connection cannot start Rex through its local `rex.socket`. Lingering keeps the
user service running without a login session. The managed `rex.service` drop-in carries Herdr's shell, PATH, umask
and keyring-prompt suppression. It adds only the existing machine's Tailscale
address on port 7297. The listener admits the node owner; it has no anonymous,
identified-tailnet or broad tailnet flag and does not create a second Tailscale
device.

**Manual, after installing a merged revision:**

```sh
cd ~/.dotfiles
bash tools/coordinator-vm/provision.sh
systemctl --user start rex.service
rex version
rex skill status
rex server status
systemctl --user status rex.socket rex.service coordinator-herdr.service
```

`rex server status` must show the local owner socket and the intended tailnet
listener with `admission: tailscale_owner`. `rex skill status` must show Claude's
skill and hook as current. If Rex is already installed, rerunning provision is
idempotent and does not use a repository channel or updater to replace the pin.
It does not restart a running Rex service because that would end live sessions;
when a reviewed pin or drop-in changes, apply the provisioned files during an
idle maintenance window and restart `rex.service` only after coordinators are
stopped or moved to Herdr.

**Manual, once:** after `gh auth login`, run `make -C ~/.dotfiles keyring-seal`
(types the keyring password once, uses sudo), then `sudo reboot` and check
`make -C ~/.dotfiles keyring-check`, `gh api user --jq .login`,
`systemctl --user is-active rex.service` and `rex server status` without
unlocking. The user Rex service intentionally does not wait for the keyring
system unit: `systemctl --user` cannot order on it reliably. Gate resuming a
coordinator instead. If a keyring check fails, inspect
`systemctl status dotfiles-keyring-unlock` and use
`make -C ~/.dotfiles keyring-unlock` by hand. Herdr and Rex may start before the
unlock finishes, so never resume coordinator work until the check passes.

### 7. Pilot and move one project

Keep one Herdr workspace per project until it moves. Moved coordinators share one
Rex session named `coordinators`, with one project-named Rex window each. The app
displays that window as a tab. Rex starts Claude outside tmux so Claude's native
OSC 7501 events show working, blocked and done states in the app.

Push the coordinator folder, finish its current turn, and record the Claude
session ID and Herdr workspace ID. The workspace ID is visible in
`herdr workspace list`; this finds the selected workspace's reported Claude
session ID:

```sh
WORKSPACE=HERDR_WORKSPACE_ID
herdr agent list | jq -r --arg workspace "$WORKSPACE" \
  '.result.agents[] | select(.workspace_id == $workspace and .agent == "claude")
   | .agent_session.value'
```

Before changing either runtime, verify the keyring and review the script's
exact plan. Replace the project label and private coordinator-folder path:

```sh
make -C ~/.dotfiles keyring-check
gh api user --jq .login
~/.dotfiles/tools/coordinator-vm/coordinator-runtime.sh move \
  --project PROJECT \
  --cwd ~/PROJECT_COORDINATOR_FOLDER \
  --herdr-workspace "$WORKSPACE" \
  --claude-session CLAUDE_SESSION_ID
```

Nothing changes without `--yes`. The dry run verifies that Herdr knows that
Claude session and shows the close, Rex window create and one-process checks.
After reviewing it, repeat the same command with `--yes`. Before closing Herdr,
the script writes a recovery record under
`~/.local/state/dotfiles/coordinator-runtime`. It then closes the Herdr
workspace, refuses if its restore record survives, and resumes `claude` in a
window labelled for the project. The first move creates the `coordinators` Rex
session with that project window as its initial window; later moves add one tab
to the existing session. It checks for one resumed process and refuses if the
session or window identity is unknown or two resumed copies appear. If the move
stops after closing Herdr, do not repeat it: run the rollback command below to
recover from the saved record.

Open the Rex app, add the VM's existing Tailscale address as
`http://TAILNET_NAME:7297`, and select the `coordinators` session and the project
window shown as a tab. Run one full coordinator cycle: working, a real blocked
question or permission, the answer, done, state/report persistence and one
`lane` command.
Check that Herdr has no workspace for the project and that the Rex tab holds the
same transcript and last decision. Pilot only this project until that cycle is
accepted; then move the next one.

Rollback keeps the same Claude transcript and requires the same single-owner
check. If Rex is down, check the keyring first and explicitly start `rex.service`
before rollback; the script refuses to start it itself because that can restore
other saved sessions. Then:

```sh
~/.dotfiles/tools/coordinator-vm/coordinator-runtime.sh rollback --project PROJECT
~/.dotfiles/tools/coordinator-vm/coordinator-runtime.sh rollback --project PROJECT --yes
```

The first line is a dry run. The applied command closes only the project's Rex
window and verifies that window is gone; the `coordinators` session and every
other project tab stay running. It then recreates one Herdr workspace in the same
folder, starts `claude --resume` there and updates the local move record. Old
move records that name a removed per-project session are resolved from the
project-labelled window in `coordinators`, or refused if that window cannot be
identified. Do not open a fresh Claude conversation when resume fails. Keep
Herdr installed and enabled through the pilot and every rollback.

Use this window-aware version to roll back every move whose record has a
`rex-window` or `rex-window-moving` runtime before replacing the script with an
older copy. Older scripts refuse those shared-window markers, so a script-only
downgrade cannot safely recover those moves.

## Rebuild or remove

- **Rebuild:** delete the VM and run `deploy.sh create` again; the template is
  incremental. The OS disk goes with the VM, so the registry, pairings and
  every sign-in and the sealed keyring password are gone: redo "First boot" from step 1. Push each coordinator
  folder first. Before signing the new VM in to Tailscale, remove the old
  `coordinator` device in the Tailscale admin console, or the new one is named
  `coordinator-1`. The new VM also has a new SSH host key: run
  `ssh-keygen -R coordinator` on your own machine, and compare the fingerprint
  SSH then offers with `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` run
  through `az vm run-command invoke`.
- **Removal:** delete the resource group.

### Build a replacement beside the old one

To move the coordinator to another region, build the new VM first and keep the
old one until the new one works. Give the new one its own resource group:
group names ignore case, so the default `rg-coordinator` is the old VM's group,
and `deploy.sh` refuses it in another region.

```sh
bash tools/coordinator-vm/deploy.sh what-if --subscription SUBSCRIPTION_ID --ssh-key ~/.ssh/KEY.pub \
  --location westus3 --resource-group rg-coordinator-westus3
bash tools/coordinator-vm/deploy.sh create  --subscription SUBSCRIPTION_ID --ssh-key ~/.ssh/KEY.pub \
  --location westus3 --resource-group rg-coordinator-westus3
```

The preview should list only new resources in `rg-coordinator-westus3`. Then
follow "First boot" with `-g rg-coordinator-westus3` in the `run-command`
lines. The new VM is a separate machine: it needs its own sign-ins, registry
and pairings.

The VM name can stay `coordinator`, but the old VM keeps that name in Tailscale
until you remove it, so the new one joins under another name, usually
`coordinator-1`: use the name the Tailscale admin console shows for SSH meanwhile. Once the old VM is gone, delete its resource group
and its Tailscale device, then rename the new device to `coordinator` in the
Tailscale admin console. `--vm-name` gives the new VM a different name instead,
for good.

## Not tested yet

No VM has been created from this. cloud-init passes `cloud-init schema`, and
`what-if` accepts the template, but first boot, `dot-install` on a clean
Ubuntu server, the Tailscale sign-in link through run-command and the
forwarded-port sign-in have not run for real. Neither have the Claude Code, uv
and Rex installs in `provision.sh`, the Rex tailnet pilot or `make
coordinator-lanes`. Expect to fix something on the first build.

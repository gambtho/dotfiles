# Coordinator VM

One small always-on Linux VM in Azure that runs project coordinator sessions.
Everything needed to build it again is in this folder.

| File | What it is |
|---|---|
| `azuredeploy.json` | The Azure resources, as one subscription-level template |
| `deploy.sh` | Previews the template (`what-if`, the default) or creates it (`create`) |
| `cloud-init.yaml` | First boot: basic packages, a clone of this repository, `provision.sh` |
| `provision.sh` | Runs bootstrap and `dot-install` with the `server` profile, installs Claude Code, uv and pinned Rex, and enables Rex at boot |
| `install-lanes.sh` | After the GitHub sign-in, installs lanes from its main branch with the Relay extra (`make coordinator-lanes`) |
| `rex.service.conf` | Rex drop-in: coordinator shell environment and one owner-only tailnet listener |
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
result. When it finishes, `~/.local/bin` holds `claude`, `uv` and `rex`.
Rex is the only terminal server provisioned. Claude Code comes from its official
installer, which is not pinned;
Claude Code updates itself after that. uv and Rex are pinned, digest-checked
releases from `config/versions.env`. Rex uses a binary-only install, with no
package channel or self-update path. Every Linux lane worker gets the same Rex
pin. Later `dot-install` runs detect the coordinator's Rex drop-in and skip
Herdr installation and release checks.
macOS continues to use the Rex app's server. Full machines no longer install
Claude Code either (see `ai/README.md`); this VM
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

### 4. Save your workers on the VM

Use Tailscale SSH from your own machine for VM administration. The old inbound
`lane machine setup --relay-id` workflow for enrolling the coordinator *as a
worker* is not part of this recipe: it requires a Herdr context. The VM can
still use Azure Relay as a client to reach its workers.

For each worker the coordinators will use:

- **Lanes:** `lane host add WORKER --relay sb://.../STATUS_CONNECTION --tenant TENANT_ID --subscription SUBSCRIPTION_ID`,
  and again with `--start` and with `--answer --owner-identity /path/to/key`
  for the grants you want this box to hold.
- **Manual:** the answer key is a new key made on the VM. Its public half must
  be trusted on each worker (`lane machine pair --client-key ... --answer` there).
  Never copy a private key between machines.
- **Lanes:** `lane --host WORKER status PROJECT` to check.

### 5. Start and verify Rex

`provision.sh` runs `rex server install` as the admin user and enables
`rex.service` for future boots. It disables `rex.socket`: a remote tailnet
connection cannot start Rex through the local socket. Lingering keeps the user
service running without a login session. The Rex drop-in sets the coordinator
windows' shell, PATH, umask and keyring-prompt behavior without relying on a
login environment. It listens on the existing machine's Tailscale address on
port 7297. The listener admits the node owner; it has no anonymous,
identified-tailnet or broad tailnet flag and does not create a second Tailscale
device.

**Manual, after enrolling Tailscale:**

```sh
systemctl --user start rex.service
systemctl --user is-enabled rex.service
rex version
rex skill status
rex server status
```

`rex server status` must show the local owner socket and the intended tailnet
listener with `admission: tailscale_owner`. `rex skill status` must show Claude's
skill and hook as current. For Rex updates, `dot-update` replaces only the
pinned binary and prints a restart-pending line if needed; it never restarts a
running Rex service.
`make rex-restart` refuses while the `lanes` or `coordinators` Rex sessions have
windows, unless explicitly run with `FORCE=1`. It restarts the user service,
then verifies the pinned server version and tailnet listener. A changed drop-in
is still provisioned through the coordinator recipe; the normal update path
does not rewrite it. To apply the `warn` log level on a deployed coordinator,
stop Rex after its sessions are idle or moved, rerun `provision.sh`, then
start and verify `rex.service`. Warnings and errors still go to the journal.

**Manual, once:** after `gh auth login`, run `make -C ~/.dotfiles keyring-seal`
(types the keyring password once, uses sudo), then `sudo reboot` and check
`make -C ~/.dotfiles keyring-check`, `gh api user --jq .login`,
`systemctl --user is-active rex.service` and `rex server status` without
unlocking. The user Rex service intentionally does not wait for the keyring
system unit: `systemctl --user` cannot order on it reliably. Gate resuming a
coordinator instead. If a keyring check fails, inspect
`systemctl status dotfiles-keyring-unlock` and use
`make -C ~/.dotfiles keyring-unlock` by hand. Rex may start before the unlock
finishes, so never resume coordinator work until the check passes.

### 6. Open coordinator windows in Rex

Use one Rex session named `coordinators`, with one project-named window per
coordinator. From the VM, use the first command for the first project and the
second for each additional project:

```sh
rex session new coordinators --cwd ~/PROJECT_FOLDER --window PROJECT -- claude
rex window new -s coordinators PROJECT --cwd ~/PROJECT_FOLDER -- claude
```

When restoring an existing transcript already on this VM, use
`claude --resume CLAUDE_SESSION_ID` in place of `claude` and check that the
transcript is not already open. Start Claude directly, not inside tmux, so its
activity events reach Rex. In the Rex app, add `http://TAILNET_NAME:7297` and
select the project tab in `coordinators`.

## Retire Herdr on an existing coordinator VM

Run this as the VM admin, over a separate Tailscale SSH connection, after
updating the checkout to the merged Rex-only revision. Do not rerun provisioning
or restart Rex for this cleanup. First preview the change with these read-only
checks:

```sh
unit_dir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
legacy_unit="$unit_dir/coordinator-herdr.service"
systemctl --user is-active rex.service
systemctl --user is-enabled rex.service
rex --autostart=false server status
rex --autostart=false session list
systemctl --user show coordinator-herdr.service -p ActiveState -p UnitFileState -p FragmentPath
systemctl --user list-units --all 'lanes-*' 'dotfiles-*' 'coordinator-herdr.service'
ls -l -- "$legacy_unit" "$HOME/.local/bin/herdr"
"$HOME/.local/bin/herdr" pane list
```

Confirm the Rex owner-only listener and coordinator windows in the app. The
Herdr pane list must be empty, and `FragmentPath` must be the legacy unit above.
Also verify independent SSH access and check whether any local lanes listener,
Heeler setup or other service still uses Herdr. Do not proceed if anything
still depends on it or the pane query fails. These steps assume the default
binary path and the old provisioner's user unit, not a package manager install.

Once those checks pass, stop and disable the legacy unit. Only if that succeeds,
remove its file and the old binary (leave Herdr configuration, migration records
and Claude transcripts alone):

```sh
systemctl --user disable --now coordinator-herdr.service &&
  rm -- "$legacy_unit" "$HOME/.local/bin/herdr" &&
  systemctl --user daemon-reload
```

Verify the unit is gone and Rex is still up, then run one normal coordinator
turn and a `lane` command against a worker:

```sh
systemctl --user show coordinator-herdr.service -p LoadState -p ActiveState
systemctl --user is-active rex.service
rex --autostart=false server status
```

Expect `LoadState=not-found` and `ActiveState=inactive` for the old unit. Normal
`dot-update` runs will not reinstall Herdr on the coordinator.

## Rebuild or remove

- **Rebuild:** delete the VM and run `deploy.sh create` again; the template is
  incremental. The OS disk goes with the VM, so the registry, pairings and
  every sign-in and the sealed keyring password are gone: redo "First boot" from step 1. Push each coordinator
  folder first. Before signing the new VM in to Tailscale, remove the old
  `coordinator` device in the Tailscale admin console, or the new one is named
  differently. The new VM also has a new SSH host key: run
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
with a numeric suffix. Use the name the Tailscale admin console shows for SSH meanwhile. Once the old VM is gone, delete its resource group
and its Tailscale device, then rename the new device to `coordinator` in the
Tailscale admin console. `--vm-name` gives the new VM a different name instead,
for good.

## Verification limits

First boot with only Rex and the legacy-unit cleanup have not been exercised
on a live VM for this change.

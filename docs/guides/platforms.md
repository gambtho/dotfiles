# Platform notes

What bootstrap and `dot-install` do differently on each system.

## macOS

On a pristine macOS machine without Homebrew, `make bootstrap` needs to run the
upstream Homebrew installer script. That remote installer execution is
disabled by default; review the Homebrew install script source, then opt in
explicitly:

```bash
ALLOW_REMOTE_INSTALLERS=1 make bootstrap
```

Without that consent, `make bootstrap` stops at the Homebrew install step with
`Remote installer execution is disabled.`, the script's URL, and the command to
rerun. Bootstrap puts a fresh Homebrew on its own PATH (`/opt/homebrew` on Apple
silicon, `/usr/local` on Intel). New shells find it without a manual step: on
Apple silicon the Homebrew installer writes `/etc/paths.d/homebrew`, and
`/usr/local/bin` is already in `/etc/paths`. An older Apple silicon install may
lack that file; then run `eval "$(/opt/homebrew/bin/brew shellenv)"` in the new
terminal first.

The reviewed macOS defaults are opt-in: run `make macos-defaults` explicitly.
They are not applied by bootstrap or dot-install.

## Arch and CachyOS

On Arch and CachyOS, package installation uses `pacman -Syu` to avoid partial
upgrades. It uses the configured repositories for `github-cli` and `azure-cli`
(the latter in the `work` profile), not vendor APT repositories. The `work`
profile installs Microsoft's VS Code build (`visual-studio-code-bin`) only
if it's in a configured repository or `paru` or `yay` can build it as your regular
user. If you have neither, the installer first adds `paru`, with a full upgrade,
when a configured repository has it, as CachyOS's do. Arch's own don't, so install one yourself
there; until then the installer names each package it skips.
The `personal` and `work` profiles install 1Password, Claude Desktop, ChatGPT and
Discord the same way; if one fails to install, the installer warns and carries on.
They also install Tailscale and start its service, without joining a tailnet: run
`sudo tailscale up` to sign in. To keep it off, run
`sudo systemctl mask --now tailscaled`; a service that's only stopped or disabled
is turned back on by the next `dot-install`.
If `tailscale status` says systemd-resolved and NetworkManager are wired together
incorrectly, link `/etc/resolv.conf` to `/run/systemd/resolve/stub-resolv.conf`
as [Tailscale describes](https://tailscale.com/s/resolved-nm); the installer
doesn't change DNS settings.

The `work` package list includes ffmpeg, asciinema and rustup.

## Ubuntu, Debian and WSL

The `work` package list includes ffmpeg, asciinema and rustup. APT package
provisioning installs `work/apt-preferences/asciinema` as
`/etc/apt/preferences.d/dotfiles-asciinema`. It keeps asciinema on the release named
there, allowing newer distro revisions of it. It fails
before installing or upgrading packages if no compatible APT candidate is
available, including when a newer asciinema is already installed; it never
silently downgrades. Other packages continue to receive normal distro upgrades.

On every APT-based profile, package provisioning adds GitHub's own `gh` repository
(`/etc/apt/sources.list.d/github-cli.list`, keyring
`/etc/apt/keyrings/githubcli-archive-keyring.gpg`) and prefers it for `gh` with
`/etc/apt/preferences.d/gh-from-github` (priority 600). Ubuntu's `gh` is far
behind, and Ubuntu Pro's esm-apps pin (510) would otherwise keep it. An older
`gh` is upgraded once GitHub's key and index download; if either fails, the
run warns and continues, and the next `bin/dot-install` or `bin/dot-update`
does it. A machine that already lists
GitHub's repository in another source file keeps that entry. macOS gets `gh`
from the Brewfile.

On Ubuntu and WSL, running `bin/dot-install` or `bin/dot-update` also authorizes
adding the Git PPA (`ppa:git-core/ppa`) without a prompt. The source stays
registered even if installing Git from it then fails. To remove it, run
`sudo apt-add-repository --remove ppa:git-core/ppa`.

If an earlier package install was cut off, `dot-install` skips packages and Git,
still runs the other phases, and ends with the repair commands. On WSL it gives
them only after the [SSH check below](#wsl-services) passes.

Linux provisioning also installs checksum-pinned Mike Farah `yq` into
`~/.local/bin` as a required tools phase, using `config/versions.env`. This is not
the Python/jq-wrapper package named `yq` in Ubuntu's APT repositories. macOS
continues to install `yq` through the Homebrew package list. CI uses the same
pinned artifact installer before running repository checks.

### WSL services

WSL provisioning requires a running systemd instance before its first APT action.
If unavailable, follow Microsoft's [systemd enablement instructions](https://learn.microsoft.com/en-us/windows/wsl/systemd),
preserving existing `/etc/wsl.conf` settings, then restart the affected distro.
The installer does not edit that file or terminate WSL for you.

All WSL profiles install OpenSSH server and Tailscale from its official signed
APT repository. An existing Root-controlled repository with the expected signed
source declaration and official signing-key fingerprint is reused without fetching
setup artifacts again; comments are preserved. Signing-key rotation or a foreign
repository layout requires explicit maintenance rather than silent replacement.
On fresh hosts, both stock SSH units are masked before package
installation or upgrade, so installing the server does not enable port 22.
Already-masked stock SSH is preserved; active, customized or unknown SSH deployments
require explicit migration rather than being stopped or replaced.
Installing Tailscale does not join a tailnet or enable Tailscale SSH, Serve or Funnel.

For an existing host, the accepted stock-SSH state is **both units inactive and
masked, with no port-22 listener**. Inspect before deciding to migrate:

```bash
systemctl show ssh.service ssh.socket -p ActiveState -p UnitFileState -p FragmentPath -p DropInPaths
ss -H -ltn 'sport = :22'
```

If the stock units are **already inactive and unneeded**, the operator may run
`sudo systemctl mask ssh.service ssh.socket`, then rerun the installer. This does
not stop an active service. If SSH is active, needed, customized or uncertain,
arrange a separate migration that preserves access; do not force replacement of
custom units. The installer never performs that migration for you.

## Azure Linux 3

On Azure Linux 3, `tdnf` installs packages from the configured Azure Linux
repositories without adding repositories or running a system-wide upgrade.
GitHub CLI comes from Azure Linux's base repository, and the `work` profile
gets Azure CLI from its Microsoft Open-Source repository. Neovim stays pinned
through mise on `personal` and `work`. The installer names unavailable tools
and points to their upstream installation options. GitHub CLI is installed, but
[managed `gh auth login`](keyring.md) is not ready on a stock
Azure Linux 3 install: provisioning does not set up its credential store.

## Windows

`platforms/windows/boxstarter.ps1` sets up a new Windows PC. It is separate from
everything else here, nothing runs it, and its header has the one-click Boxstarter
link. Read it first: it removes preinstalled apps, installs developer tools and WSL 2,
turns on Developer Mode, and turns User Account Control off while it runs.

For the terminal colours, see [Terminals and themes](terminals.md).

## Server log limits

On systemd Linux hosts, the `server` and `worker` profiles set a 1 GiB journal
cap and leave any tighter existing cap in place. Logrotate checks syslog and
messages hourly, rotates them above 50 MiB, and keeps three archives. The newest
archive stays uncompressed until the next rotation so rsyslog can reopen its log.
These are rotation thresholds, not hard limits on the size of active files.

Run `make server-logs` to apply just these settings on an existing host, including
Azure Linux 3.0. This uses sudo and restarts journald and the logrotate timer.
File rotation needs logrotate 3.21 or newer and its systemd timer, as shipped in
Ubuntu 24.04 and Azure Linux 3.0. The installer doesn't delete existing logs;
normal log retention applies.

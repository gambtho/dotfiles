# dotfiles

Personal dotfiles for Linux, macOS, and WSL. Built around fish + Starship + mise, with a small zsh setup for servers and workers.

## Quick Start

```bash
git clone https://github.com/gambtho/dotfiles.git ~/.dotfiles
cd ~/.dotfiles
make bootstrap
```

If Make is not installed yet, run `bash libexec/bootstrap` from the repository
root instead. Advanced flags also use the private entrypoint directly, for
example `bash libexec/bootstrap --non-interactive --profile server` (requires
an existing Git identity; set it in `~/.config/git/config` on a fresh machine
so `~/.gitconfig` is free for the managed link). It also accepts `--profile personal|work|server|worker` and
`--allow-remote-installers`; there is no Make argument-forwarding interface.

`make bootstrap` will:
1. Install OS prerequisites (Homebrew on macOS; APT on Ubuntu, Debian, and WSL; pacman on Arch and CachyOS; tdnf on Azure Linux 3), plus Zsh and mise
2. Set up `.gitconfig.local` from template (prompts for name and email)
3. Offer to set up secondary GitHub identities and a machine-local owner map
   (skipped with `--non-interactive`; see [Multiple GitHub Accounts](#multiple-github-accounts))
4. Prompt for profile selection (`personal`, `work`, `server`, or `worker`)
5. Symlink all dotfiles and `config/` directories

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

On Azure Linux 3, `tdnf` installs packages from the configured Azure Linux
repositories without adding repositories or running a system-wide upgrade.
GitHub CLI comes from Azure Linux's base repository, and the `work` profile
gets Azure CLI from its Microsoft Open-Source repository. Neovim stays pinned
through mise on `personal` and `work`. The installer names unavailable tools
and points to their upstream installation options. GitHub CLI is installed, but
[managed `gh auth login`](#linux-credential-keyring) is not ready on a stock
Azure Linux 3 install: provisioning does not set up its credential store.

After bootstrap, open a new terminal so it picks up Homebrew's PATH, then run
`~/.dotfiles/bin/dot-install` (or `~/.dotfiles/bin/dot-update`) to install
packages and language runtimes.

### WSL service prerequisites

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

## Structure

```
~/.dotfiles/
  bin/            # Exactly six public commands, exported on PATH
  libexec/        # Private maintenance entrypoints and sourced libraries; never on PATH
  core/           # Always loaded: shell (fish, zsh), git, path, env
  languages/      # Runtime tooling: go, ruby, python, rust, mise
  tools/          # Tool configs: docker, kubernetes
  platforms/      # OS-specific: linux/, macos/, windows/
  work/           # Work context: only sourced when work profile is active
  ai/             # Pi configuration, skills plugin pin, standalone Copilot CLI bootstrap
  profiles/       # Machine profiles: personal.zsh, work.zsh, server.zsh; apps/ lists optional app groups
  config/         # XDG config files, symlinked to ~/.config/<name>
  docs/automation-reports/ # Weekly automation review reports
```

## Shells

fish is the interactive shell, with Starship as the prompt. zsh keeps a small
configuration without plugins, for servers, workers and any machine that hasn't
switched. Both share the prompt in `config/starship.toml`, unless you create
`~/.config/starship.toml`.

`dot-install` installs fish and Starship from pacman on Arch and Homebrew on
macOS. Elsewhere it unpacks the pinned upstream builds into `~/.local/bin`,
because Ubuntu's fish is old and Azure Linux has none. A new `personal` or `work`
machine gets fish as its login shell; `server` and `worker` get zsh. An existing
fish or zsh login shell is never changed. To switch a zsh machine:

```bash
make fish-shell
```

Only `~/.config/fish/config.fish` is linked. An existing one becomes
`~/.config/fish/local.fish`, which loads last and is the place for machine-local
settings; an untouched distro default is backed up instead. fish doesn't read
`~/.localrc`.

Git and kubectl shortcuts are abbreviations: they expand to the full command as
you type. They live in `core/fish/abbreviations.fish`, and functions in
`core/fish/functions/`. Change the zsh aliases too when adding one that servers
need. CI tests against Ubuntu's fish, which is older than the pinned version.

## Profile System

Create `~/.dotfiles-profile` (not git-tracked) to select which profile is active:

```bash
echo "personal" > ~/.dotfiles-profile   # or "work", "server", or "worker"
```

`make bootstrap` prompts for this on first run. On macOS, `worker` uses the small
`platforms/macos/brewfile.worker` baseline and skips VS Code, Nerd Fonts, Neovim,
and the standalone Copilot CLI. Other profiles keep the broad manifest.

The reviewed macOS defaults are opt-in: run `make macos-defaults` explicitly.
They are not applied by bootstrap or dot-install. The `work` profile sources every
`work/*.zsh` on disk. Tracked files there hold only generic tooling (paths, krew,
apt repositories); employer-specific aliases, identities, and endpoints belong in
a machine-local `work/*.local.zsh` (gitignored — copy
`work/aliases.local.zsh.example` to get started). All `work/*.zsh` files
self-guard with `[[ -z "$WORK_PROFILE" ]] && return` to prevent accidental loading.
fish loads `work/*.fish` the same way; its machine-local copy is
`work/aliases.local.fish`.

The APT and pacman `work` package lists include ffmpeg, asciinema, and rustup. Arch uses
its repository release of asciinema. APT package provisioning installs `/etc/apt/preferences.d/dotfiles-asciinema` to keep asciinema
on upstream **2.4.0**, allowing newer distro revisions of that release. It fails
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
them only after the SSH check above passes.

Linux provisioning also installs checksum-pinned Mike Farah `yq` into
`~/.local/bin` as a required tools phase, using `config/versions.env`. This is not
the Python/jq-wrapper package named `yq` in Ubuntu's APT repositories. macOS
continues to install `yq` through the Homebrew package list. CI uses the same
pinned artifact installer before running repository checks.

## Optional Desktop Apps

On Arch and CachyOS, a machine can also choose groups of desktop apps. List them
in `~/.dotfiles-apps` (not git-tracked), one per line, whatever the profile:

```bash
printf '%s\n' gaming printing > ~/.dotfiles-apps
```

| Group | Installs |
|---|---|
| `browser` | Firefox |
| `chat` | Telegram |
| `documents` | Pandoc and XeLaTeX for building PDFs, with a fallback font for Chinese and Japanese |
| `eve` | What EVE Online, pyfa and jEveAssets need to run; see [the guide](docs/guides/optional-apps.md) |
| `gaming` | Steam, CachyOS's Proton and `umu-launcher` |
| `meetings` | Zoom |
| `printing` | CUPS, printer discovery and the printer settings app |
| `video` | OBS Studio |

`make apps` upgrades the system and installs them; `dot-install` and `dot-update`
do the same. `make apps-check` shows what is chosen and missing without changing
anything. If an app can't be installed, the installer warns and carries on.
Removing a group from the file doesn't uninstall it.

Zoom comes from the AUR. Plain Arch needs its `multilib` repository for Steam, and
has no `proton-cachyos-slr` in its own repositories. The `printing` group also
starts `cups` and `avahi-daemon`; to keep one off, mask it. The lists are in
`profiles/apps/`.

## Multiple GitHub Accounts

Repositories are routed to a GitHub identity by **remote owner**, not by
per-repo configuration you have to remember to set. `core/git/identity-owners`
is a tracked, non-secret map of `owner slug`. The tracked map ships with only
the primary account; a machine with a second account adds it there — or, to
keep the pairing off the public record, in the gitignored
`identity-owners.local` (see [Per-machine identity roles](#per-machine-identity-roles)):

```
gambtho default
alt     alt
```

The `default` slug means "use the stock `~/.config/gh` and `~/.gitconfig.local`
— nothing extra to provision." Any other slug (`alt`) requires two
machine-local files that this map alone does not create:
`~/.gitconfig.<slug>` and a `~/.gh-<slug>` config directory. That split is
deliberate: the map says which owners this machine *knows about*, independent
of whether they are actually set up, so tooling can tell "unmapped and
unrelated" apart from "known identity but not provisioned."

**How routing works.** `make relink` generates one
`includeIf "hasconfig:remote.*.url:..."` block per non-default owner in the
**active** map into the gitignored `~/.gitconfig.identity-routes`, which
`core/git/gitconfig.symlink` includes. Generated rather than tracked because the
map is per-machine: a hardcoded owner would name the wrong account on a machine
that flips the roles, leaving the other identity silently unrouted. Re-run
`make -C "${DOTFILES:-$HOME/.dotfiles}" relink` after changing the map. Each block
pulls in `~/.gitconfig.<slug>` only for repositories with a matching remote. That
include path is gitignored and machine-local — the tracked template lives at
`core/git/gitconfig.secondary.symlink.example`, which is slug-agnostic.
`make bootstrap` renders it per non-`default` slug into
`core/git/gitconfig.<slug>.symlink` (relinked to `~/.gitconfig.<slug>`); to do
it by hand, copy the template, replace `IDENTITY_SLUG` with the slug, and fill
in the real name, email, and absolute signing-key path.

`bin/gh` is a PATH shim (installed ahead of the real `gh`, see the symlink
table below) that resolves `-R`/`--repo` first, then `GH_REPO`, and otherwise
the current repository's remote owner, then exports `GH_CONFIG_DIR` before
exec'ing the real binary — so `gh` behaves correctly outside a checkout and
from scripts, editors, and AI tool shells, not just interactive zsh. It
refuses to run rather than guess when the current repository is the source of
routing and has remotes under two different mapped owners.
`gh auth setup-git` writes to `~/.gitconfig.local` unless `GIT_CONFIG_GLOBAL` is already set; `auth login` is not redirected because its helper reads influence credential-store selection. Login leaves Git's config alone when it finds gh's own helper, which the tracked config sets; if it changes a tracked global config anyway, the shim says so and how to undo it without losing earlier edits. Only the shim does this: a shell without `~/.dotfiles/bin` first on PATH (such as a plain `ssh host 'gh ...'`) runs the real `gh`, which writes through `~/.gitconfig` into the tracked file.

`GH_CONFIG_DIR` also partitions **non-repo** `gh` state, not just
credentials: inside a secondary-identity repository, `gh extension list` and
similar commands see that identity's config dir. `gh` extensions installed
under the default identity are not visible there and must be installed again
per identity.

`bin/git-identity` is the diagnostic: run it inside a repository to see which
owner/identity applies and whether it's usable (provisioned, token valid,
transport supported). It's the fastest way to check "why is this behaving
oddly". When an identity is mapped but not provisioned, it — like `bin/gh` and
the pre-push guard — prints the commands that finish provisioning rather than
just naming the gap: `make -C <dotfiles-root> relink` when the identity file is
authored but not yet linked into `$HOME`, `make -C <dotfiles-root> bootstrap`
when it hasn't been authored at all, and
`GH_CONFIG_DIR=$HOME/.gh-<slug> gh auth login --web --scopes repo,workflow,read:public_key` for a missing
`gh` config dir (swap `read:public_key` for this machine's own scope; see
[Signing in on more than one machine](#signing-in-on-more-than-one-machine)).
The emitted dotfiles root is resolved and shell-escaped, so the
repair works from an unrelated repository with spaces in the dotfiles path.
Use `make -C "${DOTFILES:-$HOME/.dotfiles}" bootstrap` when provisioning manually
from outside the checkout.

`NOT ROUTED` — the identity is provisioned but git resolves a different
`user.email` or `user.signingKey` — has two causes with opposite repairs, and
the diagnostic names whichever applies: a missing conditional include (fixed by
`make -C "${DOTFILES:-$HOME/.dotfiles}" relink`), or a `local`/`worktree`-scope
value set in the repository itself, which outranks every include and is fixed
by `git config --local --unset
user.email`. The pre-push guard names the same cause when it blocks.

A global `pre-push` hook (`core/git/git-hooks.symlink/pre-push`) double-checks
before every push: if the destination owner resolves to a provisioned
identity, it blocks the push when the effective `user.email` or
`user.signingKey` doesn't match what that identity expects. This is the last
line of defense against pushing under the wrong account even if `bin/gh` was
bypassed or the repo's local config drifted.

**Unsupported and detected, not silently mishandled:**
- **SSH remotes** for a routed identity. Git never invokes a credential
  helper over SSH, and `user.signingKey` doesn't select an SSH auth key, so
  SSH remotes bypass this whole mechanism. `bin/git-identity` reports
  `UNSUPPORTED` and tells you to re-point the remote at its `https://` URL.
- **Mixed-owner repositories** (remotes under two different mapped owners,
  e.g. a fork with `origin` under one owner and `upstream` under another).
  `hasconfig` matches any configured remote, not the push target, so this
  can't be routed unambiguously. `bin/gh` refuses to run in either direction.
  The pre-push guard is narrower: it only blocks pushing to the *default*
  owner from a repo whose effective identity resolves to the secondary (the
  fork case) -- pushing to the secondary owner is allowed, since routing
  correctly resolved to that identity. Use an explicit `GH_CONFIG_DIR` (and
  `GH_REPO` if needed) instead.
- **Owner casing.** GitHub owner names are case-insensitive, but git's own
  `includeIf hasconfig:` matching is not, so a differently-cased clone (e.g.
  `Alt/repo`) won't pick up the include -- the repo's effective identity
  stays the default. `bin/gh` and the pre-push guard still fold case when
  resolving the destination owner, so they recognise the mismatch and refuse
  rather than silently pushing under the wrong account.

**Manual provisioning steps** (also driven interactively by `make bootstrap`'s
secondary-identity prompt, which fills in the template but does not run
either of these for you):

1. Authenticate `gh` into the identity's own config directory, with the
   scopes this design's credential helper needs, plus this machine's own
   read-only scope (see
   [Signing in on more than one machine](#signing-in-on-more-than-one-machine)):
   ```bash
   GH_CONFIG_DIR=$HOME/.gh-alt gh auth login --web --scopes repo,workflow,read:public_key
   ```
2. Generate an SSH key registered on the second GitHub account **as a signing
   key** (Settings → SSH and GPG keys → New SSH key → key type "Signing Key"),
   then add it to `~/.ssh/allowed_signers` so local `git log --show-signature`
   and `git verify-commit` can verify it:
   ```bash
   ssh-keygen -t ed25519 -C "you@example.com" -f ~/.ssh/id_ed25519_alt
   echo "you@example.com $(cat ~/.ssh/id_ed25519_alt.pub)" >> ~/.ssh/allowed_signers
   ```
   Point `signingKey` in `~/.gitconfig.alt` at the **absolute path** to the
   `.pub` file — git does not expand `~` for this setting on every platform.

### Per-machine identity roles

`core/git/identity-owners` records *roles* — which account is this machine's
ambient default, and which need their own routed identity. Roles differ between
machines: an account that is secondary on one may be the ambient default on
another. Four sources are consulted, highest precedence first, and the first one
that exists **replaces** the others outright (they are never merged):

| Source | Scope |
| --- | --- |
| `$IDENTITY_MAP_FILE` | explicit override, for tests and one-offs |
| `core/git/identity-owners.local` | this machine only (gitignored) |
| `core/git/identity-owners.<profile>` | machines sharing that `~/.dotfiles-profile` |
| `core/git/identity-owners` | the shared default |

Replace rather than merge is deliberate: merging would let a machine silently
inherit another machine's roles, which is the failure this design exists to
prevent. List every owner the machine should know — one you leave out becomes
unmapped, so nothing routes it and nothing blocks it.

`make bootstrap` offers to write the local map, or copy
`identity-owners.local.example` by hand. It then offers to provision each
non-`default` slug the map names, rendering
`gitconfig.secondary.symlink.example` into `core/git/gitconfig.<slug>.symlink`
(gitignored) and pointing you at
`GH_CONFIG_DIR=$HOME/.gh-<slug> gh auth login --web --scopes repo,workflow,read:public_key`.
Which account is secondary differs per machine, so the prompts follow the map
rather than a fixed account name. `bin/git-identity` prints the map
actually in effect, which is the first thing to check when routing surprises you
on a particular machine.

Provisioning is two independent halves, and an identity is only usable with
both: the git include (`core/git/gitconfig.<slug>.symlink`, authored by
`make bootstrap` and linked into `$HOME` by its symlink step — `make relink`
re-links it on its own) and the `gh` config dir (`$HOME/.gh-<slug>`, created
only by that `gh auth login`). Bootstrap authoring the file does not link it,
so a run interrupted between those two steps leaves an identity that exists in
the repo but not in `$HOME`.

### Signing in on more than one machine

GitHub keeps only a few GitHub CLI tokens for each account and set of scopes.
When you sign in again, it can revoke an idle token with the same scopes, so
signing in on one machine can sign another machine out.

Give each machine one extra read-only scope that no other machine uses, and pass
it to every `gh auth login` on that machine. For example, on one machine:

```bash
gh auth login --hostname github.com --web --scopes read:public_key
```

Other read-only scopes for other machines: `read:gpg_key`,
`read:ssh_signing_key`, `read:project`. Where a command already passes
`--scopes repo,workflow`, add the extra scope to that list. `gh auth status`
lists a token's scopes, so you can see which one a machine already uses.
Use the browser (`--web`): a pasted token keeps its own scopes. If you let `gh`
upload an SSH key, it adds `admin:public_key`, which covers `read:public_key`, so
pick a different extra scope on that machine.

Sign in one machine at a time, and run `gh auth status` on it, with the same
`GH_CONFIG_DIR` you signed in with, before you move to the next. Don't run `gh auth logout` first.

## Linux credential keyring

GitHub CLI normally uses the system credential store. If that store is unavailable
or locked, `gh auth login` can fall back to saving its token in a plaintext file.
On APT-based Linux, provisioning installs GNOME Keyring and system-Python D-Bus
bindings in a separate `--no-install-recommends` APT call. This does not add the recommended PAM
integration or change recommendation policy for other packages. Existing PAM
configuration is left alone. GNOME Keyring still requires some GTK libraries;
a graphical display, Seahorse, and a desktop session are not required by these
commands. macOS continues to use its native Keychain.

On Arch, the `gnome-keyring` package can take over from KWallet, so sign-ins saved
in KWallet look missing. It has two ways in: a user socket that is on by default, and
a D-Bus file that starts it for the first program to ask for a password. With lingering
on, that program can be a service running before you log in. On Plasma, while KWallet is
handling passwords, `dot-install` masks the socket and its service and adds
`~/.local/share/dbus-1/services/org.freedesktop.secrets.service`, which makes such an
early request fail instead. A different file already there is left alone. Services that
need a password from KWallet still have to wait until you log in.

If GNOME Keyring is already in charge and its socket isn't masked, the installer changes
nothing, since GNOME Keyring may hold passwords you need. To switch to KWallet, mask it,
rerun `dot-install`, then restart the computer. Logging out isn't enough when lingering
is on:

```bash
systemctl --user mask gnome-keyring-daemon.socket gnome-keyring-daemon.service
```

Passwords saved in GNOME Keyring stay there; they don't move to KWallet.

The D-Bus file applies to every desktop you sign in to. To use GNOME Keyring instead,
including after moving to GNOME, undo both and restart the computer. If you set
`XDG_DATA_HOME`, the file is in that folder instead of `~/.local/share`:

```bash
rm ~/.local/share/dbus-1/services/org.freedesktop.secrets.service
systemctl --user unmask gnome-keyring-daemon.socket gnome-keyring-daemon.service
```

From the dotfiles checkout, explicitly unlock an **existing Login keyring**:

```bash
make keyring-check
make keyring-unlock
make keyring-check
```

`keyring-check` does not activate a provider or read stored passwords. It exits
zero when the login keyring is unlocked, or nonzero with a diagnostic when it is
locked, absent, inactive, unsupported, or the session bus is unavailable.
`keyring-unlock` may request native D-Bus activation; it never starts another
keyring daemon itself. It skips the password prompt if already unlocked, otherwise
reads a hidden password from your controlling terminal. It refuses noninteractive
or unhidden input. No password is saved in files, shell history, arguments, or
environment variables. Passwords do remain in process memory while used.

The unlock is shared by clients on the **same user session bus**, including other
terminals and background tools. On Linux, an interactive foreground fish or zsh terminal
prompts with hidden input **only while the existing Login keyring is locked**,
before the first prompt. Already-unlocked terminals stay silent, and KDE sessions
never prompt because KWallet unlocks at login.
Inspection/native activation has a two-second overall limit; entering the password
has no time limit, followed by a ten-second unlock limit. No password is saved
unless you opt in to the TPM or WSL boot unlock below. macOS Keychain is unchanged.

Ctrl-C or Ctrl-Z cancels the one password attempt without stopping shell
initialization. A later terminal may offer another attempt. Simultaneous terminals
never compete for password input: only one prompts and others continue silently.
If you do not see a prompt (another, possibly unseen terminal may hold it), run
`make keyring-unlock` explicitly in your terminal. Missing dependencies, an absent
keyring/bus, an unsupported provider, or unsafe/missing private runtime storage
silently skip automatic prompting; `make keyring-check` provides diagnostics.

Set `DOTFILES_KEYRING_PROMPT=0` **before creating a shell** to disable automatic
password input. Automation that creates interactive terminals must set it before
starting the shell; terminal checks cannot reliably identify every agent.
Noninteractive shells, `zsh -ic` command shells, non-terminal input/output, CI, and
shells with `GH_PROMPT_DISABLED` set do not prompt.

The `gh` identity wrapper never prompts for a keyring password. On Linux it uses a
bounded, nonactivating check for likely keyring-dependent calls and exits **6** with
an explicit unlock command when the GNOME keyring is locked, inactive or unavailable.
All existing identity routing (including explicit `GH_CONFIG_DIR`) still applies.
Help/version/completion and supported local config/alias operations pass through.
To prevent plaintext fallback, `gh auth login` requires an unlocked keyring even
when a token override or plaintext credential already exists. Other Secret Service
providers are left to native `gh`; this helper does not switch them.

This guard is deliberately conservative, not a replacement credential resolver:
ordinary calls with any supported token environment variable or an `oauth_token`
key in the effective `hosts.yml` delegate to native `gh`, as do unconfigured clients.
A token for another host or plaintext for another account can therefore suppress
the hint in mixed setups; native `gh` behavior, including possible waits, remains.
No tokens are migrated or printed. The preflight preserves stdin and writes refusal
messages only to stderr, including for Git credential requests. Git itself may
then try its own username/password prompt; use `GIT_TERMINAL_PROMPT=0` in automation
when that fallback must be disabled. Credential `store`/`erase` remain native no-ops.

WSL requires systemd and a working user session bus; installing dependencies alone
does not establish a bus in an already-running shell. The helper uses
`/usr/bin/python3` because APT's Gio bindings are not necessarily available to a
mise-managed Python. Main-checkout shell, wrapper and skill resources are linked
live: stop Pi before integrating this change there; do not deploy from a worktree.

On Azure Linux 3, the default repositories do not provide GNOME Keyring.
`keyring-init` and `keyring-unlock` cannot install a provider. If you already
manage GNOME Keyring, system-Python Gio bindings, and a user D-Bus session
separately, run `make keyring-check` before signing in with the wrapper. Otherwise
use a host with the secure credential store configured for interactive sign-in.

On a fresh Linux host with those dependencies and a working user session bus,
create the missing GNOME login keyring in a foreground human terminal:

```bash
make keyring-init
```

Type a nonempty new keyring password twice at the hidden prompts. Initialization
leaves the login keyring unlocked and sets it as the default collection. It refuses
an existing login keyring without changing it, nonterminal input, an unusable bus,
and other Secret Service providers. Passwords cannot be supplied as arguments or
environment variables. A mismatch or cancellation at either password prompt aborts
without creating a keyring. A failure or interruption once creation is requested
may leave a keyring behind; run `make keyring-check` and inspect the reported state
before further action. Initialization never retries, resets or deletes partial state.

`keyring-check` and `keyring-unlock` still never create a missing keyring. No command
resets passwords, replaces or deletes keyrings, switches providers, or migrates
tokens. Creation and headless unlock use GNOME-specific internal APIs; an incompatible
provider/version produces an error, with no fallback to `gnome-keyring-daemon --unlock`.

After unlocking, reauthenticate interactively for each GitHub identity that was
using plaintext storage, from a repository routed to that identity (or with its
explicit `GH_CONFIG_DIR`). Keep this machine's own extra scope (see
[Signing in on more than one machine](#signing-in-on-more-than-one-machine)),
sign in one machine at a time, and don't log out first:

```bash
gh auth login --hostname github.com --web --scopes read:public_key
gh auth status --hostname github.com
```

For a routed identity, use `--scopes repo,workflow,read:public_key`.

Confirm that status reports `(keyring)`. Do not use `--insecure-storage` or
`--show-token`. Existing plaintext credentials are not automatically migrated by
the dotfiles installer.

For an opt-in real-provider smoke test, after installing the Linux dependencies:

```bash
/usr/bin/python3 tests/keyring_smoke.py
```

It uses a disposable keyring, an isolated session bus without service activation,
and temporary HOME/XDG paths. Ordinary Python tests use fakes and need neither
GI nor a running keyring. No test uses your production keyring or restarts services.

### Unattended unlock at boot (TPM)

On a Linux machine with a TPM (`/dev/tpmrm0`), such as the coordinator VM, the
login keyring can unlock itself at every boot, so `gh` and `git push` work after
an unattended restart. From the main checkout, once, after the login keyring exists:

```bash
make keyring-seal
sudo reboot
# after the restart, without unlocking anything:
make keyring-check
gh api user --jq .login
```

`keyring-seal` refuses without a TPM or an existing login keyring. It reads the
keyring password from a hidden prompt and, with sudo, seals it to this machine's
TPM with `systemd-creds encrypt --with-key=tpm2 --tpm2-pcrs=` into
`/etc/credstore.encrypted/dotfiles-keyring`. No PCRs are bound, so Secure Boot
database updates do not break it. It then installs and enables the system unit
`dotfiles-keyring-unlock.service`, with this checkout's absolute path, and runs it
once. At boot, systemd decrypts the password into that service's private credential
directory and `libexec/keyring boot-unlock`, running as you, unlocks the existing
login keyring with the same checks as `keyring-unlock`. It reads the password only
from there, never from arguments or the environment, retries briefly while the
Secret Service starts, and never creates a keyring. On failure it logs one line,
the keyring stays locked and `make keyring-unlock` works as before; the `gh`
refusal then also names `systemctl status dotfiles-keyring-unlock`. Re-run
`make keyring-seal` after changing the keyring password or rebuilding the machine.

What this protects against: a raw copy of the disk, or the disk attached to another
machine, gets the sealed file and the encrypted keyring but no TPM to open them.
What it does not stop: root, a cloud run-command, or any shell as you. That shell
can read the token from the unlocked keyring, as it can today after a manual unlock,
and can also recover the keyring password while the unlock runs. A cloud restore that
carries the virtual TPM state may unseal it; that takes rights over the VM.

To undo it:

```bash
sudo systemctl disable dotfiles-keyring-unlock.service
sudo rm /etc/systemd/system/dotfiles-keyring-unlock.service /etc/credstore.encrypted/dotfiles-keyring
sudo systemctl daemon-reload
```

### Unattended unlock on WSL (Windows DPAPI)

WSL has no TPM of its own, but Windows does. On WSL, Windows can keep a copy of the
keyring password protected by DPAPI under your Windows user, and the login keyring
unlocks itself each time the WSL distribution starts. This does not start WSL. Where
a Windows logon task already starts WSL (with systemd and linger enabled), signing in
to Windows is the only step after a restart. From the main checkout, once, after the
login keyring exists:

```bash
make keyring-seal-windows
# then restart Windows (or run `wsl --shutdown` from Windows), sign in, and in a
# new WSL shell, without unlocking anything:
make keyring-check
gh api user --jq .login
```

`keyring-seal-windows` refuses outside WSL, without
`/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe`, or without an
existing login keyring. It reads the keyring password from a hidden prompt and
passes it on stdin, never in arguments or the environment, to `powershell.exe`,
which encrypts it with `ConvertTo-SecureString | ConvertFrom-SecureString` into
`%LOCALAPPDATA%\dotfiles\keyring.dpapi`. It then installs and enables the user unit
`~/.config/systemd/user/dotfiles-keyring-unlock.service`, with this checkout's
absolute path, and runs it once. No sudo is needed. When WSL starts, the unit runs
`libexec/keyring boot-unlock`, which, only when run as that unit, asks
`powershell.exe` to decrypt the copy and reads the password from its output. It
retries for about a minute while Windows interop and your Windows profile come up,
then unlocks the existing login keyring with the same checks as the TPM path: one
attempt, never a new keyring. On failure it logs one line, the keyring stays
locked, `make keyring-unlock` works as before and the `gh` refusal also names
`systemctl --user status dotfiles-keyring-unlock`. Re-run `make keyring-seal-windows`
after changing the keyring password or your Windows profile is reset. There is one
copy per Windows user, so this suits one WSL distribution that uses the dotfiles
keyring; sealing from a second distribution replaces the first one's copy.

What this protects against: a copy of the WSL disk alone gets nothing, because the
password copy lives in the Windows profile. A copy of the whole Windows disk cannot
decrypt it without your Windows sign-in (or a domain DPAPI recovery key, where one
exists). What it does not stop: any process running as you, in WSL or Windows, can
ask Windows to decrypt the copy and so recover the keyring password, as well as read
the token from the unlocked keyring as it can today.

To undo it:

```bash
systemctl --user disable --now dotfiles-keyring-unlock.service
rm ~/.config/systemd/user/dotfiles-keyring-unlock.service
systemctl --user daemon-reload
/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe -NoProfile -Command \
  'Remove-Item "$env:LOCALAPPDATA\dotfiles\keyring.dpapi"'
```

## Routine Updates

```bash
bin/dot-update    # pull main, then update packages, runtimes and AI tools; restore Neovim plugins to the tracked lockfile
make check        # run syntax, lint, tests, and AI config validation
```

`bin/dot-update` fast-forwards the checkout first. It stops if the checkout isn't
on `main` or has tracked changes other than unstaged edits to the two login
profiles. It then runs the pulled `bin/dot-install`, which runs
`nvim --headless "+Lazy! restore" +qa` to restore plugins from `config/nvim/lazy-lock.json`.
It never advances the lockfile itself.

Put machine-specific login settings in `~/.zprofile.local` for zsh or
`~/.bash_profile.local` for Bash. The managed profiles source these files if
present. The local files aren't tracked.

Apps such as Docker Desktop may append PATH lines to `~/.zprofile` or
`~/.bash_profile`. Those paths are symlinks to tracked files. If `dot-update`
warns about either file, run `git diff HEAD -- core/shell/` from the checkout.
Move only your local lines into the corresponding `.local` file, then restore
the tracked file after checking that you've saved what you need. An update can proceed without moving
the lines if Git can keep the edits in place. If Git refuses the pull because
upstream also changed the profile, move the lines and rerun `bin/dot-update`.

Run `make check` before pushing changes. Installer tests use temporary home
directories and stubbed commands, so they verify behavior without changing the
developer machine. Bats and Python suites run in parallel, one job per CPU
(Bats needs GNU `parallel`); `make check JOBS=1` runs them one at a time.

## Migrating an Existing Installation

Private tooling has moved one-for-one from `bin/` to `libexec/`, including
`bootstrap`, `relink`, `versions`, `list-check-files`, all `validate-*` tools,
their TypeScript modules, `common.sh`, `log-helper`, and `lib/`. Old paths such
as `bin/bootstrap` and `bin/relink` are removed with no wrappers, symlinks, or
copies left behind. Update external scripts to explicit `libexec/` paths;
use `make bootstrap`, `make relink`, `make pins`, `make pins-check`,
`make pins-update`, and `make validate` for routine operation from the checkout.
Do not add `libexec/` to PATH. Refresh cached command paths with `rehash` (zsh),
`hash -r` (Bash), or restart the shell after pulling this migration.

An existing checkout may retain ignored `bin/__pycache__/` bytecode from earlier
Python validation; Git does not remove it when pulling the migration. If the
exact public-inventory check reports that directory, inspect its contents and
move the directory intact to a new, unused backup location outside `bin/` before
rerunning `make check`. Do not delete unfamiliar files or overwrite an existing
backup; no automatic cache cleanup is performed.

The full installer is now `bin/dot-install` (or `make install`). Update external
scripts that called `bin/install`. There is deliberately no compatibility wrapper
or symlink at the old path: it shadowed the system file-install utility for every
process inheriting the dotfiles PATH. After pulling the rename, clear cached
command paths with `rehash` in zsh or `hash -r` in Bash, or start a fresh shell.
`dot-install` accepts no provisioning arguments; `--help`/`-h` displays usage,
and any other arguments fail before provisioning starts. `dot-update` forwards
the same arguments and exit status after it pulls.

After pulling this modernization, verify the repository, refresh symlinks, and
run the installer:

```bash
git pull
make check
make relink
bin/dot-install
exec zsh
```

`make relink` removes dead symlinks and recreates links from the current layout.
Remote installer scripts remain disabled by default. After reviewing their
sources, explicitly opt in when a missing tool requires one:

```bash
ALLOW_REMOTE_INSTALLERS=1 bin/dot-install
```

## Neovim

Neovim config lives in `config/nvim/init.lua` (based on [kickstart.nvim](https://github.com/nvim-lua/kickstart.nvim)),
symlinked to `~/.config/nvim`. Plugins are bootstrapped via lazy.nvim on first launch.

Routine updates (`bin/dot-install`, `bin/dot-update`) only restore plugins to the
versions recorded in `config/nvim/lazy-lock.json`; they never advance that
lockfile. To intentionally update Neovim plugins, open Neovim and run
`:Lazy update` (or `:Lazy sync`) manually, review the resulting diff to
`config/nvim/lazy-lock.json`, and commit it once you're satisfied with the
change.

## Terminal Theme (WSL)

On WSL, `bin/dot-install` applies the Tokyo Night color scheme to Windows Terminal
(`platforms/windows/wt-color-scheme.sh`), so the terminal matches Neovim's
`tokyonight-night`. Windows Terminal ships no Tokyo Night
built-in and otherwise falls back to Campbell.

The scheme becomes the default for every profile. Profiles that set their own
`colorScheme` keep it, and the script names them when it finishes. It is
idempotent — re-runs exit early once applied — and it backs up `settings.json`
before rewriting it. A `settings.json` containing comments is refused rather
than mangled, since `jq` cannot round-trip JSONC.

Run it by hand with `--dry-run` to preview the diff, or `--check` to test
whether it has been applied:

```bash
platforms/windows/wt-color-scheme.sh --check
```

Discovery considers only users under `/mnt/c/Users` who have a Windows Terminal
`settings.json`, so service-account directories are skipped. If several users
have one, discovery is ambiguous. Pick one with `--win-user NAME`, or set
`WT_WINDOWS_USER` in `~/.localrc` (sourced by `core/shell/load-custom.zsh`) so
the install phase resolves it unattended:

```bash
echo 'export WT_WINDOWS_USER=yourname' >> ~/.localrc
```

If you run `dot-install` from fish, put `set -gx WT_WINDOWS_USER yourname` in
`~/.config/fish/local.fish` instead. Without either, the install phase warns and is skipped rather than prompting.

## Terminals on an Arch desktop

On the personal and work profiles, `dot-install` installs three things:

- **Ghostty**, the default terminal in Plasma. Ctrl+Alt+T opens it after you next
  sign in. This is set once, so a terminal you pick later in System Settings
  stays. Konsole stays installed for Dolphin's terminal panel. Settings shared by
  every machine are in `config/ghostty/config`; put local ones in
  `~/.config/ghostty/local`.
- **Rex**, as a server for your login session. It starts when something connects
  and ends, with its sessions, when you sign out, unless lingering is on for your
  account (`loginctl show-user "$USER" -p Linger`).
- **[Rex Rune](https://github.com/shuv1337/rex-rune)**, an unofficial Linux client
  for Rex, installed in `~/.local/bin` with a launcher. Closing it leaves your
  sessions running.

Rex and Rex Rune are pinned in `config/versions.env`. After an update replaces
Rex, run `make rex-restart` once its sessions are closed. A Rex Rune installed
with pacman is left alone.

## Rex on Windows (WSL)

If Tailscale runs only in WSL, `make rex-forward` lets Rex and NoMachine on
Windows reach your tailnet hosts through localhost ports. It is opt-in; see
[tools/wsl-rex-forward](tools/wsl-rex-forward/README.md).

## Runtime Manager

All language runtimes are managed by [mise](https://mise.jdx.dev/). Versions are defined
in `config/mise/config.toml` (linked to `~/.config/mise/config.toml`).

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

## Dependency Pins

Run `make pins` to list every managed version and Git ref. Run `make pins-check`
to query upstreams without changing files, including the Neovim and tree-sitter
CLI and Rex artifact pins. Neovim and
tree-sitter also have mise pins; review both copies together when updating them.
Run `make pins-update` to select mise upgrades interactively, refresh Git refs,
run the full test suite, and display the resulting version diff for review.
Run `make pins-advisories` to check exact repository-owned versions against
[OSV](https://osv.dev/). The `pinned advisories` workflow runs this scan weekly
and by manual dispatch; it keeps one issue in step with the open advisories,
closing it when none are left, and fails only when it finds one the issue didn't list. A separate job opens, updates, or closes one **Agent CLI pins behind** issue based on stable releases published at least seven days ago. Preview it locally with `bash libexec/versions check-agent-clis`. Neither job opens PRs; they use only the Actions `GITHUB_TOKEN`.
Checksum-reviewed artifacts such as Rex still require a manual
version/digest update. On a Linux lane worker, `dot-update` replaces the pinned
Rex binary but never restarts the running server.
From a Rex terminal, run `BROWSER=rex-open az login --tenant <id>` to open the Azure sign-in page on the Rex client.
Once the `lanes` and `coordinators` sessions are idle, run `make rex-restart`; use `FORCE=1` only for
an explicitly approved interruption. The target verifies the server version, and
the tailnet listener where the service has one, before returning.
The Kubernetes channel is operator-selected: `pins-update` reports Kubernetes channel drift against
upstream but never rewrites `KUBERNETES_CHANNEL` itself — choose and edit a
compatible minor in `config/versions.env` by hand.

## Key Symlinks

| `$HOME` symlink | Source |
|---|---|
| `~/.config/fish/config.fish` | `core/fish/config.fish` |
| `~/.zshrc` | `core/shell/zshrc.symlink` |
| `~/.gitconfig` | `core/git/gitconfig.symlink` |
| `~/.gitconfig.local` | `core/git/gitconfig.local.symlink` (machine-local, gitignored) |
| `~/.gitconfig.<slug>` | `core/git/gitconfig.<slug>.symlink` (machine-local, gitignored — see [Multiple GitHub Accounts](#multiple-github-accounts)) |
| `~/.bash_profile` | `core/shell/bash_profile.symlink` |
| `~/.config/mise/config.toml` | `config/mise/config.toml` |
| `~/.config/ghostty` | `config/ghostty/` |
| `~/.config/nvim` | `config/nvim/` |

## Microsoft Intune on Arch and CachyOS

On Arch and CachyOS, the `work` profile installs the Intune Portal, the Microsoft
identity broker and Edge from the AUR, and starts the Intune socket and timer. No
other platform or profile is affected, and Arch inside WSL is skipped. Other
Arch-based systems count as Arch, as they do throughout these dotfiles. Without
`paru` or `yay`, and no repository to get `paru` from, it names the package it
skipped and leaves out the rest of the Intune setup; packages it had already
installed stay.

**Get your organization's approval first.** Microsoft doesn't support Intune on
Arch. The community `intune-portal-bin` package makes the Intune services read a
bundled `os-release` file, so they identify the machine as Ubuntu 24.04. That
applies only to those services: `/etc/os-release` and the rest of the system are
unchanged. On CachyOS the package's override misses `/etc/os-release`, so
background check-ins fail with an HTTP 400 error. The normal install adds no
override of its own; the [opt-in setup below](#stricter-intune-policies) covers
those check-ins and the Portal. Ask that the approval covers this, because Intune
then lists the machine as Ubuntu 24.04.

Signing in is never automated. After installing:

1. Restart the machine. The installer never does it for you.
2. Open Microsoft Intune Portal, sign in, and enroll the device.
3. Confirm the device shows as compliant and that work resources open.

`make intune-check` reports whether the services and a Secret Service provider
are running, and whether the last background check-in since you logged in failed.
On KDE that provider is KWallet (`ksecretd`); the installer
[keeps GNOME Keyring from replacing it](#linux-credential-keyring). Intune stores its registration in
`~/.config/intune/registration.toml`, linked from `~/.local/state/intune/`; the
link points at a missing file until you enroll.

To stop using Intune, unenroll the device first, then turn the services off:

```bash
systemctl --user disable --now intune-agent.timer
sudo systemctl disable --now intune-daemon.socket
```

`dot-install` turns them back on while the machine has the `work` profile.
Nothing removes the packages or your registration for you.

### Stricter Intune policies

Some organizations also require a security key, password rules or Microsoft
Defender. That setup is opt-in, never part of `dot-install`, and runs only on an
Arch machine with the `work` profile. Use it only on a device your organization
has approved:

```bash
make microsoft-corporate
```

It changes these things, and is safe to run again:

- **Identity broker:** builds 3.0.4, because the AUR's 3.0.2 can't use security
  keys. Any newer version you have is kept.
- **Intune launcher:** starts the Portal with the same bundled `os-release` file
  the services use. Without it, enrollment on CachyOS fails with an HTTP 400 error.
- **Background check-ins:** a systemd drop-in,
  `~/.config/systemd/user/intune-agent.service.d/os-release.conf`, gives the
  hourly check-in that file too. If you have your own drop-in there, it's kept.
- **Password rules:** new passwords need 12 characters with a digit, a lowercase
  letter, an uppercase letter and a symbol. Your current password isn't changed,
  and accounts managed by `systemd-homed` keep their own rules.
  The rules go in `/etc/pam.d/common-password`, which Intune reads, and
  `system-auth` includes it. If any of these files isn't what it expects, it changes none
  of them. Each file it changes is first copied to `<file>.dotfiles-backup-<time>`.
- **KWallet:** the broker saves its sign-in in the wallet that goes by the name
  `login`. That name is given to your default wallet, which KDE unlocks when you
  sign in if both use the same password. Don't create a separate wallet called
  `login`: KDE would ask for its passphrase each time you sign in, and `gh` would
  look there for its token. If you already have one, it's kept and used.
- **Defender:** installs `mdatp-bin` from the AUR and starts it. Microsoft doesn't
  support it on Arch.

These steps stay yours:

1. Open Microsoft Intune, sign in with your security key and enroll.
2. Download your organization's Defender onboarding package and run its script
   with `sudo python3`. Never commit it.

`make microsoft-corporate-check` then reports every part without changing
anything. If it says the broker's wallet is locked, unlock it in KWalletManager so
Intune can check in.

If a background check-in failed, start one now instead of waiting for the next:

```bash
systemctl --user start intune-agent.service
```

To undo the background check-in change, delete the drop-in and reload. The first
command keeps the file if it differs from the one the installer adds. An identical
one you made yourself is deleted too, and `make microsoft-corporate` puts it back.
If you set `XDG_CONFIG_HOME`, use that folder in place of `~/.config`:

```bash
cmp ~/.dotfiles/tools/microsoft-corporate/intune-agent-os-release.conf ~/.config/systemd/user/intune-agent.service.d/os-release.conf && rm ~/.config/systemd/user/intune-agent.service.d/os-release.conf
systemctl --user daemon-reload
```

To undo the password rules, keep a root shell open until changing a password works
again. First list the backups. The installer makes one of each file before changing
it, and all from one run end in the same time:

```bash
ls /etc/pam.d/system-auth.dotfiles-backup-* /etc/security/pwquality.conf.dotfiles-backup-*
```

Restore only the files listed for that run. One that isn't listed wasn't changed, so
skip its command. If you know a backup was deleted, stop there, because these steps
can't bring that file back:

```bash
sudo cp -p /etc/security/pwquality.conf.dotfiles-backup-<time> /etc/security/pwquality.conf
sudo cp -p /etc/pam.d/system-auth.dotfiles-backup-<time> /etc/pam.d/system-auth
```

Delete `/etc/pam.d/common-password` only if the installer printed
`Creating /etc/pam.d/common-password`. If you aren't sure, leave it. This command
keeps the file while `system-auth` still uses it, because deleting it then would
stop every password change:

```bash
sudo awk '/common-password/ { used = 1 } END { exit used }' /etc/pam.d/system-auth && sudo rm /etc/pam.d/common-password
```

## Reaping Merged Worktrees

`bin/git-worktree-gc` removes linked worktrees whose branch has already landed.
Because `bin` is on `PATH`, Git resolves it as a subcommand:

```bash
git worktree-gc                          # dry run: print the plan, change nothing
git worktree-gc --yes                    # remove the worktrees it listed
git worktree-gc --yes --delete-branches  # and delete their branches
```

Merge detection reads `git branch --merged` *and* `gh pr list --state merged`.
The second source is what makes it useful in a squash-merge repository, where
a shipped branch is never an ancestor of `main` and ancestry alone reports
almost everything as unmerged. Without `gh`, the script says so and falls back
to ancestry rather than reporting a clean sweep.

The main worktree, the one you are standing in, detached-HEAD worktrees, and
anything with uncommitted changes are never removed. Locked worktrees are
skipped unless `--include-locked`, which unlocks each before removing it.

## Azure CLI Sign-in from a Laptop

Use `az-remote-login` when Azure CLI runs on a remote box but your browser is on
your laptop. The remote box needs `az` and `python3`. The SSH path needs access
from your laptop to the box, either directly or through a middle host.

1. On the box, run `az-remote-login --tenant <tenant>`.
2. On the laptop, run the printed tunnel command in a separate terminal. Once
   the tunnel is up, open the printed URL and finish signing in. When the remote
   login completes, stop the tunnel with Ctrl+C.

In a Rex terminal, the command opens the page for you and prints a Rex tunnel
command when it finds a server address. The Rex tunnel needs `rex` on your
laptop and access to that server. Reload the page after starting the forward
if needed. Use `--ssh` to force the SSH path. If the default SSH
address isn't reachable from your laptop, supply `--ssh-target user@host` or
set `AZ_REMOTE_LOGIN_SSH_TARGET` on the remote box.

If only a middle host can SSH to the box, add `--via middle.example.net` or set
`AZ_REMOTE_LOGIN_VIA` on the remote box. The printed command runs SSH from your
laptop to the middle host, then runs a second SSH command there. Set
`--ssh-target` to the destination as seen from the middle host.

With `--use-device-code`, Azure CLI handles sign-in directly without a tunnel.

## Repository Hygiene

`bin/` is exported ahead of system directories, including for child processes.
Its exact public inventory is `az-remote-login`, `dot-install`, `dot-update`,
`gh`, `git-identity`, and `git-worktree-gc`.
`tests/repository_hygiene.bats` rejects extra files, directories, and dangling
symlinks. Public additions require an explicit inventory change and
justification; routine maintenance tooling and sourced libraries belong in
repository-owned `libexec/`, never on PATH.
`gh` is an intentional override for identity routing and must retain PATH
precedence. Common system command names are reserved, including non-executable
files and dangling symlinks at those names.
Do not restore `bin/install` or solve collisions by moving all of `bin/` later in
PATH. Shell-loading tests verify both system `install` and the `gh` override.

- Active configuration must not discover files under `archived/`.
- Machine-local files use a `.local` suffix and remain ignored.
- Generated backups and binaries larger than 5 MiB are not tracked.
- Historical artifacts belong in release storage or a dedicated archive repository.

## AI Coding Agent

This repository configures Pi and Antigravity, installs the shared skills package for Pi and Claude Code, and bootstraps the standalone GitHub Copilot CLI. Pi and Antigravity are managed coding-agent configurations; the standalone CLI does not share Pi's configuration or authentication:

```text
ai/
  agy/                    # Antigravity settings, hook and installer
  claude/install.sh       # pins Claude Code and its gambtho-skills plugin
  copilot/install.sh      # installs or upgrades the standalone Copilot CLI pin
  pi/                     # settings, global guidance, keybindings, extensions, installer
```

### Setup

```bash
make ai                  # converge Pi, Claude Code, Copilot CLI and managed packages
make ai-check            # dry-run without changing the machine
make skills-update       # git pull --ff-only, then make ai (stop Pi sessions first)
make skills-pin VERSION=v0.3.2  # move the skills pin for Pi and Claude Code (in a PR)
pi update --extensions   # independently update extension packages (stop Pi sessions first)
```

`make ai` and the full installer use the agent CLI pins in `config/versions.env`. Pi uses its official managed installer with locked dependencies and can migrate a user-local npm installation; Copilot CLI uses the checksummed upstream release archive. Installers upgrade older copies and report newer ones without downgrading them. The Antigravity pin is applied separately by `make lane-worker` to worker-managed copies. Pi's self-update is redirected to the dotfiles workflow, and Claude Code, Copilot CLI, and the worker-managed `agy` launcher disable background CLI updates. Bump the pins in dotfiles and rerun the relevant installer instead of running a vendor update command.

Authentication remains machine-local: start `pi`, run `/login`, and choose **GitHub Copilot**. Use `/model` to select any Copilot model enabled for the subscription and Ctrl+S to save the highlighted model as the default.

GPT-6 Astra now uses Pi's native Copilot transport. The installer retires only the obsolete Astra override with a private backup and migration receipt, preserving unrelated custom models and provider settings. Ordinary `make ai` delegates extension reconciliation to `pi update --extensions --no-approve`; packages may advance and cached files may be replaced. The permission evaluator is pinned to an exact release in `ai/pi/settings.json`: `pi update` leaves it alone, and `make ai` reinstalls the pin when the installed copy differs. Installed permission schema/evaluator checks precede policy publication. Stop Pi sessions before applying. See [AI setup documentation](ai/README.md) for mutable ownership, native updates, and configuration backups.

The installer keeps a real machine-local extensions directory and links the six authored extension files individually; `ai/pi/settings.json` loads the pinned skills package. The guard blocks Pi's direct file-write tools in primary checkouts; use a linked worktree, or place an intentional exception in `~/.pi/worktree-guard-allow`.

Review, planning, document-understanding, and lane-coordination prompts and skills come from [gambtho/gambtho-skills](https://github.com/gambtho/gambtho-skills), pinned to one release tag. Pi loads its skills and prompts; Claude Code loads its skills as the `gambtho-skills` plugin, installed by `ai/claude/install.sh` from `make ai` and the full installer. For a fresh Claude Code install, review `https://claude.ai/install.sh` and run `ALLOW_REMOTE_INSTALLERS=1 make ai`. Without consent it skips a machine that has never had Claude Code and reports a missing binary as an error on an already configured machine. On a worker, `make lane-worker` configures only the Claude skills plugin, not the host CLI. Once Claude Code shows the plugin at the pinned version, it removes `~/.claude/skills` links into `~/.dotfiles` and records their names in `~/.local/state/dotfiles/claude-legacy-links.txt`. See `AGENTS.md` for repository conventions.

Pi's always-loaded global working agreement is `ai/pi/AGENTS.md`; project instructions override it through repository `AGENTS.md` files.

For an older installation, see [removing retired Herdr artifacts](docs/guides/retired-herdr.md).

### Lanes worker box

A lanes worker needs only the skills plugin and the review CLIs, not a full install: `git clone https://github.com/gambtho/dotfiles ~/.dotfiles`, then `bash ~/.dotfiles/tools/lane-worker/install.sh --check` and `--apply`. See [tools/lane-worker](tools/lane-worker/README.md) for what it installs and the sign-in steps.

### Validation

```bash
make validate   # checks tracked Pi JSON baselines and repository symlinks
```

## Origins

This repository began as a fork of [holman/dotfiles](https://github.com/holman/dotfiles)
and has since been rebuilt around its own installer, test suite, and AI tooling.
The topic-directory layout and the `*.symlink` convention survive from Zach
Holman's original design, and his copyright notice is retained in
[LICENSE.md](LICENSE.md) alongside this repository's own.

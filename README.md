# dotfiles

Personal dotfiles for Linux, macOS and WSL, built around fish, Starship and mise, with a small zsh setup for servers and workers. They also configure the coding agents I use and the machines those agents run on.

## Quick start

```bash
git clone https://github.com/gambtho/dotfiles.git ~/.dotfiles
cd ~/.dotfiles
make bootstrap
```

If Make isn't installed yet, run `bash libexec/bootstrap` instead. `make bootstrap`:

1. Installs the system prerequisites, zsh and mise.
2. Creates your Git identity file, asking for your name and email.
3. Offers to set up more [GitHub accounts](docs/guides/github-accounts.md).
4. Asks for a [profile](#profiles).
5. Links the dotfiles and the `config/` folders.

Then open a new terminal and install packages, language runtimes and tools:

```bash
~/.dotfiles/bin/dot-install
```

Scripts from the internet never run without your consent. On a Mac without Homebrew,
bootstrap stops and names Homebrew's install script. Review it, then rerun with
`ALLOW_REMOTE_INSTALLERS=1 make bootstrap`. `dot-install` takes the same variable.

To bootstrap without questions, set your Git name and email in `~/.config/git/config`
first, then name a profile:

```bash
bash libexec/bootstrap --non-interactive --profile server
```

[Platform notes](docs/guides/platforms.md) covers what differs on macOS, Arch, Ubuntu,
Debian, WSL, Azure Linux and Windows. On WSL, turn on systemd first.

## Everyday commands

These are on your PATH:

| Command | What it does |
|---|---|
| `dot-update` | Pulls `main`, then runs `dot-install` |
| `dot-install` | Installs and updates everything for this machine's profile |
| `git worktree-gc` | Removes [worktrees whose branch has landed](docs/guides/maintenance.md#reaping-merged-worktrees); a dry run unless you add `--yes` |
| `git-identity` | Shows which [GitHub account](docs/guides/github-accounts.md) a repository uses, and why |
| `gh` | GitHub CLI, run as the account that owns the repository |
| `az-remote-login` | [Signs in to Azure](docs/guides/azure-login.md) on a remote machine, using your laptop's browser |

In the checkout, `make help` lists every target. The ones you'll use most:

| Command | What it does |
|---|---|
| `make relink` | Removes dead links and creates missing ones |
| `make ai` | Installs and configures the coding agents; stop Pi first |
| `make check` | Runs syntax checks, linters, tests and validation |
| `make pins-check` | Looks for newer versions of pinned tools |

See [Updating and maintaining](docs/guides/maintenance.md) for updates, version pins and
the rules this repository's tests enforce.

## Profiles

`~/.dotfiles-profile` holds one word. Bootstrap asks for it, and you can change it later:

```bash
echo work > ~/.dotfiles-profile
```

| Profile | For |
|---|---|
| `personal` | A desktop or laptop |
| `work` | The same plus cloud and Kubernetes tools; on Arch, also [Intune](docs/guides/intune.md) |
| `server` | A machine without a desktop: no fonts or desktop apps |
| `worker` | A machine that runs coding agents: no Neovim, fonts or Copilot CLI |

The `work` profile also loads `work/*.zsh` and `work/*.fish`. Keep anything specific to
an employer in `work/aliases.local.zsh` or `work/aliases.local.fish`, which Git ignores;
`work/aliases.local.zsh.example` is a starting point.

### Optional desktop apps

On Arch and CachyOS, a machine can also choose groups of desktop apps. List them in
`~/.dotfiles-apps`, one per line, whatever the profile:

```bash
printf '%s\n' gaming printing > ~/.dotfiles-apps
```

| Group | Installs |
|---|---|
| `browser` | Firefox |
| `chat` | Slack and Telegram |
| `documents` | Pandoc and XeLaTeX for building PDFs, with a fallback font for Chinese and Japanese |
| `eve` | What EVE Online, pyfa and jEveAssets need to run; see [the guide](docs/guides/optional-apps.md) |
| `gaming` | Steam, CachyOS's Proton and `umu-launcher` |
| `meetings` | Zoom |
| `printing` | CUPS, printer discovery and the printer settings app |
| `remote` | NoMachine Player, for connecting to other machines; see [the guide](docs/guides/optional-apps.md#nomachine-player) |
| `sync` | Dropbox and the Dolphin plugins that show its sync status; see [the guide](docs/guides/optional-apps.md#dropbox) before first opening it |
| `video` | OBS Studio |

`make apps` upgrades the system and installs them, and so do `dot-install` and
`dot-update`. `make apps-check` shows what is chosen and missing. If an app can't be
installed, the installer warns and carries on. Removing a group from the file doesn't
uninstall it.

Zoom, Slack and Dropbox come from the AUR. Plain Arch needs its `multilib` repository for Steam and has no
`proton-cachyos-slr` of its own. The `printing` group also starts `cups` and
`avahi-daemon`; to keep one off, mask it.
NoMachine Player comes from Flathub, which the installer sets up if needed. Flathub apps
update through `flatpak update` or your desktop's software app, not `make apps`.

## Shell

fish is the interactive shell, with Starship as the prompt. zsh keeps a small
configuration without plugins, for servers, workers and machines that haven't switched.

A new `personal` or `work` machine gets fish as its login shell; `server` and `worker`
get zsh. An existing fish or zsh login shell is never changed. To switch a zsh machine:

```bash
make fish-shell
```

Put settings for one machine in these files, which Git doesn't track:

| File | Read by |
|---|---|
| `~/.config/fish/local.fish` | fish |
| `~/.localrc` | zsh |
| `~/.zprofile.local`, `~/.bash_profile.local` | zsh and Bash at login |
| `~/.config/starship.toml` | Starship, in place of `config/starship.toml` |

Only `~/.config/fish/config.fish` is linked. If you already had one, it became
`local.fish`; an untouched distro default is backed up instead.

Git and kubectl shortcuts expand as you type. They live in
`core/fish/abbreviations.fish`, and the zsh versions in the `*.zsh` files under `core/`
and `tools/`. Change both when servers need a shortcut too. CI tests against Ubuntu's
fish, which is older than the pinned one.

## Neovim and terminals

`config/nvim/init.lua` is the whole Neovim configuration. The Bash, YAML and Python
language servers come from mise.

Installs restore plugins from `config/nvim/lazy-lock.json` and never update them. To
update them, run `:Lazy update` and commit the lockfile.

[Terminals and themes](docs/guides/terminals.md) covers Ghostty and Rex on an Arch
desktop, and the colours for Windows Terminal.

## Coding agents

`make ai` installs Pi, Claude Code, Antigravity and Copilot CLI at the versions in
`config/versions.env`, and never downgrades a newer copy. It configures all but Copilot
CLI, and gives Pi and Claude Code the same release of my
[skills package](https://github.com/gambtho/gambtho-skills).

```bash
make ai-check                   # show what would change
make ai                         # apply it; stop Pi first
make skills-pin VERSION=v0.3.2  # move the skills pin, in a pull request
pi update --extensions          # update Pi's extensions on their own
```

Installing Claude Code for the first time runs its install script, so it needs
`ALLOW_REMOTE_INSTALLERS=1`. Then sign in to each tool yourself. In Pi, run `/login` and
choose **GitHub Copilot**.

[AI setup](ai/README.md) covers models, permissions, what the installer owns on your
machine, and recovery.

## Opt-in tools

`dot-install` never sets these up. Each guide says how to preview the changes first.

| Tool | Command | For |
|---|---|---|
| [Lane worker](tools/lane-worker/README.md) | `make lane-worker` | Review tools and skills on a machine that runs lanes |
| [Kind clusters](tools/lane-worker/README.md) | `make cluster-tools` | Docker with gVisor, kind and Go on an Ubuntu or Debian worker |
| [Codex sandbox](tools/lane-worker/README.md) | `make codex-sandbox` | Letting Codex's sandbox run on Ubuntu 24.04 and later |
| [Worker health](tools/lane-worker/README.md#worker-health) | `make worker-health-timer` | Checking a worker every 30 minutes |
| [Coordinator VM](tools/coordinator-vm/README.md) | its `deploy.sh` | An Azure VM that runs coordinator sessions |
| [Worker VM](tools/worker-vm/README.md) | its README | An Azure VM that runs lanes |
| [Weekly reviews](tools/automations/README.md) | `make automations` | Reports and small fixes, each as a pull request |
| [Cache cleanup](tools/cache-maintenance/README.md) | `make cache-maintenance` | Weekly pruning of caches and unused Docker images |
| [Keyring unlock](docs/guides/keyring.md) | `make keyring-unlock` | Storing GitHub tokens safely on Linux without a desktop |
| [Strict Intune policies](docs/guides/intune.md#stricter-intune-policies) | `make microsoft-corporate` | Security keys, password rules and Defender on an approved Arch machine |
| [Rex on Windows](tools/wsl-rex-forward/README.md) | `make rex-forward` | Reaching your tailnet from Windows when Tailscale runs in WSL |
| [Doorbell alerts](tools/nest-alerts/README.md) | `make nest-alerts-server` | Nest doorbell notifications on a Linux desktop, through an always-on machine |

To clean up after an old Herdr installation, see
[removing Herdr](docs/guides/retired-herdr.md).

## Layout

```text
bin/        Commands on your PATH; tests fix the exact list
libexec/    Private scripts and libraries, never on PATH
core/       Shell, Git and PATH setup
languages/  Go, Python, Rust and mise
tools/      Docker and Kubernetes setup, and the opt-in tools above
platforms/  Linux, macOS and Windows package lists and setup
profiles/   Per-profile shell files and optional app groups
work/       Loaded only by the work profile
ai/         Coding agent configuration
config/     Folders linked into ~/.config, version pins and the Starship prompt
docs/       Guides and weekly review reports
tests/      Bats, Python and Node tests
```

Files named `*.symlink` are linked into your home folder with a leading dot, and
each folder in `config/` into `~/.config/`.

## Origins

This repository began as a fork of [holman/dotfiles](https://github.com/holman/dotfiles)
and has since been rebuilt around its own installer, test suite and AI tooling.

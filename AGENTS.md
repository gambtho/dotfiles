# Dotfiles Repository

Personal dotfiles for Linux, macOS, and WSL. Built around fish + Starship + mise.

## AI Tool Configuration

This repository manages Pi and Antigravity CLI (`agy`) configuration under `ai/`, and installs the shared skills package for Pi and Claude Code:

```text
ai/
  agy/
    config/settings.json      # Sandbox + directory/token-prefix permission baseline
    hooks/permission-guard.py # PreToolUse guard for command flags and file globs
    install.sh                # Converge agy on non-worker profiles, merge settings, register hooks.json
  claude/install.sh           # Converge Claude Code and its skills plugin
  copilot/install.sh          # Converge standalone Copilot CLI
  pi/
    settings.json             # First-install/reset baseline; package inventory is authoritative
    keybindings.json          # Global Pi shortcuts
    AGENTS.md                 # Global working agreement
    agents/                   # Named gotgenes subagent definitions
    config/
      reader-permissions.yaml # Rules shared by the read-only agents; run make pi-agents after editing
      modes.json              # Mutable main-session mode baseline
      permission-system.json  # Permissive attention-policy baseline
      subagents.json          # Child runtime defaults/exclusions
      file-context.json       # Mutable file picker/shortcut baseline
      web-search.json         # Keyless web routing baseline
    extensions/
      pi-agent-state.ts       # Shared Pi activity state
      pi-prompt-state.ts      # Permission/question prompt state
      rex-agent-state.ts      # Rex OSC 7501 activity emitter
      lane-native-editor.ts   # Restores Pi's native frame for lane sessions
      lane-permissions.ts     # Lane-owned command and PR permission authorizer
      lane-permissions/       # Its rule modules; imported, never linked (Pi would load each one)
      worktree-guard.ts       # Blocks direct writes in primary checkouts
    install.sh                # Managed Pi configuration and native extension update
```

Stop Pi before changing resources. `make ai` converges the Pi, Claude Code, Antigravity and standalone Copilot CLI host versions to `config/versions.env` without downgrading newer copies. A fresh Claude Code bootstrap requires reviewed remote-installer consent. `bash ai/pi/install.sh` handles Pi only. Pi convergence runs native `pi update --extensions --no-approve`; packages may advance and native reconciliation may replace cached files. Dotfiles owns Pi's `selfUpdateCommand` to prevent host self-updates; change the pin to upgrade. See `ai/README.md` for installed compatibility gates, selective refresh and per-file configuration backups. Do not deploy from an implementation worktree.

`bash ai/agy/install.sh` installs and upgrades managed `agy` on non-worker profiles using `AGY_VERSION` and the release checksums in `config/versions.env`. It disables background updates for managed installs and leaves external installs alone. The weekly agent CLI drift issue covers Antigravity; `worker` machines use the same pin via `make lane-worker`.
The hook registry in `~/.gemini/config/hooks.json` applies across the Antigravity CLI, App, and IDE. Set `"enabled": false` on `dotfiles-permission-guard` there for a durable opt-out; `make ai` restores a removed entry.

The installer links immutable authored resources, publishes runtime-mutated settings and security configuration as regular machine-local files, and leaves authentication, sessions, trust decisions, package caches, user plans, logs, and generated model catalogs machine-local. Tracked mutable baselines such as `ai/pi/config/modes.json`, `ai/pi/config/subagents.json`, `ai/pi/config/file-context.json`, and `ai/pi/config/web-search.json` remain first-install/reset inputs whose runtime drift is preserved, except exact owned child-exclusion normalization, and explicit selective preference refresh. `ai/pi/config/permission-system.json` is different: its repository-owned permission map and stable fields are republished on `make ai` while valid runtime `debugLog` is preserved; `permissionReviewLog` is repository-owned because the weekly prompt report depends on it. Active legacy YOLO blocks normal publication. Never translate it into auto-approval. Machine-local `config.local.json` overrides are not managed.

Pi authenticates directly to the GitHub Copilot subscription through `/login`. Select any enabled Copilot model with `/model`; press Ctrl+S in the picker to save it as the startup default.

## The skills package

Personal prompts and skills live in [gambtho/gambtho-skills](https://github.com/gambtho/gambtho-skills), not here. Change them there; its README lists them. Both harnesses load one release tag, pinned twice: Pi's package source in `ai/pi/settings.json` and `SKILLS_TAG` in `ai/claude/install.sh`. `make skills-pin VERSION=vX.Y.Z` rewrites both, and `tests/dependency_pins.bats` keeps them equal. Pi loads the skills and prompts; Claude Code loads the skills as the `gambtho-skills` plugin. After Claude Code shows the plugin at the pinned version, `ai/claude/install.sh` removes `~/.claude/skills` links into `~/.dotfiles` and records their names in `~/.local/state/dotfiles/claude-legacy-links.txt`.

The package's prompts dispatch the named agents in `ai/pi/agents/`. Renaming or removing an agent breaks them; `tests/pi_modes.bats` checks the names against the pinned release.

`dot-update` fast-forwards `~/.dotfiles` on `main` and then runs the pulled `dot-install`, which runs every AI installer. It stops on another branch or tracked changes other than unstaged login-profile edits that Git can preserve. `make skills-update` is a shorter path: the same fast-forward, then `make ai`. Both use `libexec/fast-forward`, which merges the exact commit it checked; never add a second fetch.

## Conventions

- `bin/` is the exact public command surface: `az-remote-login`, `dot-install`, `dot-update`, `gh`, `git-identity`, and `git-worktree-gc`. `tests/repository_hygiene.bats` enforces this inventory; additions require explicit justification and test updates. Repository maintenance tools and sourced libraries belong in `libexec/`, which must never be added to PATH; use the existing Make targets for routine maintenance. Never add standard-command names or compatibility wrappers/symlinks for removed paths. Preserve the intentional `gh` identity shim's precedence and the shared PATH order that `libexec/lib/tool-path.sh` describes; `tests/path_order.bats` compares every copy with it.
- Keep authored Pi baselines in this repository; use runtime commands for mutable machine-local files under `~/.pi/agent/`.
- `~/.pi/agent/models.json` is the user's file, and the generated `models-store.json` is never a managed baseline.
- Superpowers planning is a process, not a read-only security/UI mode. Shitty (including clipboard/memory/planner) and caffeinate are retired; user plans remain untouched. Package caches follow native Pi reconciliation. Codemode nested tool calls use permission/worktree tripwires, while classifier/image models and extension-internal execution retain separate ambient authority.
- Selective refresh never changes turn budgets: `wrapUpTurns` warns before the hard limit, so choose it deliberately. File-context uses F8 without taking native copy keys; custom shortcuts survive.
- `@gotgenes/pi-permission-system` is pinned to an exact release in `ai/pi/settings.json`, and CI tests that pin. Move it only after `make pi-security-gate` passes on the new release; 44.0.0 changed how agent rules override global rules.
- Never commit `auth.json`, sessions, trust decisions, generated model catalogs, or package caches.
- After changing Pi configuration, run `make validate` and the relevant tests.
- After changing `platforms/macos/brewfile`, run `brew bundle check --verbose --file=platforms/macos/brewfile` on a Mac. Homebrew refuses casks from third-party taps until someone runs `brew trust`, so do not add such taps without that decision.

- Documentation: `README.md` stays a short entry point. Detail belongs in `docs/guides/`, `ai/README.md` or the tool's own README. State each fact in one place, and point to `config/versions.env` or `config/mise/config.toml` instead of writing a version in prose.
- The `commit-msg` hook strips `Co-authored-by` trailers on purpose.

## Shells

fish (`core/fish/`) is the only configured interactive shell, with the prompt in `config/starship.toml`; `core/shell/bash_profile.symlink` is the login fallback for Bash. Do not add zsh configuration. Link only `~/.config/fish/config.fish`, never the directory: fish writes its state there. `dot-install` must not change the login shell: its shell step fails and names `make fish-shell`, the explicit switch. Only the unattended VM setups pass `DOTFILES_SET_LOGIN_SHELL=1`, which never replaces zsh. CI runs Ubuntu's older fish, so avoid newer-only syntax. `tests/fish_shell.bats` checks the policy.

## Optional desktop apps

`profiles/apps/<group>_pacman` lists the packages of each optional group and `<group>_flatpak` its Flathub apps; a group needs only one of them. A machine chooses groups in `~/.dotfiles-apps`, separately from its profile. `libexec/lib/app-groups.sh` installs them, only after a successful full upgrade, and must install nothing when the file is absent. Never add printers, edit `/etc/nsswitch.conf` or uninstall packages there. Keep printer addresses, account names and app data out of the lists and `docs/guides/optional-apps.md`. `tests/app_groups.bats` covers it.

## Weekly Automations

`tools/automations/` holds three opt-in Monday reviews (`tooling-radar`, `dotfiles-health`, `lane-review`), run by `libexec/automation_run.py` from systemd user timers. Each opens a PR with a report and, where allowed, small fixes; none merges. The agent runs sandboxed with file tools only, and the runner does all publishing. `lane-review` reads private project data, so it publishes only to a verified private repository. See `tools/automations/README.md`. Keep the sandbox allowlist, per-automation fix lists, protected paths and secret scan in step with that README and the prompts.

## Corporate Intune setup

`tools/microsoft-corporate/` (`make microsoft-corporate[-check]`) is the opt-in part of Intune on Arch `work` machines: broker 3.0.4, a Portal launcher, an `os-release` drop-in for the Intune agent, PAM password rules, KWallet's `login` alias and Defender. `dot-install` must never run it; `work/intune.sh` stays the automatic part. It must check every PAM and pwquality file before writing any, refuse content it doesn't recognize, and never automate sign-in, wallet creation or Defender onboarding, or change `/etc/os-release`. Never commit onboarding packages or registration data. Delete the vendored `PKGBUILD` once the AUR has 3.0.4. `tests/microsoft_corporate.bats` covers it.

## Lanes worker box

`tools/lane-worker/install.sh --check|--apply` (`make lane-worker[-check]`) gives a lanes worker (Linux or macOS) only the pinned skills plugin, pinned review CLIs (`codex`, `coderabbit`, `jq` when missing) and `kubectl`, unpacked under `~/.local/share/lane-worker` and linked from `~/.local/bin`, plus the Azure CLI (`uv tool install azure-cli==<pin>` on Linux, Homebrew on macOS). It must stay free of sudo, sign-in, shell-profile, PATH-file, systemd, terminal runtime and lanes changes; `tests/lane_worker_install.bats` checks that. Pins live in `config/versions.env`, one digest per OS and architecture; keep the installer runnable by macOS's bash 3.2. `tools/lane-worker/cluster-tools.sh` (`make cluster-tools[-check]`) is the opt-in, sudo-using part for Ubuntu/Debian workers that run kind clusters: Docker Engine, gVisor `runsc`, kind and Go; nothing else runs it; `tests/cluster_tools_install.bats` covers it. `tools/lane-worker/codex-sandbox.sh` (`make codex-sandbox[-check]`) is the opt-in, sudo-using fix for Codex's `bwrap` sandbox on Ubuntu 24.04+: system `bubblewrap` plus Ubuntu's `bwrap-userns-restrict` AppArmor profile, vendored verbatim as `tools/lane-worker/bwrap-userns-restrict.apparmor`; it never turns off `kernel.apparmor_restrict_unprivileged_userns`; `tests/codex_sandbox_install.bats` covers it. On a machine with `lane`, `dot-install` ends by naming `make lane-worker` when lanes cannot find `codex` or `coderabbit`; it never runs it.

## Rex forwards on WSL

`tools/wsl-rex-forward/` (`make rex-forward[-check]`) is the opt-in bridge for Rex and NoMachine on Windows when Tailscale runs only in WSL. The host list is machine-local (`~/.config/rex-forward/hosts`); never commit real tailnet names or addresses. Forwards bind to `127.0.0.1` only, must not depend on `/etc/resolv.conf`, and are never started by `dot-install`. The installer prints the linger and `rex hosts add` commands and runs neither. `tests/wsl_rex_forward.bats` covers it.

## Doorbell alerts

`tools/nest-alerts/` (`make nest-alerts-server[-check]`, `make nest-alerts-desktop[-check]`) is opt-in and never run by `dot-install`. The server half runs Home Assistant and ntfy in Docker on an always-on machine; `server.sh` must work with macOS's bash 3.2. Both ports bind to `127.0.0.1` and only Tailscale Serve exposes them; never use Funnel. Images are pinned by version and digest in `config/versions.env`. Google and ntfy credentials stay machine-local, and tailnet names are never committed. `tests/nest_alerts.bats` covers it.

## Legacy cleanup

Herdr and Heeler are no longer installed or monitored. The [legacy cleanup](docs/guides/retired-herdr.md) is opt-in; keep it out of normal install and preserve user configuration and state.

## Coordinator VM

`tools/coordinator-vm/` holds the Azure template, cloud-init and first-boot runbook for one always-on VM that runs project coordinator sessions. `deploy.sh` previews with `what-if` by default; creating or changing Azure resources is the owner's decision. Keep secrets out of `cloud-init.yaml`, keep the VM without a public IP, inbound rule or role grant, and keep `tests/coordinator_vm.bats` in step. Setup steps shared with `tools/worker-vm/` live in `libexec/lib/vm-setup.sh`, covered by `tests/vm_setup.bats`.

## Adding resources

Skills and prompt templates go in gambtho/gambtho-skills; release a tag there, then run `make skills-pin VERSION=<tag>` here.

For global guidance or settings, edit files under `ai/pi/` and run `make ai` to refresh links.

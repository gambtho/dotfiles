.PHONY: install bootstrap update relink ai ai-check skills-update skills-pin lane-worker lane-worker-check rex-restart server-logs cluster-tools cluster-tools-check codex-sandbox codex-sandbox-check coordinator-lanes automations automations-check automation-run pins pins-check pins-advisories pins-update pi-permission-report macos-defaults check syntax lint test python-test pi-runtime-test pi-security-gate validate

# ── Main targets ──────────────────────────────────────────────────────────────

install: ## Run full install (packages, runtimes, shell, git, neovim, fonts, ai)
	bash bin/dot-install

bootstrap: ## First-time setup (prereqs, gitconfig, profile, symlinks)
	bash libexec/bootstrap

update: ## Update packages/runtimes; restore Neovim plugins to the tracked lockfile.
	bash bin/dot-update

.PHONY: retired-herdr-check retired-herdr-cleanup

retired-herdr-check: ## Preview removal of recognized legacy Herdr artifacts
	bash libexec/lib/retired-herdr.sh --check

retired-herdr-cleanup: ## Remove recognized legacy Herdr artifacts after stopping old services
	bash libexec/lib/retired-herdr.sh --apply

relink: ## Remove dead symlinks and re-create from current layout
	bash libexec/relink

.PHONY: fish-shell
fish-shell: ## Make fish this machine's login shell (zsh machines are never switched automatically)
	bash core/shell/install.sh --use-fish

macos-defaults: ## Apply reviewed macOS desktop defaults explicitly
	bash platforms/macos/set-defaults.sh

.PHONY: apps apps-check
apps: ## Arch: upgrade, then install the optional app groups listed in ~/.dotfiles-apps
	bash libexec/apps --install

apps-check: ## Arch: list the optional app groups and what is missing, without changing anything
	@bash libexec/apps --check

.PHONY: intune-check
intune-check: ## Report the Intune services and Secret Service on an Arch work machine
	@bash work/intune.sh --check

.PHONY: microsoft-corporate microsoft-corporate-check
microsoft-corporate: ## Opt-in, Arch work: security key sign-in, password rules and Defender for an approved Intune device
	bash tools/microsoft-corporate/install.sh --apply

microsoft-corporate-check: ## Report the opt-in Intune, KWallet, password and Defender setup without changing it
	@bash tools/microsoft-corporate/install.sh --check

# ── Opt-in host cache maintenance ─────────────────────────────────────────────

.PHONY: cache-maintenance cache-maintenance-check

cache-maintenance: ## Install and enable weekly cache and unused Docker image pruning on this machine
	bash tools/cache-maintenance/install.sh --apply

cache-maintenance-check: ## Inspect cache timer and last service result without cleanup
	bash tools/cache-maintenance/install.sh --check

# ── Opt-in Rex forwards for WSL ────────────────────────────────────────────────

.PHONY: rex-forward rex-forward-check

rex-forward: ## Opt-in, WSL: let Rex and NoMachine on Windows reach tailnet hosts through localhost ports
	bash tools/wsl-rex-forward/install.sh --apply

rex-forward-check: ## Dry-run: show Rex and NoMachine forwards and what make rex-forward would change
	bash tools/wsl-rex-forward/install.sh --check

# ── Opt-in doorbell alerts ─────────────────────────────────────────────────────

.PHONY: nest-alerts-server nest-alerts-server-check nest-alerts-desktop nest-alerts-desktop-check

nest-alerts-server: ## Opt-in, always-on machine: run Home Assistant and ntfy for Nest doorbell alerts
	bash tools/nest-alerts/server.sh --apply

nest-alerts-server-check: ## Report the doorbell alert server without changing it
	@bash tools/nest-alerts/server.sh --check

nest-alerts-desktop: ## Opt-in, Linux desktop: show doorbell alerts from that server
	bash tools/nest-alerts/desktop.sh --apply

nest-alerts-desktop-check: ## Report the desktop doorbell alerts without changing them
	@bash tools/nest-alerts/desktop.sh --check

# ── Linux credential keyring ───────────────────────────────────────────────────

.PHONY: keyring-check keyring-init keyring-unlock keyring-seal keyring-seal-windows

keyring-check: ## Inspect the existing GNOME login keyring without activating it
	/usr/bin/python3 libexec/keyring check

keyring-init: ## Create an absent GNOME login keyring with a hidden, confirmed password
	/usr/bin/python3 libexec/keyring init

keyring-unlock: ## Explicitly unlock the GNOME login keyring with hidden password input
	/usr/bin/python3 libexec/keyring unlock

keyring-seal: ## Seal the keyring password to this machine's TPM and unlock at each boot (sudo)
	/usr/bin/python3 libexec/keyring seal

keyring-seal-windows: ## WSL: keep a Windows DPAPI copy of the keyring password and unlock each time WSL starts
	/usr/bin/python3 libexec/keyring seal-windows

# ── AI tools ──────────────────────────────────────────────────────────────────

.PHONY: agent-knowledge agent-knowledge-check agent-knowledge-adopt agent-knowledge-sync

agent-knowledge: ## Ensure private knowledge storage; notify rather than refresh existing notes
	bash libexec/agent-knowledge ensure

agent-knowledge-check: ## Inspect private knowledge readiness without filesystem changes
	bash libexec/agent-knowledge check

agent-knowledge-adopt: ## Explicit stopped-Pi migration of existing private review records
	bash libexec/agent-knowledge adopt

agent-knowledge-sync: ## Explicit stopped-Pi fast-forward from GitHub
	bash libexec/agent-knowledge sync

# Failures are aggregated rather than aborting the loop: one broken installer
# must not block the rest, but it must still fail the target — a plain loop
# reports only the last installer's status and hides every earlier failure.
ai: ## Converge Pi, Claude Code, Antigravity and Copilot CLI installs and configuration
	@failed=""; for installer in ai/pi/install.sh ai/claude/install.sh ai/agy/install.sh ai/copilot/install.sh; do \
		echo "Running $$installer..."; \
		bash "$$installer" || failed="$$failed $$installer"; \
	done; \
	if [ -n "$$failed" ]; then echo "make ai: failed:$$failed" >&2; exit 1; fi

ai-check: ## Dry-run: show what the AI installers would do
	@failed=""; for installer in ai/pi/install.sh ai/claude/install.sh ai/agy/install.sh ai/copilot/install.sh; do \
		echo "Checking $$installer..."; \
		bash "$$installer" --check || failed="$$failed $$installer"; \
	done; \
	if [ -n "$$failed" ]; then echo "make ai-check: failed:$$failed" >&2; exit 1; fi

# The skills package is pinned to one tag in two places: Pi's package source and
# the Claude Code installer. tests/dependency_pins.bats keeps them equal.
SKILLS_PIN_FILES = ai/pi/settings.json ai/claude/install.sh

skills-update: ## Shortcut: fast-forward this checkout, then make ai (stop Pi first)
	bash libexec/fast-forward
	$(MAKE) ai

skills-pin: ## Pin the skills package for Pi and Claude Code: make skills-pin VERSION=v0.3.2
	@printf '%s\n' "$(VERSION)" | grep -Eqx 'v[0-9]+\.[0-9]+\.[0-9]+' || { echo "usage: make skills-pin VERSION=vX.Y.Z" >&2; exit 2; }
	@sed -E 's|(git:github.com/gambtho/gambtho-skills@)v[0-9]+\.[0-9]+\.[0-9]+|\1$(VERSION)|' ai/pi/settings.json >ai/pi/settings.json.tmp \
		&& mv ai/pi/settings.json.tmp ai/pi/settings.json
	@sed -E 's|^SKILLS_TAG=.*|SKILLS_TAG=$(VERSION)|' ai/claude/install.sh >ai/claude/install.sh.tmp \
		&& cat ai/claude/install.sh.tmp >ai/claude/install.sh && rm ai/claude/install.sh.tmp
	@grep -n 'gambtho-skills@\|^SKILLS_TAG=' $(SKILLS_PIN_FILES)

lane-worker: ## Lanes worker box: pinned skills, review CLIs, agy, kubectl and az, no sudo
	bash tools/lane-worker/install.sh --apply

lane-worker-check: ## Dry-run: show what make lane-worker would install
	bash tools/lane-worker/install.sh --check

server-logs: ## Apply server and worker log limits on a systemd host
	sudo bash platforms/linux/server-logs/install.sh

rex-restart: ## Restart Rex only while its lanes/coordinators sessions are idle
	bash libexec/rex restart

worker-health: ## Check this lane worker and safely repair a stopped, missing Pi install
	python3 tools/lane-worker/worker-health.py

worker-health-timer: ## Install and enable the 30-minute worker health timer
	bash tools/lane-worker/worker-health-timer.sh --apply

worker-health-timer-check: ## Dry-run: show the worker health timer installation
	bash tools/lane-worker/worker-health-timer.sh --check

cluster-tools: ## Opt-in, Ubuntu/Debian lanes worker: Docker with gVisor runsc, kind and Go (sudo)
	bash tools/lane-worker/cluster-tools.sh --apply

cluster-tools-check: ## Dry-run: show what make cluster-tools would install or change
	bash tools/lane-worker/cluster-tools.sh --check

codex-sandbox: ## Opt-in, Ubuntu 24.04+ lanes worker: AppArmor profile so Codex's bwrap sandbox runs (sudo)
	bash tools/lane-worker/codex-sandbox.sh --apply

codex-sandbox-check: ## Dry-run: say whether Codex's sandbox runs and what make codex-sandbox would change
	bash tools/lane-worker/codex-sandbox.sh --check

# Passed through the environment, so the shell never parses the value.
coordinator-lanes: export LANES_REPO := $(LANES_REPO)
coordinator-lanes: ## Coordinator VM, after gh auth login: install lanes from main with Relay: make coordinator-lanes LANES_REPO=OWNER/REPO
	@[ -n "$$LANES_REPO" ] || { echo "usage: make coordinator-lanes LANES_REPO=OWNER/REPO" >&2; exit 2; }
	bash tools/coordinator-vm/install-lanes.sh "$$LANES_REPO"

automations: ## Install and enable the weekly review timers on this machine
	bash tools/automations/install.sh --apply

automations-check: ## Show weekly review timers and each automation's last result
	bash tools/automations/install.sh --check

automation-run: ## Run one review now: make automation-run NAME=<name> [DRY_RUN=1]
	python3 libexec/automation_run.py "$(NAME)" $(if $(DRY_RUN),--dry-run)

pins: ## List managed dependency versions and refs
	bash libexec/versions list

pins-check: ## Check managed dependency pins for updates
	bash libexec/versions check

pins-advisories: ## Check managed dependency pins against OSV advisories
	python3 libexec/check_pinned_advisories.py

pins-update: ## Interactively update managed dependency pins
	bash libexec/versions update

validate: ## Validate tracked Pi configuration and repository symlinks
	bash libexec/validate-ai --verbose
	libexec/pi-agent-permissions --check

.PHONY: pi-agents
pi-agents: ## Copy the shared read-only permissions into the Pi agents
	libexec/pi-agent-permissions

pi-permission-report: ## Show last week's Pi permission prompt shapes and trim older logs
	python3 libexec/pi-permission-report

# ── Verification ───────────────────────────────────────────────────────────────

# Bats and Python suites run JOBS at a time (CPU count by default); JOBS=1 runs
# them one by one. Bats needs GNU parallel for --jobs and runs serially without it.
JOBS ?= $(shell getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1)

check: syntax lint test python-test validate

syntax:
	@bash -o pipefail -c 'libexec/list-check-files bash | xargs -0 -n 1 bash -n'
	@bash -o pipefail -c 'libexec/list-check-files zsh | xargs -0 -n 1 zsh -n'
	@if command -v fish >/dev/null 2>&1; then \
		bash -o pipefail -c 'libexec/list-check-files fish | xargs -0 -n 1 fish --no-config -n'; \
	else echo "fish not found; skipping fish syntax checks"; fi

lint:
	@bash -o pipefail -c 'libexec/list-check-files shellcheck | xargs -0 shellcheck -x -S warning -e SC1091'
	@bash -o pipefail -c 'libexec/list-check-files shfmt | xargs -0 shfmt -d -i 2 -ci'

test:
	@if [ "$(JOBS)" -gt 1 ] && command -v parallel >/dev/null 2>&1; then \
		echo "bats --jobs $(JOBS) tests"; bats --jobs $(JOBS) tests; \
	else \
		[ "$(JOBS)" -le 1 ] || echo "GNU parallel not found; running Bats serially"; \
		echo "bats tests"; bats tests; \
	fi

python-test:
	python3 libexec/run-python-tests tests/python --jobs $(JOBS)

pi-runtime-test: ## Exercise selected installed Pi/permission/subagents/LSP packages without paid providers
	node --test tests/pi_extension_runtime.test.mjs tests/pi_lane_permissions.test.mjs tests/pi_native_packages.test.mjs tests/pi_settings_publication.test.mjs

.PHONY: rex-pi-state-test
rex-pi-state-test: ## Verify Pi status transitions against a disposable Rex server
	node --test tests/rex_pi_state_integration.test.mjs

pi-security-gate: ## Validate the permission pipeline (PI_TEST_PERMISSION_ROOT/PI_TEST_HOST_ROOT or installed Pi)
	libexec/validate-pi-security-runtime \
		$(if $(PI_TEST_PERMISSION_ROOT),--package-root "$(PI_TEST_PERMISSION_ROOT)") \
		$(if $(PI_TEST_HOST_ROOT),--pi-package-root "$(PI_TEST_HOST_ROOT)")

# ── Help ──────────────────────────────────────────────────────────────────────

help: ## Show this help
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | sort | \
		awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-15s\033[0m %s\n", $$1, $$2}'

.DEFAULT_GOAL := help

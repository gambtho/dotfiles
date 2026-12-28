# Dotfiles health

The repository is broadly healthy, with a few new documentation inventories corrected after the recent AI and fish changes. Two concrete follow-ups stand out: the lane-worker installer treats mise differently for Node and Go on macOS, and the fish/zsh Git helper copies have already drifted in multi-argument behavior; there is also one completed migration rollback runbook that may now be safe to retire after a host audit.

## Applied in this PR
- Added the missing lane permission extension and Antigravity convergence to the AI inventory in `AGENTS.md:33` and `AGENTS.md:38`.
- Corrected `README.md:1002` to acknowledge the managed Antigravity configuration instead of claiming Pi is the only managed agent harness.
- Completed the AI managed-layout inventory and relabeled the older Pi runtime characterization as historical at `ai/README.md:458`, `ai/README.md:466`, and `ai/README.md:573`.

## Recommendations
### 1. Use the same mise lookup for Go that is used for Node on workers
- Evidence: `tools/lane-worker/install.sh:557` finds Homebrew mise locations when mise is absent from the installer's PATH, and Node deliberately uses that helper at `tools/lane-worker/install.sh:655`. The Go path instead requires `command -v mise` at `tools/lane-worker/install.sh:684`, so a macOS worker with Homebrew mise off PATH can receive Node/npm/npx links but no Go/gofmt links.
- Change: have `converge_go` resolve `mise` through `find_mise`, then use that absolute path for `where go`, matching `converge_node`; roughly 5–10 product lines and 15–25 focused test lines change.
- Risk: a foreign or unexpected mise installation could be selected. Add a macOS fixture with Homebrew mise off PATH and verify Node and Go converge together, while foreign `~/.local/bin` Go entries remain untouched.

### 2. Align the duplicated fish and zsh Git helper behavior
- Evidence: fish's `ggl`/`ggu`/`ggp`/`ggf` functions forward every supplied argument directly (`core/fish/functions/ggl.fish:2`, `core/fish/functions/ggu.fish:2`, `core/fish/functions/ggp.fish:2`, `core/fish/functions/ggf.fish:2`). The zsh copies either collapse multiple arguments to one string or deliberately replace them with the current branch (`tools/git.plugin.zsh:96`, `tools/git.plugin.zsh:102`, `tools/git.plugin.zsh:116`, `tools/git.plugin.zsh:133`). The current cross-shell test checks only that names exist at `tests/fish_shell.bats:104`, so this drift is not caught.
- Change: decide and document the supported argument contract (zero or one branch, or an explicit multi-ref form), make both shells match, and replace the name-only assertion with a small table of stubbed Git command arguments; roughly 10–20 product/test lines change.
- Risk: changing the accepted syntax could break a user's multi-argument workflow. Exercise zero, one, and multiple arguments in both shells and preserve intentional recursive aliases and completions.

### 3. Retire the completed Amp rollback path after confirming every host migrated
- Evidence: `ai/README.md:647` labels the full Amp-to-gotgenes rollback as historical and retains a long manual procedure. The implementation still runs the matching migration on every Pi install (`ai/pi/install.sh:1041`), while that migration only removes exact old Amp links/state and quarantines the old Brave skill (`ai/pi/migrate-security-stack.sh:119`). This is now compatibility code for a completed rollout, not part of current Pi operation.
- Change: audit selected Pi directories on supported hosts for the exact managed Amp settings link, `amplike.json` permissions, and old Brave skill. If none remains, remove `ai/pi/migrate-security-stack.sh`, its installer call, focused tests and the historical rollback section—about 130 product lines and 80–100 documentation/test lines. Keep the narrow current policy/evaluator rollback separately.
- Risk: an unmigrated host could retain the old permission link or state. Require a read-only inventory plus a successful `make ai-check` on personal, work and WSL hosts before deletion; never weaken the active-YOLO refusal or current permission policy reconciliation.

## Checked, nothing to do
- Public command hygiene remains explicitly enumerated and tested at `tests/repository_hygiene.bats:188`.
- Dependency-pin checking completed without an `UNKNOWN`; the Kubernetes, mise and fish drift in `pins-check.txt:1` is routine single-version/channel maintenance for `make pins-update`, not a health blocker.
- The retained six executable Pi extension links match the installer inventory at `ai/pi/install.sh:39`; the new internal core module is correctly a shared import rather than an extra loaded extension.
- Retired Herdr remains deliberately opt-in and state-preserving at `docs/guides/retired-herdr.md:1`, consistent with `AGENTS.md:88`; no removal is proposed while that migration still serves that stated purpose.
- This review was static. No commands or tests were run; CI must validate the documentation edits.

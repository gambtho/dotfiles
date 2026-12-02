#!/usr/bin/env bash
# Install the review CLI the lane-worker installer requires. This is the same
# official, unpinned installer used by the coordinator VM; authentication stays
# manual and custom data contains no installer secret.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
CLAUDE_BIN="$HOME/.local/bin/claude"

# shellcheck source=libexec/lib/artifacts.sh
source "$REPO_ROOT/libexec/lib/artifacts.sh"

if [[ ! -x "$CLAUDE_BIN" ]]; then
  ALLOW_REMOTE_INSTALLERS=1 run_remote_installer https://claude.ai/install.sh bash
fi
if [[ ! -x "$CLAUDE_BIN" ]]; then
  printf 'install-claude: the official installer did not create %s.\n' "$CLAUDE_BIN" >&2
  exit 1
fi
bash "$REPO_ROOT/ai/claude/install.sh"

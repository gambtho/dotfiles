#!/usr/bin/env bash
# Install the review CLI the lane-worker installer requires, as the coordinator
# VM does. Signing in stays manual.
set -euo pipefail

# shellcheck source=libexec/lib/vm-setup.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../libexec/lib/vm-setup.sh"
install_claude_code

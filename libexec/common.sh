#!/usr/bin/env bash
# Aggregator kept for the ~20 scripts that `source libexec/common.sh`. The library
# itself lives in libexec/lib/, split by concern so a reader (or a new script that
# needs only one slice) can see which functions form which contract:
#
#   libexec/lib/system.sh       command_exists, detect_os
#   libexec/lib/apt.sh          sudo_apt, APT calls that wait for package locks;
#                               ensure_en_us_locale, dpkg_interrupted
#   libexec/lib/phases.sh       run_phase / finish_phases install-phase runner
#   libexec/lib/links.sh        the managed-symlink contract and shared link loop
#   libexec/lib/artifacts.sh    pinned, digest-verified artifact acquisition
#
# Each lib file is self-contained (sources its own dependencies) and safe to
# source directly; this file exists so existing consumers keep working and new
# top-level scripts can keep taking the whole library in one line.

source "$(dirname "${BASH_SOURCE[0]}")/log-helper"
source "$(dirname "${BASH_SOURCE[0]}")/lib/system.sh"
source "$(dirname "${BASH_SOURCE[0]}")/lib/apt.sh"
source "$(dirname "${BASH_SOURCE[0]}")/lib/linux-packages.sh"
source "$(dirname "${BASH_SOURCE[0]}")/lib/phases.sh"
source "$(dirname "${BASH_SOURCE[0]}")/lib/links.sh"
source "$(dirname "${BASH_SOURCE[0]}")/lib/artifacts.sh"

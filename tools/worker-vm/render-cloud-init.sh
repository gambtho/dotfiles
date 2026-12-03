#!/usr/bin/env bash
# Render the reviewed cloud-init template with a profile and exact Git revision.
set -euo pipefail

usage() {
  printf 'Usage: %s general|heavy ADMIN_USER 40-HEX-COMMIT\n' "${0##*/}" >&2
}

if (($# != 3)); then
  usage
  exit 2
fi

profile=$1
admin_user=$2
revision=$3
if [[ "$profile" != general && "$profile" != heavy || ! "$admin_user" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; then
  usage
  exit 2
fi
if [[ ! "$revision" =~ ^[0-9a-f]{40}$ ]]; then
  printf '%s\n' 'render-cloud-init.sh: revision must be one exact 40-character lowercase Git commit.' >&2
  exit 2
fi

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
sed \
  -e "s/@WORKER_PROFILE@/$profile/g" \
  -e "s/@ADMIN_USERNAME@/$admin_user/g" \
  -e "s/@DOTFILES_REVISION@/$revision/g" \
  "$here/cloud-init.yaml"

#!/usr/bin/env bash
# Preview or deploy a replacement in a dedicated, empty Azure resource group.
set -euo pipefail

if (($# != 4)) || [[ "$1" != what-if && "$1" != create ]]; then
  printf 'Usage: %s what-if|create SUBSCRIPTION RESOURCE_GROUP PARAMETERS.json\n' "${0##*/}" >&2
  exit 2
fi

mode=$1
subscription=$2
resource_group=$3
parameters=$4
if [[ -z "$subscription" || -z "$resource_group" || ! -f "$parameters" ]]; then
  printf 'Supply a subscription, resource group and local parameter JSON file.\n' >&2
  exit 2
fi
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)

# This bootstrap owns the whole subnet list. A retry after a partial deployment
# is not safe to automate; use the existing-network path for later workers.
count=$(az resource list --subscription "$subscription" --resource-group "$resource_group" \
  --query 'length(@)' --output tsv)
if [[ "$count" != 0 ]]; then
  printf 'Replacement requires an empty resource group; inspect any existing resources first.\n' >&2
  exit 1
fi

exec az deployment group "$mode" --subscription "$subscription" --resource-group "$resource_group" \
  --mode Incremental --template-file "$here/replacement.bicep" --parameters "@$parameters"

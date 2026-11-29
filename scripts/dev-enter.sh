#!/bin/bash
set -euo pipefail
source "$(dirname "$(readlink -f "$0")")/dev-common.sh"

_deventer_name=$(_dev_resolve_name "${1:-}")
readonly _deventer_name

if ! _dev_container_exists "$_deventer_name"; then
    echo "Error: container '${_deventer_name}' does not exist" >&2
    echo "Use 'dev new ${_deventer_name}' to create it, or 'dev list' to see available containers." >&2
    exit 1
fi

if _dev_container_running "$_deventer_name"; then
    _dev_ensure_proxy "$_deventer_name"
    _dev_update_ssh_config "$_deventer_name"
    _dev_ssh_cmd "$_deventer_name"
else
    echo "Starting container '${_deventer_name}'..."
    _dev_console "$_deventer_name"
fi

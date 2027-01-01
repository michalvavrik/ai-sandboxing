#!/bin/bash
set -euo pipefail
source "$(dirname "$(readlink -f "$0")")/dev-common.sh"

_devrc_name=$(_dev_resolve_name "${1:-}")
readonly _devrc_name

if ! _dev_container_exists "$_devrc_name"; then
    echo "Error: container '${_devrc_name}' does not exist" >&2
    exit 1
fi

# Read metadata from old container
readonly _devrc_template_key=$(_dev_container_template_key "$_devrc_name")
readonly _devrc_envs=$(podman inspect --format '{{range .Config.Env}}{{.}}{{"\n"}}{{end}}' "$_devrc_name" 2>/dev/null)
_devrc_env() { echo "$_devrc_envs" | sed -n "s/^${1}=//p"; }

export DEV_ORIGINAL_BRANCH
DEV_ORIGINAL_BRANCH=$(podman inspect --format '{{index .Config.Labels "dev-original-branch"}}' "$_devrc_name" 2>/dev/null) || true
[[ "$DEV_ORIGINAL_BRANCH" == "<no value>" ]] && DEV_ORIGINAL_BRANCH=""

# Keep the old container's Claude auth method unless --auth-method was given
# (containers created before auth methods existed used Vertex)
if [[ -z "${DEV_AUTH_METHOD_OVERRIDE:-}" ]]; then
    _devrc_auth=$(podman inspect --format '{{index .Config.Labels "dev-auth-method"}}' "$_devrc_name" 2>/dev/null) || true
    [[ -z "$_devrc_auth" || "$_devrc_auth" == "<no value>" ]] && _devrc_auth="vertex"
    export DEV_AUTH_METHOD_OVERRIDE="$_devrc_auth"
fi
# Same for pi (containers created before --pi existed have no label: off).
# Checked now: the old container is deleted before the new one is created.
if [[ -z "${DEV_PI_OVERRIDE:-}" ]]; then
    _devrc_pi=$(_dev_container_label "$_devrc_name" "dev-pi")
    [[ "$_devrc_pi" == "on" ]] || _devrc_pi="off"
    export DEV_PI_OVERRIDE="$_devrc_pi"
fi
_dev_check_pi "$DEV_PI_OVERRIDE" || exit 1
export DEV_PR_NUMBER=$(_devrc_env DEV_PR_NUMBER)
export DEV_ISSUE_NUMBER=$(_devrc_env DEV_ISSUE_NUMBER)
export DEV_FORK_ORG=$(_devrc_env DEV_FORK_ORG)
export DEV_BRANCH_NAME=$(_devrc_env DEV_BRANCH_NAME)

echo "Recreating container '${_devrc_name}' (template: ${_devrc_template_key})"
_dev_lock_shared

# Running and reachable over SSH: everything below is read through it. A
# booting microVM needs far more than a few seconds before sshd is up.
_dev_ensure_running "$_devrc_name"

readonly _devrc_branch="dev-auto/${_devrc_name}/main"
_devrc_study=false
_dev_container_is_study "$_devrc_name" && _devrc_study=true
readonly _devrc_study
_devrc_saved=""
if [[ "$_devrc_study" == true ]]; then
    # A study workspace is no git repository: save it like dev delete does
    # (the tarball stays there if anything below fails).
    echo "Saving workspace..."
    _devrc_saved=$(_dev_study_save_workspace "$_devrc_name")
    echo "Saved workspace to ${_devrc_saved}."
else
    # The sync pushes what is checked out to the branch: on another branch, or
    # a detached HEAD, the branch's own unpushed commits would be lost.
    _devrc_head=$(_dev_ssh_cmd "$_devrc_name" "git -C /workspace symbolic-ref -q --short HEAD" </dev/null) || _devrc_head=""
    if [[ "$_devrc_head" != "$_devrc_branch" ]]; then
        echo "Error: /workspace of '${_devrc_name}' is on ${_devrc_head:-a detached HEAD}, not ${_devrc_branch} — nothing deleted." >&2
        echo "       Commit the work there, check out ${_devrc_branch} and run dev recreate again." >&2
        exit 1
    fi
    # Push workspace via git (same as dev see squash logic)
    echo "Pushing workspace to ${_devrc_branch}..."
    _dev_sync_workspace "$_devrc_name" "$_devrc_branch"
fi

# Branches the agent made for experiments (dev-auto/<name>/<x>) may exist only
# in the container: push them, so that the new one can fetch them. main was
# just synced; the backup chain is pushed by the auto-backup itself.
if [[ "$_devrc_study" != true ]]; then
    echo "Pushing the container's other branches..."
    if ! _dev_ssh_cmd "$_devrc_name" "cd /workspace && git for-each-ref --format='+%(refname):%(refname)' 'refs/heads/dev-auto/${_devrc_name}/' | grep -v -e ':refs/heads/dev-auto/${_devrc_name}/main\$' -e ':refs/heads/dev-auto/${_devrc_name}/backup' | xargs -r git push -q origin" </dev/null; then
        echo "Error: could not push the dev-auto/${_devrc_name}/* branches of '${_devrc_name}' — nothing deleted" >&2
        exit 1
    fi
fi

# The agents' sessions and state (see DEV_AGENT_STATE_PATHS), in a tarball
# that stays on the host for DEV_BACKUP_MAX_AGE_DAYS days.
echo "Saving the agents' sessions..."
if ! _devrc_agents=$(_dev_save_agent_state "$_devrc_name"); then
    echo "Error: could not save the agents' state of '${_devrc_name}' — nothing deleted" >&2
    exit 1
fi
readonly _devrc_agents
echo "Saved them to ${_devrc_agents} (kept ${DEV_BACKUP_MAX_AGE_DAYS} days)."

# Also keep a copy in the agent-state repo (reusing the tarball just saved), so a
# later delete or host loss can still recover it. Host-side, best-effort.
_dev_agentstate_store_push "$_devrc_name" --force --tarball "$_devrc_agents" || true

if [[ "$_devrc_study" != true ]]; then
    # The upstream commit the branch is based on (reviews diff against it) is
    # a file in the workspace; the fresh container gets the branch from the
    # fork without it, so pass it on.
    export DEV_BASE_COMMIT
    DEV_BASE_COMMIT=$(_dev_ssh_cmd "$_devrc_name" "cat /workspace/.base 2>/dev/null" </dev/null 2>/dev/null) || DEV_BASE_COMMIT=""

    # The fresh container gets the same branch, so what dev show gave the old
    # one still holds; container creation forgets it, put it back after.
    _devrc_src=$(_dev_resolve_src_dir "$_devrc_template_key" 2>/dev/null) || _devrc_src=""
    _devrc_shown=""
    if [[ -n "$_devrc_src" ]]; then
        _devrc_shown=$(git -C "$_devrc_src" rev-parse -q --verify "refs/dev-shown/${_devrc_name}") || _devrc_shown=""
    fi
fi

# Delete the old container: its disks, and agy's OAuth token is revoked. With
# DEV_SKIP_BRANCH_CLEANUP its branches stay, on the automation fork (main, the
# auto-backup chain the new container continues, the dev see / dev show
# backups, experiments) and on the host: the new container has the same name.
DEV_SKIP_BRANCH_CLEANUP=1 "${DEV_SCRIPTS_DIR}/dev-delete.sh" "$_devrc_name"

# From here on a failure leaves no container: say where everything is.
_devrc_done=false
trap '[[ "$_devrc_done" == true ]] || echo "Error: dev recreate stopped after deleting the old container. Its workspace is in ${_devrc_saved:-dev-auto/${_devrc_name}/main on the automation fork}, the agents'"'"' state in ${_devrc_agents}." >&2' EXIT

if [[ "$_devrc_study" != true ]]; then
    # The fresh container checks the branch out
    export DEV_FORK_ORG="$DEV_AUTOMATION_USER"
    export DEV_BRANCH_NAME="$_devrc_branch"
fi

# Create fresh container with same metadata and enter
_dev_create_container "$_devrc_name" "$_devrc_template_key"
_devrc_done=true
if [[ -n "${_devrc_shown:-}" ]]; then
    _dev_record_shown "$_devrc_src" "$_devrc_name" "$_devrc_shown"
fi

# Restore the agents' state (and a study workspace), then enter over SSH
_dev_ensure_proxy "$_devrc_name"
podman start "$_devrc_name" >/dev/null
_dev_update_ssh_config "$_devrc_name"
echo "Waiting for SSH..."
if ! _dev_wait_ssh "$_devrc_name"; then
    echo "Error: '${_devrc_name}' did not become reachable over SSH; nothing was restored." >&2
    echo "       The agents' state is in ${_devrc_agents}${_devrc_saved:+, the workspace in ${_devrc_saved}}." >&2
    exit 1
fi
echo "Restoring the agents' sessions..."
if ! _dev_restore_agent_state "$_devrc_name" "$_devrc_agents"; then
    echo "WARNING: restoring the agents' state failed; it stays in ${_devrc_agents}" >&2
fi
if [[ "$_devrc_study" != true ]]; then
    _dev_ssh_cmd "$_devrc_name" "[ ! -d /workspace/.reviews ] || grep -qxF '.reviews' /workspace/.git/info/exclude 2>/dev/null || echo '.reviews' >> /workspace/.git/info/exclude" </dev/null || true
fi
if [[ -n "$_devrc_saved" ]]; then
    echo "Restoring workspace..."
    _dev_ssh_cmd "$_devrc_name" "tar -C /workspace -xzf -" < "$_devrc_saved"
fi
echo "Entering container '${_devrc_name}'..."
_dev_lock_release
_dev_ssh_cmd "$_devrc_name"

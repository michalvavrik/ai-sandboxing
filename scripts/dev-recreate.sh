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
export DEV_PR_NUMBER=$(_devrc_env DEV_PR_NUMBER)
export DEV_ISSUE_NUMBER=$(_devrc_env DEV_ISSUE_NUMBER)
export DEV_FORK_ORG=$(_devrc_env DEV_FORK_ORG)
export DEV_BRANCH_NAME=$(_devrc_env DEV_BRANCH_NAME)

echo "Recreating container '${_devrc_name}' (template: ${_devrc_template_key})"
_dev_lock_shared

# Ensure running for SSH access
if ! _dev_container_running "$_devrc_name"; then
    _dev_ensure_proxy
    podman start "$_devrc_name" >/dev/null
    sleep 3
fi
_dev_update_ssh_config "$_devrc_name"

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
    # Push workspace via git (same as dev see squash logic)
    echo "Pushing workspace to ${_devrc_branch}..."
    _dev_sync_workspace "$_devrc_name" "$_devrc_branch"
fi

# Save Claude session and review history (small — scp is fine)
readonly _devrc_staging="/tmp/dev-recreate-${_devrc_name}"
rm -rf "$_devrc_staging"
mkdir -p "$_devrc_staging"
if _dev_ssh_cmd "$_devrc_name" "test -d /home/dev/.claude/projects" 2>/dev/null; then
    echo "Saving Claude session..."
    DEV_LAST_CONTAINER="$_devrc_name" "${DEV_SCRIPTS_DIR}/dev-cpout.sh" --to "$_devrc_staging" /home/dev/.claude/projects
fi
if _dev_ssh_cmd "$_devrc_name" "test -d /home/dev/.gemini" 2>/dev/null; then
    echo "Saving agy sessions..."
    DEV_LAST_CONTAINER="$_devrc_name" "${DEV_SCRIPTS_DIR}/dev-cpout.sh" --to "$_devrc_staging" /home/dev/.gemini
fi
# (a study workspace's .reviews is in its tarball)
if [[ "$_devrc_study" != true ]] && _dev_ssh_cmd "$_devrc_name" "test -d /workspace/.reviews" 2>/dev/null; then
    echo "Saving review history..."
    DEV_LAST_CONTAINER="$_devrc_name" "${DEV_SCRIPTS_DIR}/dev-cpout.sh" --to "$_devrc_staging" /workspace/.reviews
fi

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

    # Move branch out of dev-auto/name/* before delete cleans it up
    readonly _devrc_repo="${_devrc_template_key#*/}"
    readonly _devrc_remote="git@github.com:${DEV_AUTOMATION_USER}/${_devrc_repo}.git"
    readonly _devrc_git_ssh="$(_dev_git_ssh)"
    readonly _devrc_tmp_branch="dev-recreate/${_devrc_name}"
    GIT_SSH_COMMAND="$_devrc_git_ssh" \
        git push "$_devrc_remote" "refs/heads/${_devrc_branch}:refs/heads/${_devrc_tmp_branch}" 2>/dev/null
fi

# Delete old container (cleans up dev-auto/name/* branches, revokes OAuth, removes disks)
# Skip lifecycle branch cleanup — we're preserving the workspace
DEV_SKIP_BRANCH_CLEANUP=1 "${DEV_SCRIPTS_DIR}/dev-delete.sh" "$_devrc_name"

if [[ "$_devrc_study" != true ]]; then
    # Restore branch and clean up temp
    GIT_SSH_COMMAND="$_devrc_git_ssh" \
        git push "$_devrc_remote" "refs/heads/${_devrc_tmp_branch}:refs/heads/${_devrc_branch}" 2>/dev/null
    GIT_SSH_COMMAND="$_devrc_git_ssh" \
        git push "$_devrc_remote" --delete "refs/heads/${_devrc_tmp_branch}" 2>/dev/null || true

    # The fresh container checks the branch out
    export DEV_FORK_ORG="$DEV_AUTOMATION_USER"
    export DEV_BRANCH_NAME="$_devrc_branch"
fi

# Create fresh container with same metadata and enter
_dev_create_container "$_devrc_name" "$_devrc_template_key"
if [[ -n "${_devrc_shown:-}" ]]; then
    _dev_record_shown "$_devrc_src" "$_devrc_name" "$_devrc_shown"
fi

# Restore saved data if any
if [[ -d "$_devrc_staging/projects" || -d "$_devrc_staging/.reviews" || -d "$_devrc_staging/.gemini" || -n "$_devrc_saved" ]]; then
    podman start "$_devrc_name" >/dev/null
    _dev_update_ssh_config "$_devrc_name"
    echo "Waiting for SSH..."
    _devrc_wait=0
    while ! ssh -q -o ConnectTimeout=1 -o BatchMode=yes "$_devrc_name" true &>/dev/null && (( _devrc_wait < 60 )); do
        sleep 2; _devrc_wait=$((_devrc_wait + 2))
    done
    if [[ -d "$_devrc_staging/projects" ]]; then
        echo "Restoring Claude session..."
        DEV_LAST_CONTAINER="$_devrc_name" "${DEV_SCRIPTS_DIR}/dev-cp.sh" --to /home/dev/.claude "$_devrc_staging/projects"
    fi
    if [[ -d "$_devrc_staging/.gemini" ]]; then
        echo "Restoring agy sessions..."
        DEV_LAST_CONTAINER="$_devrc_name" "${DEV_SCRIPTS_DIR}/dev-cp.sh" --to /home/dev "$_devrc_staging/.gemini"
    fi
    if [[ -d "$_devrc_staging/.reviews" ]]; then
        echo "Restoring review history..."
        DEV_LAST_CONTAINER="$_devrc_name" "${DEV_SCRIPTS_DIR}/dev-cp.sh" --to /workspace "$_devrc_staging/.reviews"
        _dev_ssh_cmd "$_devrc_name" "grep -qxF '.reviews' /workspace/.git/info/exclude 2>/dev/null || echo '.reviews' >> /workspace/.git/info/exclude"
    fi
    if [[ -n "$_devrc_saved" ]]; then
        echo "Restoring workspace..."
        _dev_ssh_cmd "$_devrc_name" "tar -C /workspace -xzf -" < "$_devrc_saved"
    fi
    rm -rf "$_devrc_staging"
    echo "Entering container '${_devrc_name}'..."
    _dev_lock_release
    _dev_ssh_cmd "$_devrc_name"
else
    rm -rf "$_devrc_staging"
    echo "Entering container '${_devrc_name}'..."
    _dev_lock_release
    exec podman start -ai "$_devrc_name"
fi

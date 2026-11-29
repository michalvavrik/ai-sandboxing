#!/bin/bash
set -euo pipefail
source "$(dirname "$(readlink -f "$0")")/dev-common.sh"

_devlocal_template_key=$(_dev_detect_template_from_cwd) || true

# Enter the container — or, for a caller that runs something in it itself
# (dev review ., DEV_SKIP_ENTER=1), just start it and wait until SSH answers.
_devlocal_start() {
    if [[ "${DEV_SKIP_ENTER:-}" == "1" ]]; then
        echo "Starting container '${_devlocal_name}'..."
        _dev_ensure_proxy "$_devlocal_name"
        podman start "$_devlocal_name" >/dev/null
        _dev_update_ssh_config "$_devlocal_name"
        if ! _dev_wait_ssh "$_devlocal_name"; then
            echo "Error: container '${_devlocal_name}' did not become reachable via SSH in time" >&2
            exit 1
        fi
        exit 0
    fi
    echo "Entering container '${_devlocal_name}'..."
    _dev_console "$_devlocal_name"
}

# Study directory: no git, nothing to push — the container reads the directory
# live (read-only at /workspace/<subject>). Its container is named after the
# template (study/psychology -> psychology).
if [[ -n "$_devlocal_template_key" ]] && _dev_template_is_study "$_devlocal_template_key"; then
    _devlocal_name="${_devlocal_template_key#*/}"
    echo "Study project: ${_devlocal_template_key}"
    echo "Container: ${_devlocal_name}"
    _dev_remember_container "$_devlocal_name"
    if _dev_container_exists "$_devlocal_name"; then
        [[ "${DEV_SKIP_ENTER:-}" == "1" ]] && exit 0
        exec "${DEV_SCRIPTS_DIR}/dev-enter.sh" "$_devlocal_name"
    fi
    _dev_lock_shared
    _dev_create_container "$_devlocal_name" "$_devlocal_template_key"
    _dev_lock_release
    _devlocal_start
fi

if ! git rev-parse --is-inside-work-tree &>/dev/null; then
    echo "Error: not inside a git repository" >&2
    exit 1
fi

if [[ -z "$_devlocal_template_key" ]]; then
    echo "Error: no project template matches the current directory" >&2
    echo "Add a template to configs/project-templates.conf or use 'dev new <name>' instead." >&2
    exit 1
fi

_devlocal_repo="${_devlocal_template_key#*/}"

_devlocal_branch=$(git branch --show-current 2>/dev/null)
if [[ -z "$_devlocal_branch" ]]; then
    echo "Error: detached HEAD — check out a branch first" >&2
    exit 1
fi

_devlocal_name=$(_dev_branch_to_container_name "$_devlocal_branch" "$_devlocal_repo")

readonly _devlocal_name
_dev_lock_shared
readonly _devlocal_push_branch="dev-auto/${_devlocal_name}/main"
_devlocal_src_dir=$(git rev-parse --show-toplevel)

echo "Project: ${_devlocal_template_key}"
echo "Branch: ${_devlocal_branch}"
echo "Container: ${_devlocal_name}"
_dev_remember_container "$_devlocal_name"

_devlocal_had_wip=false
if [[ -n "$(git status --porcelain 2>/dev/null)" ]]; then
    echo "Including uncommitted changes..."
    git add -A
    git commit --quiet -m "WIP" --no-verify
    _devlocal_had_wip=true
fi

# Copies the branch to the automation fork with issue/PR references removed
# from commit messages; the host branch itself is not changed.
_dev_push_to_container_branch "$_devlocal_src_dir" "$_devlocal_name" HEAD "$_devlocal_repo" || {
        if [[ "$_devlocal_had_wip" == true ]]; then
            git reset --quiet HEAD~1
        fi
        exit 1
    }

if [[ "$_devlocal_had_wip" == true ]]; then
    git reset --quiet HEAD~1
fi

# Existing container — refresh and re-enter
if _dev_container_exists "$_devlocal_name"; then
    _dev_ensure_proxy "$_devlocal_name"

    if ! _dev_container_running "$_devlocal_name"; then
        podman start "$_devlocal_name"
        sleep 3
    fi

    _dev_update_ssh_config "$_devlocal_name"

    echo "Refreshing container..."
    _dev_ssh_cmd "$_devlocal_name" \
        "cd /workspace && git fetch origin ${_devlocal_push_branch} && git checkout -B '${_devlocal_push_branch}' FETCH_HEAD"
    _dev_record_shown "$_devlocal_src_dir" "$_devlocal_name" "$_DEV_PUSHED_HEAD"
    _dev_write_base "$_devlocal_name" "$_DEV_PUSHED_BASE"

    _dev_lock_release
    [[ "${DEV_SKIP_ENTER:-}" == "1" ]] || _dev_ssh_cmd "$_devlocal_name"
    exit 0
fi

# New container
export DEV_FORK_ORG="$DEV_AUTOMATION_USER"
export DEV_BRANCH_NAME="$_devlocal_push_branch"
export DEV_BASE_COMMIT="$_DEV_PUSHED_BASE"
if [[ ! "$_devlocal_branch" =~ ^dev-auto/ ]]; then
    export DEV_ORIGINAL_BRANCH="$_devlocal_branch"
fi

_dev_create_container "$_devlocal_name" "$_devlocal_template_key"
_dev_record_shown "$_devlocal_src_dir" "$_devlocal_name" "$_DEV_PUSHED_HEAD"

_dev_lock_release
_devlocal_start

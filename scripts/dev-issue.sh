#!/bin/bash
set -euo pipefail
source "$(dirname "$(readlink -f "$0")")/dev-common.sh"

_devissue_url="${1:?'Usage: dev-issue.sh <github-url-or-issue-number>'}"

# A bare number is an issue in the current directory's project.
if [[ "$_devissue_url" =~ ^[0-9]+$ ]]; then
    _devissue_cwd_key=$(_dev_detect_template_from_cwd 2>/dev/null) || _devissue_cwd_key=""
    if [[ -z "$_devissue_cwd_key" ]]; then
        echo "Error: 'dev ${_devissue_url}' needs a project directory; no template matches $(pwd)" >&2
        exit 1
    fi
    _devissue_url="https://github.com/${_devissue_cwd_key}/issues/${_devissue_url}"
fi
readonly _devissue_url

if ! _dev_parse_github_url "$_devissue_url"; then
    echo "Error: could not parse GitHub URL" >&2
    echo "Expected: https://github.com/{org}/{repo}/{issues|pull}/{number}" >&2
    echo "      or: https://github.com/{org}/{repo}/tree/{branch}" >&2
    exit 1
fi
readonly _devissue_org="$_DEV_URL_ORG"
readonly _devissue_repo="$_DEV_URL_REPO"
readonly _devissue_type="$_DEV_URL_TYPE"
readonly _devissue_number="$_DEV_URL_NUMBER"
readonly _devissue_branch="$_DEV_URL_BRANCH"

# Resolve template key — for known user accounts, match by repo name
if [[ "$_devissue_type" == "tree" ]]; then
    _devissue_template_key=""
    if [[ "$_devissue_org" == "$DEV_AUTOMATION_USER" || "$_devissue_org" == "$DEV_GHCR_USER" ]]; then
        _devissue_template_key=$(_dev_find_template_key_by_repo "$_devissue_repo") || true
    fi
    readonly _devissue_template_key="${_devissue_template_key:-${_devissue_org}/${_devissue_repo}}"
    readonly _devissue_name=$(_dev_branch_to_container_name "$_devissue_branch" "$_devissue_repo")

    # For in-review branches from user's org, update local branch from remote
    if [[ ("$_devissue_org" == "$DEV_AUTOMATION_USER" || "$_devissue_org" == "$DEV_GHCR_USER") \
          && "$_devissue_branch" =~ ^in-review/ ]]; then
        _devissue_src_dir=$(_dev_resolve_src_dir "$_devissue_template_key" 2>/dev/null) || true
        if [[ -n "$_devissue_src_dir" ]]; then
            if git -C "$_devissue_src_dir" rev-parse --verify "$_devissue_branch" &>/dev/null; then
                _dev_backup_and_delete_branch "$_devissue_src_dir" "$_devissue_branch"
            fi
            echo "Fetching ${_devissue_branch} from ${_devissue_org}/${_devissue_repo}..."
            git -C "$_devissue_src_dir" fetch "https://github.com/${_devissue_org}/${_devissue_repo}.git" "$_devissue_branch" 2>/dev/null || true
            git -C "$_devissue_src_dir" checkout -B "$_devissue_branch" FETCH_HEAD 2>/dev/null || true
        fi
    fi

    echo "Branch ${_devissue_branch} in ${_devissue_org}/${_devissue_repo} (template: ${_devissue_template_key})"
else
    readonly _devissue_template_key="${_devissue_org}/${_devissue_repo}"
    if [[ "$_devissue_type" == "pull" ]]; then
        readonly _devissue_name="${_devissue_repo}-pr-${_devissue_number}"
    else
        readonly _devissue_name="${_devissue_repo}-${_devissue_number}"
    fi
    echo "${_devissue_type^} #${_devissue_number} in ${_devissue_template_key}"
fi

echo "Container: ${_devissue_name}"
_dev_remember_container "$_devissue_name"
_dev_lock_shared

# Existing container — refresh and re-enter
if _dev_container_exists "$_devissue_name"; then
    _dev_ensure_proxy "$_devissue_name"

    if ! _dev_container_running "$_devissue_name"; then
        podman start "$_devissue_name"
        sleep 3
    fi

    _dev_update_ssh_config "$_devissue_name"

    # Commits fetched from GitHub get their messages sanitized right after the
    # checkout (same shell command, before anything can push them), so that no
    # issue/PR reference ever reaches the automation fork.
    scp -q "${DEV_SCRIPTS_DIR}/dev-git-sanitize.sh" "${_devissue_name}:/tmp/dev-git-sanitize.sh"
    if [[ "$_devissue_type" == "pull" ]]; then
        _devissue_commits=$(_dev_pr_commits "$_devissue_template_key" "$_devissue_number" | tr '\n' ' ')
        if [[ -z "${_devissue_commits// /}" ]]; then
            echo "Error: could not list the commits of PR #${_devissue_number} (gh pr view); not refreshing" >&2
            exit 1
        fi
        echo "Refreshing PR #${_devissue_number}..."
        _dev_ssh_cmd "$_devissue_name" \
            "cd /workspace && gh pr checkout -f ${_devissue_number} --repo ${_devissue_template_key} && _new=\$(bash /tmp/dev-git-sanitize.sh HEAD ${_devissue_commits}) && git reset -q --soft \"\$_new\" && _pr=\$(git branch --show-current) && git checkout -B 'dev-auto/${_devissue_name}/main' && [ \"\$_pr\" != 'dev-auto/${_devissue_name}/main' ] && git branch -D \"\$_pr\" 2>/dev/null; true"
    elif [[ "$_devissue_type" == "tree" ]]; then
        _devissue_commits=""
        if [[ "$_devissue_org" != "$DEV_AUTOMATION_USER" ]]; then
            _devissue_commits=$(_dev_fork_branch_commits "$_devissue_template_key" "$_devissue_org" "$_devissue_branch" | tr '\n' ' ')
            if [[ -z "${_devissue_commits// /}" ]]; then
                echo "Error: could not list the commits of ${_devissue_org}:${_devissue_branch} (gh api compare); not refreshing" >&2
                exit 1
            fi
        fi
        echo "Refreshing branch ${_devissue_branch}..."
        _dev_ssh_cmd "$_devissue_name" \
            "cd /workspace && git fetch https://github.com/${_devissue_org}/${_devissue_repo}.git ${_devissue_branch} && git checkout -B 'dev-auto/${_devissue_name}/main' FETCH_HEAD && _new=\$(bash /tmp/dev-git-sanitize.sh HEAD ${_devissue_commits}) && git reset -q --soft \"\$_new\""
    fi
    # The container's branch is now GitHub's, not what dev show gave it.
    if [[ "$_devissue_type" == "pull" || "$_devissue_type" == "tree" ]]; then
        _dev_forget_shown "$(_dev_resolve_src_dir "$_devissue_template_key" 2>/dev/null || true)" "$_devissue_name"
    fi

    _dev_lock_release
    [[ "${DEV_SKIP_ENTER:-}" != "1" ]] && _dev_ssh_cmd "$_devissue_name"
    exit 0
fi

# New container — pass context via env, entrypoint handles checkout
if [[ "$_devissue_type" == "pull" ]]; then
    export DEV_PR_NUMBER="$_devissue_number"
    # One gh call feeds both the head-branch handling and the dev-subject label
    # (the PR title) that titles the terminal tab while you use the container.
    _devissue_pr_json=$(gh pr view "$_devissue_number" --repo "$_devissue_template_key" \
        --json headRefName,headRepositoryOwner,title 2>/dev/null) || _devissue_pr_json=""
    _devissue_head=$(printf '%s' "$_devissue_pr_json" \
        | jq -r '"\(.headRepositoryOwner.login) \(.headRefName)"' 2>/dev/null) || true
    export DEV_SUBJECT=$(printf '%s' "$_devissue_pr_json" | jq -r '.title // empty' 2>/dev/null) || true
    _devissue_head_ref="${_devissue_head#* }"
    _devissue_head_owner="${_devissue_head%% *}"
    if [[ -n "$_devissue_head_ref" ]]; then
        export DEV_ORIGINAL_BRANCH="$_devissue_head_ref"
    fi
    # Your own PR (head on your fork): make sure the host has its in-review/*
    # branch, so `dev merge` / `dev squash` extend the real PR commits.
    if [[ "$_devissue_head_owner" == "$DEV_GHCR_USER" && "$_devissue_head_ref" == in-review/* ]]; then
        _devissue_src_dir=$(_dev_resolve_src_dir "$_devissue_template_key" 2>/dev/null) || true
        if [[ -n "$_devissue_src_dir" ]] && ! git -C "$_devissue_src_dir" rev-parse -q --verify "refs/heads/${_devissue_head_ref}" >/dev/null; then
            echo "Fetching ${_devissue_head_ref} from ${DEV_GHCR_USER}/${_devissue_repo} (the PR's branch)..."
            git -C "$_devissue_src_dir" fetch -q "https://github.com/${DEV_GHCR_USER}/${_devissue_repo}.git" \
                "refs/heads/${_devissue_head_ref}:refs/heads/${_devissue_head_ref}" 2>/dev/null \
                || echo "WARNING: could not fetch ${_devissue_head_ref}" >&2
        fi
    fi
elif [[ "$_devissue_type" == "tree" ]]; then
    export DEV_FORK_ORG="$_devissue_org"
    export DEV_BRANCH_NAME="$_devissue_branch"
else
    export DEV_ISSUE_NUMBER="$_devissue_number"
fi

_dev_create_container "$_devissue_name" "$_devissue_template_key"

if [[ "${DEV_SKIP_ENTER:-}" == "1" ]]; then
    echo "Starting container '${_devissue_name}'..."
    _dev_ensure_proxy "$_devissue_name"
    podman start "$_devissue_name" >/dev/null
    sleep 3
    _dev_update_ssh_config "$_devissue_name"
    _devissue_wait=0
    while ! ssh -q -o ConnectTimeout=1 -o BatchMode=yes "$_devissue_name" true &>/dev/null && (( _devissue_wait < 120 )); do
        sleep 2; _devissue_wait=$((_devissue_wait + 2))
    done
    if ! ssh -q -o ConnectTimeout=1 -o BatchMode=yes "$_devissue_name" true &>/dev/null; then
        echo "Error: SSH not ready after 120s" >&2
        _dev_ssh_unreachable_hint "$_devissue_name" >&2
        exit 1
    fi
else
    echo "Entering container '${_devissue_name}'..."
    _dev_lock_release
    _dev_console "$_devissue_name"
fi

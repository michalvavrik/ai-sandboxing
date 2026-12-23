#!/bin/bash
# dev pr <subcommand> — pull-request workflows driven from a container.
#
#   resolve <pr-url|number|.> [--context "..."]
#       Create a container and have an agent resolve the PR's merge conflicts by
#       rebasing it onto the latest upstream base, after analysing the PR and the
#       upstream changes since it forked. The result stays in the container for
#       review. `.` resolves the current project's checked-out branch (its issue
#       number, taken from the branch name, gives the agent context).
#   push [--keep] [name]
#       Rebuild the resolved branch under your host git identity (no AI co-author),
#       restoring the original commit messages, and force-push it to your PR's head
#       branch on your fork. Then delete the container (--keep leaves it).
#   open [name]
#       Open the backport PR from a backport container (deterministic, no agent).
#       The commit keeps the original author, with you as the committer.
#   list
#       List the open PRs you authored for the current project.
#
# Everything here is deterministic host-side git/gh; the only agent runs inside the
# container during `resolve`.
set -euo pipefail
source "$(dirname "$(readlink -f "$0")")/dev-common.sh"

_devpr_usage() {
    cat <<'EOF'
Usage: dev pr <subcommand>
  resolve <pr-url|number|.> [--context "..."]   resolve a PR's merge conflicts with an agent
  push [--keep] [name]                          rebuild as you, force-push to your PR, delete the container
  open [name]                                   open the backport PR from a backport container
  list                                          list the open PRs you authored for the current project
EOF
}

# ── dev pr open (backport PR opener) ──────────────────────────────────────────
# Print the message of the backport commit: <title>, the bodies of the container's
# commits in <range>, the commits they were cherry-picked from (<merge_commit> when
# they name none) and your sign-off. <issue> is the URL of the issue the original PR
# closes, or empty. With <closes> "yes" the message always links it.
# Usage: _devpr_commit_message <src_dir> <range> <title> <repo_key> <issue> <closes> <merge_commit>
_devpr_commit_message() {
    local _src="$1" _range="$2" _title="$3" _key="$4" _issue="$5" _closes="$6" _merge_commit="$7"
    local _name _email _sign _body _picks
    local _pick_re='^[[:space:]]*\(?cherry[ -]picked from commit '
    _name=$(git -C "$_src" config user.name) || true
    _email=$(git -C "$_src" config user.email) || true
    _sign="Signed-off-by: ${_name} <${_email}>"
    # A cherry-pick committed without an editor keeps its "# Conflicts:" comment.
    _body=$(git -C "$_src" log --reverse --format='%b%n' "$_range" \
        | sed -E '/^[[:space:]]*co-authored-by:/Id' \
        | _dev_drop_automation -e "$DEV_AUTOMATION_USER" \
        | git -C "$_src" stripspace --strip-comments)
    if [[ -n "$_issue" ]]; then
        # Restore the issue link that dev-git-sanitize.sh turned into text.
        _body=$(sed -E "s#(${_key} )?\bissue ${_issue##*/}\b#${_issue}#g" <<< "$_body")
    fi
    _picks=$(grep -iE "$_pick_re" <<< "$_body") || _picks="(cherry picked from commit ${_merge_commit})"
    {
        printf '%s\n\n' "$_title"
        # GitHub's merge commits repeat the PR title in their body.
        grep -viE "$_pick_re" <<< "$_body" | grep -vxF -e "$_sign" -e "${_title#\[*\] }" || true
        if [[ "$_closes" == "yes" && -n "$_issue" && ! "$_body" =~ "$_issue"([^0-9]|$) ]]; then
            printf '\ncloses: %s\n' "$_issue"
        fi
        printf '\n%s\n%s\n' "$_picks" "$_sign"
    } | git stripspace
}

_devpr_open() {
    local _devpr_name_arg="" _devpr_arg
    for _devpr_arg in "$@"; do
        case "$_devpr_arg" in
            --help|-h) echo "Usage: dev pr open [name]"; return 0 ;;
            -*) echo "dev pr open: unknown option '${_devpr_arg}'" >&2; return 1 ;;
            *) _devpr_name_arg="$_devpr_arg" ;;
        esac
    done

    local _devpr_name
    _devpr_name=$(_dev_resolve_project_container "$_devpr_name_arg") || return 1

    # Backport containers only (dev backport sets the dev-backport-pr label).
    local _devpr_pr
    _devpr_pr=$(_dev_container_label "$_devpr_name" "dev-backport-pr")
    if [[ -z "$_devpr_pr" ]]; then
        echo "Error: '${_devpr_name}' is not a backport container (dev pr open handles backports only)" >&2
        return 1
    fi
    local _devpr_source_url _devpr_branch _devpr_version _devpr_issue
    _devpr_source_url=$(_dev_container_label "$_devpr_name" "dev-backport-source-url")
    _devpr_branch=$(_dev_container_label "$_devpr_name" "dev-backport-branch")
    _devpr_version=$(_dev_container_label "$_devpr_name" "dev-backport-target")
    _devpr_issue=$(_dev_container_label "$_devpr_name" "dev-backport-issue")

    local _devpr_key
    _devpr_key=$(_dev_container_template_key "$_devpr_name")
    if [[ -z "$_devpr_key" ]]; then
        echo "Error: could not determine the project of '${_devpr_name}'" >&2
        return 1
    fi
    local _devpr_repo _devpr_src
    _devpr_repo="${_devpr_key#*/}"
    _devpr_src=$(_dev_resolve_src_dir "$_devpr_key") || {
        echo "Error: source directory not found for '${_devpr_key}'" >&2
        return 1
    }

    # backport.conf decides whether the PR body gets a "closes" line.
    local _devpr_closes="no" _devpr_row
    if _devpr_row=$(_dev_backport_row "$_devpr_key"); then
        IFS='|' read -r _ _ _ _devpr_closes <<< "$_devpr_row"
    fi

    if ! git -C "$_devpr_src" remote get-url "$DEV_GHCR_USER" &>/dev/null; then
        echo "Error: ${_devpr_src} has no git remote '${DEV_GHCR_USER}' (your fork) to push the PR branch to" >&2
        return 1
    fi

    # gh opens the PR as the account it is logged in as.
    local _devpr_login
    _devpr_login=$(gh api user --jq .login 2>/dev/null) || _devpr_login=""
    if [[ "${_devpr_login,,}" != "${DEV_GHCR_USER,,}" ]]; then
        echo "Error: gh is logged in as '${_devpr_login:-nobody}', but ${DEV_GHCR_USER} must open the PR (see gh auth switch)" >&2
        return 1
    fi

    _dev_ensure_running "$_devpr_name"

    # Bring the container's ported change to the host (container pushes to the
    # automation fork, the host fetches it).
    local _devpr_agent_branch="dev-auto/${_devpr_name}/main"
    echo "Fetching the ported change from '${_devpr_name}'..."
    if ! _dev_sync_workspace "$_devpr_name" "$_devpr_agent_branch"; then
        echo "Error: could not sync the container's workspace" >&2
        _dev_stop_if_was_stopped "$_devpr_name"
        return 1
    fi
    _dev_ensure_automation_remote "$_devpr_src" "$_devpr_repo"
    git -C "$_devpr_src" fetch "$DEV_AUTOMATION_REMOTE" "$_devpr_agent_branch"
    local _devpr_tip _devpr_tree
    _devpr_tip=$(git -C "$_devpr_src" rev-parse --verify 'FETCH_HEAD^{commit}')
    _devpr_tree=$(git -C "$_devpr_src" rev-parse --verify "${_devpr_tip}^{tree}")

    # Parent = the maintenance-branch commit the agent worked from (.base), an ancestor
    # of the fetched change, so the PR's diff is exactly the backport.
    local _devpr_base
    _devpr_base=$(_dev_ssh_cmd "$_devpr_name" "cat /workspace/.base 2>/dev/null" </dev/null 2>/dev/null | tr -d '[:space:]') || _devpr_base=""
    _dev_stop_if_was_stopped "$_devpr_name"
    if [[ ! "$_devpr_base" =~ ^[0-9a-f]{40}$ ]] || ! git -C "$_devpr_src" cat-file -e "${_devpr_base}^{commit}" 2>/dev/null; then
        echo "Error: could not determine the maintenance-branch base for the backport" >&2
        return 1
    fi

    if [[ "$_devpr_tree" == "$(git -C "$_devpr_src" rev-parse --verify "${_devpr_base}^{tree}")" ]]; then
        echo "Nothing to backport: the change is empty against ${_devpr_branch}." >&2
        return 1
    fi

    # Title and body from the original PR plus the project convention.
    local -a _devpr_meta=()
    mapfile -t _devpr_meta < <(gh pr view "$_devpr_pr" --repo "$_devpr_key" \
        --json title,mergeCommit --jq '.title, (.mergeCommit.oid // "")' 2>/dev/null)
    local _devpr_title="${_devpr_meta[0]:-}" _devpr_merge_commit="${_devpr_meta[1]:-}"
    if [[ -z "$_devpr_title" || -z "$_devpr_merge_commit" ]]; then
        echo "Error: could not read the title and merge commit of PR #${_devpr_pr} from ${_devpr_key}" >&2
        return 1
    fi
    # The author is that of the original PR's first commit, as when git squashes. The
    # container's commits do not tell: the agent may have committed as the automation account.
    local _devpr_authors _devpr_an _devpr_ae _devpr_adate _devpr_alogin
    _devpr_authors=$(gh api --paginate "repos/${_devpr_key}/pulls/${_devpr_pr}/commits?per_page=100" \
        --jq '.[] | [.commit.author.name, .commit.author.email, .commit.author.date, .author.login // ""] | join("\u001f")' \
        2>/dev/null) || _devpr_authors=""
    if [[ -z "$_devpr_authors" ]]; then
        echo "Error: could not read the commits of PR #${_devpr_pr} from ${_devpr_key}" >&2
        return 1
    fi
    IFS=$'\x1f' read -r _devpr_an _devpr_ae _devpr_adate _devpr_alogin \
        <<< "$(_dev_drop_automation -e "$DEV_AUTOMATION_USER" <<< "$_devpr_authors")"
    # Your own change gets your host identity, whatever address you used then.
    [[ "${_devpr_alogin,,}" != "${DEV_GHCR_USER,,}" ]] || _devpr_an=""
    local _devpr_full_title="[${_devpr_version}] ${_devpr_title}"
    local _devpr_body="* backports: ${_devpr_source_url}"
    if [[ "$_devpr_closes" == "yes" && -n "$_devpr_issue" ]]; then
        _devpr_body="${_devpr_body}
* closes: ${_devpr_issue}"
    fi

    # One commit by the original author, committed by you, no co-author, on the maintenance base.
    local _devpr_msgfile
    _devpr_msgfile=$(mktemp)
    trap 'rm -f "$_devpr_msgfile"' RETURN
    _devpr_commit_message "$_devpr_src" "${_devpr_base}..${_devpr_tip}" "$_devpr_full_title" \
        "$_devpr_key" "$_devpr_issue" "$_devpr_closes" "$_devpr_merge_commit" > "$_devpr_msgfile"
    local _devpr_commit
    _devpr_commit=$(_dev_commit_as_host --author "$_devpr_an" "$_devpr_ae" "$_devpr_src" "$_devpr_tree" \
        "$_devpr_msgfile" "$_devpr_adate" "$_devpr_base") || return 1

    local _devpr_pr_branch="backport-${_devpr_pr}-${_devpr_version}"
    echo "Pushing ${_devpr_pr_branch} to ${DEV_GHCR_USER}..."
    if ! git -C "$_devpr_src" push --force "$DEV_GHCR_USER" "${_devpr_commit}:refs/heads/${_devpr_pr_branch}"; then
        echo "Error: could not push ${_devpr_pr_branch} to ${DEV_GHCR_USER}" >&2
        return 1
    fi

    echo "Opening the backport PR against ${_devpr_branch}..."
    if ! gh pr create --repo "$_devpr_key" --base "$_devpr_branch" \
            --head "${DEV_GHCR_USER}:${_devpr_pr_branch}" \
            --title "$_devpr_full_title" --body "$_devpr_body"; then
        echo "Error: gh pr create failed (does the PR already exist? the branch is pushed, so you can open it by hand)" >&2
        return 1
    fi
}

# ── dev pr list ──────────────────────────────────────────────────────────────
_devpr_list() {
    local _key
    _key=$(_dev_detect_template_from_cwd) || {
        echo "Error: not inside a project's source directory (cd into it first)" >&2
        return 1
    }
    echo "Open PRs you authored in ${_key}:" >&2
    gh pr list --repo "$_key" --author "@me" --state open --limit 100 \
        --json number,title,mergeable \
        --template '{{range .}}{{printf "%-6v" .number}} {{.title}}{{if eq .mergeable "CONFLICTING"}}  ⚠ conflicting{{end}}{{"\n"}}{{end}}'
}

# ── dev pr resolve ───────────────────────────────────────────────────────────
# Run the resolve agent headless, then stop the container (its session persists
# on the bounded disk, so dev enter / dev review / dev pr push resume it).
_devres_run_agent() {
    local _name="$1"
    local _report="/workspace/.reviews/resolve/$(date +%Y%m%d-%H%M%S).md"
    local _session="/run/user/$(id -u)/dev-review-session-${_name}-claude"
    local _prompt
    _prompt="$(cat "${DEV_CONFIGS_DIR}/review-prompts/resolve.txt")

Write your report to ${_report} (this exact path)."
    echo "Running resolve agent in '${_name}'..."
    _dev_run_agent "$_name" claude "" "" "$_report" "$_session" "$_prompt" "resolve" || true
    _dev_ssh_cmd "$_name" sync </dev/null 2>/dev/null || true
    podman stop "$_name" >/dev/null 2>&1 || true
    _dev_maybe_stop_proxy "$_name" || true
    echo ""
    echo "Then:"
    echo "  dev pr push ${_name}      push as you to the PR and delete the container"
    echo "  dev review \"...\"          ask the resolve agent a follow-up"
    echo "  dev enter ${_name}        continue in the container (claude-resume)"
}

_devres_resolve() {
    local _target="" _ctx="" _a
    while (( $# )); do
        case "$1" in
            --context) _ctx="${2:-}"; shift 2 ;;
            --context=*) _ctx="${1#--context=}"; shift ;;
            --help|-h) echo "Usage: dev pr resolve <pr-url|number|.> [--context \"...\"]"; return 0 ;;
            -*) echo "dev pr resolve: unknown option '$1'" >&2; return 1 ;;
            *) _target="$1"; shift ;;
        esac
    done
    [[ -n "$_target" ]] || { echo "Usage: dev pr resolve <pr-url|number|.> [--context \"...\"]" >&2; return 1; }

    local _key _repo _src _mode="pr"
    local _pr="" _pr_url="" _head_ref="" _head_repo="" _base_ref="" _issue_url=""

    if [[ "$_target" == "." ]]; then
        _mode="local"
        _key=$(_dev_detect_template_from_cwd) || { echo "Error: not inside a project's source directory" >&2; return 1; }
    elif [[ "$_target" =~ ^[0-9]+$ ]]; then
        _key=$(_dev_detect_template_from_cwd) || {
            echo "Error: a bare PR number needs the project's source directory as cwd — pass the full PR URL otherwise" >&2
            return 1
        }
        _pr="$_target"
    elif _dev_parse_github_url "$_target"; then
        [[ "$_DEV_URL_TYPE" == "pull" ]] || { echo "Error: expected a pull-request URL, e.g. https://github.com/keycloak/keycloak/pull/12345" >&2; return 1; }
        _key="${_DEV_URL_ORG}/${_DEV_URL_REPO}"
        _pr="$_DEV_URL_NUMBER"
    else
        echo "Error: '${_target}' is not a PR URL, a PR number, or ." >&2
        return 1
    fi
    _repo="${_key#*/}"
    _src=$(_dev_resolve_src_dir "$_key") || { echo "Error: no source checkout found for ${_key}" >&2; return 1; }

    local _name
    if [[ "$_mode" == "pr" ]]; then
        local _meta _state
        _meta=$(gh pr view "$_pr" --repo "$_key" \
            --json state,title,headRefName,headRepositoryOwner,baseRefName,closingIssuesReferences 2>/dev/null) \
            || { echo "Error: could not read PR #${_pr} from ${_key} (gh pr view)" >&2; return 1; }
        _state=$(jq -r '.state' <<< "$_meta")
        [[ "$_state" == "OPEN" ]] || echo "WARNING: PR #${_pr} is ${_state}; resolving anyway." >&2
        _head_ref=$(jq -r '.headRefName // ""' <<< "$_meta")
        _head_repo=$(jq -r '.headRepositoryOwner.login // ""' <<< "$_meta")
        _base_ref=$(jq -r '.baseRefName // ""' <<< "$_meta")
        _issue_url=$(jq -r '.closingIssuesReferences[0].url // ""' <<< "$_meta")
        _pr_url="https://github.com/${_key}/pull/${_pr}"
        echo "Resolve PR #${_pr} ($(jq -r '.title' <<< "$_meta"))"
        if [[ -n "$_head_repo" && "$_head_repo" != "$DEV_GHCR_USER" ]]; then
            echo "WARNING: PR head is ${_head_repo}:${_head_ref}, not your fork (${DEV_GHCR_USER})." >&2
            echo "         'dev pr push' can only update a PR whose head is your fork." >&2
        fi
        _name="${_repo}-pr-${_pr}-resolve"
    else
        local _branch
        _branch=$(git -C "$_src" branch --show-current 2>/dev/null)
        [[ -n "$_branch" ]] || { echo "Error: ${_src} is on a detached HEAD — check out a branch first" >&2; return 1; }
        _base_ref=$(_dev_default_branch "$_src") || _base_ref="main"
        _head_ref="$_branch"
        _head_repo="$DEV_GHCR_USER"
        local _issue_num=""
        [[ "$_branch" =~ ([0-9]{2,}) ]] && _issue_num="${BASH_REMATCH[1]}"
        if [[ -n "$_issue_num" ]]; then
            _issue_url="https://github.com/${_key}/issues/${_issue_num}"
        elif [[ -z "$_ctx" ]]; then
            echo "Error: could not derive an issue number from branch '${_branch}'." >&2
            echo "       Pass --context \"what you are working on\" so the agent has context." >&2
            return 1
        fi
        local _existing
        _existing=$(gh pr list --repo "$_key" --head "$_branch" --state open --json number --jq '.[0].number // ""' 2>/dev/null) || _existing=""
        if [[ -n "$_existing" ]]; then
            _pr="$_existing"
            _pr_url="https://github.com/${_key}/pull/${_pr}"
            echo "Resolve local branch '${_branch}' (open PR #${_pr}; push will update it)"
        else
            echo "Resolve local branch '${_branch}' (no open PR; push will force-push to ${DEV_GHCR_USER})"
        fi
        _name="$(_dev_branch_to_container_name "$_branch" "$_repo")-mc"
        if (( ${#_name} > 40 )); then _name="${_name:0:40}"; _name="${_name%-}"; fi
    fi

    echo "Container: ${_name}"
    _dev_remember_container "$_name"
    _dev_lock_shared

    if _dev_container_exists "$_name"; then
        _dev_ensure_proxy "$_name"
        _dev_ensure_running "$_name"
        _dev_lock_release
        echo "Container '${_name}' already exists — entering it (its earlier resolve is kept)."
        [[ "${DEV_SKIP_ENTER:-}" == "1" ]] || _dev_ssh_cmd "$_name"
        return 0
    fi

    # Local mode: push the host's current branch into the container (like dev .).
    if [[ "$_mode" == "local" ]]; then
        local _had_wip=false
        if [[ -n "$(git -C "$_src" status --porcelain 2>/dev/null)" ]]; then
            echo "Including uncommitted changes..."
            git -C "$_src" add -A
            git -C "$_src" commit --quiet -m "WIP" --no-verify
            _had_wip=true
        fi
        if ! _dev_push_to_container_branch "$_src" "$_name" HEAD "$_repo"; then
            [[ "$_had_wip" == true ]] && git -C "$_src" reset --quiet HEAD~1
            _dev_lock_release
            return 1
        fi
        [[ "$_had_wip" == true ]] && git -C "$_src" reset --quiet HEAD~1
        export DEV_FORK_ORG="$DEV_AUTOMATION_USER"
        export DEV_BRANCH_NAME="dev-auto/${_name}/main"
        export DEV_BASE_COMMIT="$_DEV_PUSHED_BASE"
    fi

    export DEV_RESOLVE_MODE="$_mode"
    export DEV_RESOLVE_BASE_REF="$_base_ref"
    [[ -n "$_pr" ]]        && export DEV_RESOLVE_PR="$_pr"
    [[ -n "$_pr_url" ]]    && export DEV_RESOLVE_PR_URL="$_pr_url"
    [[ -n "$_head_ref" ]]  && export DEV_RESOLVE_HEAD_REF="$_head_ref"
    [[ -n "$_head_repo" ]] && export DEV_RESOLVE_HEAD_REPO="$_head_repo"
    [[ -n "$_issue_url" ]] && export DEV_RESOLVE_ISSUE_URL="$_issue_url"
    [[ -n "$_ctx" ]]       && export DEV_RESOLVE_CONTEXT="$_ctx"

    _dev_create_container "$_name" "$_key"

    echo "Starting container '${_name}'..."
    _dev_ensure_proxy "$_name"
    podman start "$_name" >/dev/null
    _dev_update_ssh_config "$_name"
    if ! _dev_wait_ssh "$_name"; then
        echo "Error: container '${_name}' did not become reachable via SSH in time" >&2
        _dev_lock_release
        return 1
    fi
    _dev_lock_release

    [[ "${DEV_SKIP_ENTER:-}" == "1" ]] && return 0
    _devres_run_agent "$_name"
}

# ── dev pr push ──────────────────────────────────────────────────────────────
_devpush_push() {
    local _name_arg="" _keep=false _a
    for _a in "$@"; do
        case "$_a" in
            --keep) _keep=true ;;
            --help|-h) echo "Usage: dev pr push [--keep] [name]"; return 0 ;;
            -*) echo "dev pr push: unknown option '$_a'" >&2; return 1 ;;
            *) _name_arg="$_a" ;;
        esac
    done

    # Resolved from anywhere (the container carries its own source dir in a label),
    # so push works wherever you reviewed, not only inside the project directory.
    local _name
    _name=$(_dev_resolve_name "$_name_arg") || return 1
    if ! _dev_container_exists "$_name"; then
        echo "Error: container '${_name}' does not exist" >&2
        return 1
    fi

    local _mode _pr _head_ref _head_repo _base_ref
    _mode=$(_dev_container_label "$_name" "dev-resolve-mode")
    if [[ -z "$_mode" ]]; then
        echo "Error: '${_name}' is not a merge-conflict-resolution container (use 'dev pr open' for a backport)" >&2
        return 1
    fi
    _pr=$(_dev_container_label "$_name" "dev-resolve-pr")
    _head_ref=$(_dev_container_label "$_name" "dev-resolve-head-ref")
    _head_repo=$(_dev_container_label "$_name" "dev-resolve-head-repo")
    _base_ref=$(_dev_container_label "$_name" "dev-resolve-base-ref")
    [[ -n "$_head_ref" ]] || { echo "Error: '${_name}' has no recorded head branch to push to" >&2; return 1; }

    local _key _repo _src
    _key=$(_dev_container_template_key "$_name")
    _repo="${_key#*/}"
    _src=$(_dev_resolve_src_dir "$_key") || { echo "Error: source directory not found for ${_key}" >&2; return 1; }

    if [[ -n "$_head_repo" && "$_head_repo" != "$DEV_GHCR_USER" ]]; then
        echo "Error: PR head is ${_head_repo}:${_head_ref}, not your fork (${DEV_GHCR_USER}); refusing to push" >&2
        return 1
    fi
    if ! git -C "$_src" remote get-url "$DEV_GHCR_USER" &>/dev/null; then
        echo "Error: ${_src} has no git remote '${DEV_GHCR_USER}' (your fork) to push to" >&2
        return 1
    fi
    local _un _ue
    _un=$(git -C "$_src" config user.name 2>/dev/null) || true
    _ue=$(git -C "$_src" config user.email 2>/dev/null) || true
    [[ -n "$_un" && -n "$_ue" ]] || { echo "Error: set git user.name and user.email in ${_src} first" >&2; return 1; }

    _dev_ensure_running "$_name"
    echo "Fetching the resolved branch from '${_name}'..."
    local _agent_branch="dev-auto/${_name}/main"
    if ! _dev_sync_workspace "$_name" "$_agent_branch"; then
        echo "Error: could not sync the container's workspace" >&2
        return 1
    fi
    _dev_ensure_automation_remote "$_src" "$_repo"
    git -C "$_src" fetch "$DEV_AUTOMATION_REMOTE" "$_agent_branch"
    local _tip
    _tip=$(git -C "$_src" rev-parse --verify 'FETCH_HEAD^{commit}') || { echo "Error: no resolved commit fetched" >&2; return 1; }

    if [[ "$(git -C "$_src" log -1 --format=%s "$_tip" 2>/dev/null)" == "WIP sync" ]]; then
        echo "Error: the container has uncommitted changes — the rebase looks unfinished." >&2
        echo "       Enter it (dev enter ${_name}), finish or clean up, then retry 'dev pr push'." >&2
        return 1
    fi

    [[ -n "$_base_ref" ]] || _base_ref=$(_dev_default_branch "$_src") || _base_ref="main"
    git -C "$_src" fetch -q origin "$_base_ref" 2>/dev/null || true

    # The PR's own commits after the rebase are everything on the resolved tip that
    # is not already on the base branch. Taking the range this way (not from a
    # recorded base) excludes any upstream commits the rebase landed on, so only the
    # PR's commits are rebuilt and pushed, whatever base the agent rebased onto.
    local -a _rebased=()
    mapfile -t _rebased < <(git -C "$_src" rev-list --reverse "$_tip" --not "origin/${_base_ref}")
    local _n=${#_rebased[@]}
    (( _n > 0 )) || { echo "Error: the resolved branch has no commits beyond ${_base_ref} — nothing to push" >&2; return 1; }
    (( _n <= 200 )) || { echo "Error: ${_n} commits are not on ${_base_ref}; refusing (is the branch rebased onto the right base?)" >&2; return 1; }
    local _parent
    _parent=$(git -C "$_src" rev-parse "${_rebased[0]}^") || { echo "Error: could not resolve the PR's base commit" >&2; return 1; }

    # Original commit messages, oldest first, one base64 blob per commit so e.g.
    # "Closes #123" survives and still auto-closes the issue. From the PR when
    # known, else the host's local branch of the same name (local, no PR).
    local -a _orig=()
    if [[ -n "$_pr" ]]; then
        # Not gh pr view: it moves the end of a title over 72 characters to the body.
        mapfile -t _orig < <(gh api --paginate "repos/${_key}/pulls/${_pr}/commits?per_page=100" \
            --jq '.[].commit.message | @base64' 2>/dev/null)
    elif git -C "$_src" rev-parse -q --verify "refs/heads/${_head_ref}" >/dev/null 2>&1; then
        mapfile -t _orig < <(git -C "$_src" rev-list --reverse "refs/heads/${_head_ref}" --not "origin/${_base_ref}" 2>/dev/null \
            | while read -r _c; do git -C "$_src" log -1 --format=%B "$_c" | base64 -w0; echo; done)
    fi
    local _use_orig=false
    if (( ${#_orig[@]} == _n )); then
        _use_orig=true
    else
        echo "Note: using the resolved branch's own commit messages (mapped ${#_orig[@]} original messages onto ${_n} commits)." >&2
    fi

    local _msgfile _i _tree _adate
    _msgfile=$(mktemp)
    trap 'rm -f "$_msgfile"' RETURN
    for (( _i = 0; _i < _n; _i++ )); do
        _tree=$(git -C "$_src" rev-parse "${_rebased[_i]}^{tree}")
        _adate=$(git -C "$_src" show -s --format=%aI "${_rebased[_i]}")
        if [[ "$_use_orig" == true ]]; then
            printf '%s' "${_orig[_i]}" | base64 -d > "$_msgfile"
        else
            git -C "$_src" log -1 --format=%B "${_rebased[_i]}" > "$_msgfile"
        fi
        # No AI co-authorship, regardless of what the in-container agent recorded.
        sed -i -E '/^[[:space:]]*[Cc]o-[Aa]uthored-[Bb]y:/d' "$_msgfile"
        _parent=$(_dev_commit_as_host "$_src" "$_tree" "$_msgfile" "$_adate" "$_parent") || return 1
    done
    local _new_tip="$_parent"

    echo "Force-pushing ${_head_ref} to ${DEV_GHCR_USER} as ${_un} <${_ue}> (no AI co-author)..."
    if ! git -C "$_src" push --force "$DEV_GHCR_USER" "${_new_tip}:refs/heads/${_head_ref}"; then
        echo "Error: could not force-push ${_head_ref} to ${DEV_GHCR_USER}" >&2
        return 1
    fi
    if [[ -n "$_pr" ]]; then
        echo "Updated PR: https://github.com/${_key}/pull/${_pr}"
    else
        echo "Pushed ${DEV_GHCR_USER}:${_head_ref} — open a PR when ready."
    fi

    if [[ "$_keep" == true ]]; then
        echo "Kept container '${_name}' (--keep). Delete it with 'dev delete ${_name}'."
    else
        echo "Deleting container '${_name}'..."
        DEV_SKIP_BRANCH_CLEANUP=1 "${DEV_SCRIPTS_DIR}/dev-delete.sh" --dont-sync "$_name" \
            || echo "WARNING: the push succeeded but deleting '${_name}' failed; remove it with 'dev delete ${_name}'" >&2
    fi
}

# ── dispatch ─────────────────────────────────────────────────────────────────
_devpr_cmd="${1:-}"
case "$_devpr_cmd" in
    resolve) shift; _devres_resolve "$@" ;;
    push)    shift; _devpush_push "$@" ;;
    open)    shift; _devpr_open "$@" ;;
    list)    shift; _devpr_list "$@" ;;
    --help|-h) _devpr_usage ;;
    "") _devpr_usage >&2; exit 1 ;;
    *) echo "dev pr: unknown subcommand '${_devpr_cmd}' (use: resolve, push, open, list)" >&2; _devpr_usage >&2; exit 1 ;;
esac

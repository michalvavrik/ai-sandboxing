#!/bin/bash
set -euo pipefail
source "$(dirname "$(readlink -f "$0")")/dev-common.sh"

_devdel_sync=true
_devdel_name_arg=""
for _devdel_arg in "$@"; do
    case "$_devdel_arg" in
        --dont-sync) _devdel_sync=false ;;
        --help|-h)
            echo "Usage: dev delete [--dont-sync] [name]"
            echo "Removes the container, its disks and its dev-auto/* branches. The workspace is first"
            echo "synced to the host branch dev-auto/<name>/main, which is backed up to your fork"
            echo "(backup/<feature>/dev-auto/<timestamp>, kept ${DEV_BACKUP_MAX_AGE_DAYS} days) before it is deleted."
            echo "in-review/* branches are not touched. --dont-sync skips the sync."
            echo "A PR-review container (a review of someone else's PR) skips the save and backup"
            echo "automatically: its workspace is disposable and your in-review/* work is untouched."
            echo "Its newest review is pushed to the ${DEV_REVIEWS_REPO} repo first, for the next push's reviewers."
            echo "The agents' session state is saved to the ${DEV_AGENT_STATE_REPO} repo first (dropped there if the linked issue/PR is already closed); 'dev state' recovers it."
            echo "A study container's workspace is saved to ${DEV_STUDY_SAVE_DIR}/<name>-<timestamp>-*.tar.gz"
            echo "instead (kept ${DEV_BACKUP_MAX_AGE_DAYS} days); --dont-sync skips that too."
            exit 0
            ;;
        -*) echo "dev delete: unknown option '${_devdel_arg}'" >&2; exit 1 ;;
        *) _devdel_name_arg="$_devdel_arg" ;;
    esac
done

_devdel_name=$(_dev_resolve_name "$_devdel_name_arg")
readonly _devdel_name

if ! _dev_container_exists "$_devdel_name"; then
    echo "Error: container '${_devdel_name}' does not exist" >&2
    exit 1
fi

_devdel_template_key=$(_dev_container_template_key "$_devdel_name")
_devdel_src_dir=""
[[ -n "$_devdel_template_key" ]] && _devdel_src_dir=$(_dev_resolve_src_dir "$_devdel_template_key" 2>/dev/null) || true
_devdel_study=false
_dev_container_is_study "$_devdel_name" && _devdel_study=true
# A review of someone else's PR has no state worth keeping: skip the save and backup.
_devdel_pr_review=false
_dev_container_is_pr_review "$_devdel_name" && _devdel_pr_review=true

# Save this PR's review to the previous-reviews repo before the container goes, so
# the next push's reviewers can build on it (host-side push, see
# _dev_review_store_push). No-op for non-PR-review containers; never blocks delete.
_dev_review_store_push "$_devdel_name" || true

# Save the agents' session state (transcripts, to-dos, memory) to the agent-state
# repo before the container goes — a plain delete otherwise loses it, since the
# /workspace auto-backup never holds it. When the linked issue/PR is already
# closed the state is obsolete, so drop it at once instead. Host-side, see
# _dev_agentstate_store_push. Skipped during dev recreate (it saves its own) and
# for study/PR-review containers; --dont-sync skips the save (but still drops an
# obsolete one).
if [[ "${DEV_SKIP_BRANCH_CLEANUP:-}" != "1" && "$_devdel_study" != true && "$_devdel_pr_review" != true ]]; then
    case "$(_dev_agentstate_linked_state "$_devdel_name")" in
        CLOSED|MERGED)
            _dev_agentstate_store_drop "$_devdel_name" || true
            ;;
        *)
            if [[ "$_devdel_sync" == true ]] && _dev_ensure_running "$_devdel_name"; then
                _dev_agentstate_store_push "$_devdel_name" --force || true
            fi
            ;;
    esac
fi

# A study container's workspace exists nowhere else (no git branch): save it
# to a tarball first, and do not delete when that fails (--dont-sync does).
# dev recreate saves it itself.
if [[ "$_devdel_study" == true && "$_devdel_sync" == true && "${DEV_SKIP_BRANCH_CLEANUP:-}" != "1" ]]; then
    if _dev_ensure_running "$_devdel_name" && _devdel_saved=$(_dev_study_save_workspace "$_devdel_name"); then
        echo "Saved the workspace to ${_devdel_saved} (kept ${DEV_BACKUP_MAX_AGE_DAYS} days)."
        # What dev see fetched for review: in the tarball now.
        rm -rf "${DEV_STUDY_SEE_DIR:?}/${_devdel_name}"
    else
        echo "Error: could not save the workspace of '${_devdel_name}' — not deleting it" >&2
        echo "('dev delete --dont-sync ${_devdel_name}' deletes it without saving)" >&2
        exit 1
    fi
fi

# Save the workspace to the host branch dev-auto/<name>/main before deleting
# (unless --dont-sync or recreate). It is backed up to your fork by the
# lifecycle cleanup below, so nothing is lost for DEV_BACKUP_MAX_AGE_DAYS.
if [[ "$_devdel_pr_review" == true && "${DEV_SKIP_BRANCH_CLEANUP:-}" != "1" ]]; then
    echo "PR review of #$(_dev_container_pr_number "$_devdel_name") — skipping workspace save and backup (in-review work, if any, is untouched)."
elif [[ "$_devdel_sync" == true && "${DEV_SKIP_BRANCH_CLEANUP:-}" != "1" && -n "$_devdel_src_dir" ]]; then
    _devdel_branch="dev-auto/${_devdel_name}/main"
    if _dev_ensure_running "$_devdel_name" \
        && _dev_sync_workspace "$_devdel_name" "$_devdel_branch" \
        && _dev_ensure_automation_remote "$_devdel_src_dir" "${_devdel_template_key#*/}" \
        && git -C "$_devdel_src_dir" fetch -q "$DEV_AUTOMATION_REMOTE" "$_devdel_branch"; then
        if [[ "$(git -C "$_devdel_src_dir" branch --show-current 2>/dev/null)" == "$_devdel_branch" ]]; then
            git -C "$_devdel_src_dir" reset -q --keep FETCH_HEAD \
                || echo "WARNING: ${_devdel_branch} is checked out with local changes in the way — left as is" >&2
        else
            git -C "$_devdel_src_dir" update-ref "refs/heads/${_devdel_branch}" FETCH_HEAD
        fi
        echo "Saved workspace to host branch ${_devdel_branch}."
    else
        echo "WARNING: could not save the workspace to ${_devdel_branch} — container state may be lost" >&2
    fi
fi

# Delete the container's branches on the automation fork (study containers
# have none) and on the host. Skipped during dev recreate
# (DEV_SKIP_BRANCH_CLEANUP=1): the new container has the same name and goes on
# with them, the auto-backup chain included.
if [[ -n "$_devdel_template_key" && "$_devdel_study" != true && "${DEV_SKIP_BRANCH_CLEANUP:-}" != "1" ]]; then
    _devdel_repo="${_devdel_template_key#*/}"
    _devdel_remote=$(_dev_automation_remote_url "$_devdel_repo")
    _devdel_refs=$(GIT_SSH_COMMAND="$(_dev_git_ssh)" \
        git ls-remote --refs "$_devdel_remote" "refs/heads/dev-auto/${_devdel_name}/*" 2>/dev/null \
        | awk '{print $2}') || true
    if [[ -n "$_devdel_refs" ]]; then
        # shellcheck disable=SC2086
        GIT_SSH_COMMAND="$(_dev_git_ssh)" \
            git push -q "$_devdel_remote" --delete $_devdel_refs 2>/dev/null \
            || echo "WARNING: could not delete dev-auto/${_devdel_name}/* on ${DEV_AUTOMATION_USER}/${_devdel_repo} ('dev sync' retries later)" >&2
    fi

    # Clean up local dev-auto/* branches; keep in-review/* if it exists.
    if [[ -n "$_devdel_src_dir" ]]; then
        _devdel_feature=$(_dev_container_name_to_feature "$_devdel_name" "$_devdel_repo")
        _devdel_has_ir=false
        git -C "$_devdel_src_dir" rev-parse --verify "in-review/${_devdel_feature}" &>/dev/null && _devdel_has_ir=true

        # Delete local dev-auto branches
        while read -r _devdel_da; do
            [[ -z "$_devdel_da" ]] && continue
            _devdel_da="${_devdel_da#\* }"
            _devdel_da="${_devdel_da## }"
            _dev_backup_and_delete_branch "$_devdel_src_dir" "$_devdel_da" "$_devdel_pr_review"
        done < <(git -C "$_devdel_src_dir" branch --list "dev-auto/${_devdel_name}/*" 2>/dev/null)
        _dev_forget_shown "$_devdel_src_dir" "$_devdel_name"

        if [[ "$_devdel_has_ir" == true ]]; then
            echo "Kept in-review/${_devdel_feature}."
        fi
    fi
fi

# Revoke Antigravity CLI OAuth token (read from bounded disk image via debugfs — works whether container is running or stopped)
_devdel_agy_disk="${DEV_DISK_DIR}/${_devdel_name}.img"
_devdel_agy_refresh=""
if [[ -f "$_devdel_agy_disk" ]]; then
    _devdel_agy_token_file=$(debugfs -R "cat home-upper/.gemini/antigravity-cli/antigravity-oauth-token" "$_devdel_agy_disk" 2>/dev/null) || true
    if [[ -n "$_devdel_agy_token_file" ]]; then
        _devdel_agy_refresh=$(echo "$_devdel_agy_token_file" | jq -r '.token.refresh_token // empty' 2>/dev/null) || true
    fi
fi

_devdel_agy_used=false
if [[ -f "$_devdel_agy_disk" ]]; then
    _devdel_agy_stat=$(debugfs -R "stat agy-used" "$_devdel_agy_disk" 2>&1) || true
    if echo "$_devdel_agy_stat" | grep -q "Type: regular"; then
        _devdel_agy_used=true
    fi
fi

if [[ -n "$_devdel_agy_refresh" ]]; then
    curl -sfo /dev/null -X POST "https://oauth2.googleapis.com/revoke?token=${_devdel_agy_refresh}" \
        -H "Content-Type: application/x-www-form-urlencoded" \
        && echo "Antigravity CLI OAuth token revoked." \
        || echo "WARNING: Failed to revoke Antigravity CLI token — revoke manually at myaccount.google.com/permissions" >&2
elif [[ "$_devdel_agy_used" == true ]]; then
    echo "WARNING: Antigravity CLI was used but no OAuth token found — it may have been deleted." >&2
    echo "         Revoke manually at: https://myaccount.google.com/permissions" >&2
fi

_dev_release_proxy_port "$_devdel_name"
podman rm -f "$_devdel_name"
_dev_remove_ssh_config "$_devdel_name"
_dev_forget_container "$_devdel_name"
echo "Container '${_devdel_name}' deleted."

# Remove bounded disk files
for _devdel_disk in "${DEV_DISK_DIR}/${_devdel_name}.img" "${DEV_DISK_DIR}/${_devdel_name}-podman.img"; do
    [[ -f "$_devdel_disk" ]] && rm -f "$_devdel_disk"
done
echo "Bounded disks removed."

# Clean orphaned disk files (no matching container)
for _devdel_img in "${DEV_DISK_DIR}/"*.img; do
    [[ -f "$_devdel_img" ]] || continue
    _devdel_cname="$(basename "$_devdel_img" .img)"
    _devdel_cname="${_devdel_cname%-podman}"
    if ! _dev_container_exists "$_devdel_cname"; then
        rm -f "$_devdel_img"
        echo "Cleaned orphaned disk: $(basename "$_devdel_img")"
    fi
done

podman image prune -f &>/dev/null &
# Not during dev recreate: the container comes back at once.
[[ "${DEV_SKIP_BRANCH_CLEANUP:-}" == "1" ]] || _dev_maybe_stop_proxy "$_devdel_name"

# Warn if images are using too much disk
_devdel_img_size=$(podman system df --format '{{.Size}}' 2>/dev/null | head -1)
_devdel_img_bytes=$(podman system df --format '{{.RawSize}}' 2>/dev/null | head -1) || true
if [[ -n "$_devdel_img_bytes" ]] && (( _devdel_img_bytes > 15000000000 )); then
    echo "WARNING: container images using ${_devdel_img_size}. Run 'podman image prune -a' to clean up (removes unused images)." >&2
fi

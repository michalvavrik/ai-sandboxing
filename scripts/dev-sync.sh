#!/bin/bash
set -euo pipefail
source "$(dirname "$(readlink -f "$0")")/dev-common.sh"

# ── Pull images and sources first ─────────────────────────────────────────────
"${DEV_SCRIPTS_DIR}/dev-pull.sh"

# ── Prune dead branches per source repo ───────────────────────────────────────
# Not while a container is being created or recreated (its branch would look
# orphaned for a moment); see DEV_CONTAINERS_LOCK in dev-common.sh.
exec 9>>"$DEV_CONTAINERS_LOCK"
if ! flock -n -x 9; then
    echo "A container is being created or recreated — skipping branch cleanup this time."
    exit 0
fi

_devsync_conf="${DEV_CONFIGS_DIR}/project-templates.conf"

while IFS='|' read -r _devsync_key _devsync_src _devsync_rest; do
    [[ "$_devsync_key" =~ ^[[:space:]]*# || -z "$_devsync_key" ]] && continue
    [[ "$_devsync_key" == "DEFAULT" ]] && continue
    [[ -z "$_devsync_src" ]] && continue
    # Study projects have no branches anywhere.
    _dev_has_profile "${_devsync_rest##*|}" "study" && continue
    _devsync_src_dir="$_devsync_src"
    [[ "$_devsync_src_dir" != /* ]] && _devsync_src_dir="${DEV_SOURCES_DIR}/${_devsync_src_dir}"
    [[ ! -d "$_devsync_src_dir/.git" ]] && continue

    _devsync_org="${_devsync_key%%/*}"
    _devsync_repo="${_devsync_key#*/}"

    echo "Syncing branches for ${_devsync_key}..."

    # ── 1. Delete dev-auto/* host branches where no container exists ──────
    _devsync_seen_containers=""
    while read -r _devsync_da_branch; do
        [[ -z "$_devsync_da_branch" ]] && continue
        _devsync_da_branch="${_devsync_da_branch#\* }"
        _devsync_da_branch="${_devsync_da_branch## }"
        [[ "$_devsync_da_branch" =~ ^dev-auto/([^/]+) ]] || continue
        _devsync_cname="${BASH_REMATCH[1]}"
        echo "$_devsync_seen_containers" | grep -qxF "$_devsync_cname" && continue
        _devsync_seen_containers="${_devsync_seen_containers}
${_devsync_cname}"
        if ! _dev_container_exists "$_devsync_cname"; then
            echo "  dev-auto/${_devsync_cname}/* — no container, deleting..."
            while read -r _devsync_sub; do
                _devsync_sub="${_devsync_sub#\* }"
                _devsync_sub="${_devsync_sub## }"
                [[ -z "$_devsync_sub" ]] && continue
                _dev_backup_and_delete_branch "$_devsync_src_dir" "$_devsync_sub"
            done < <(git -C "$_devsync_src_dir" branch --list "dev-auto/${_devsync_cname}/*" 2>/dev/null)
        fi
    done < <(git -C "$_devsync_src_dir" branch --list 'dev-auto/*' 2>/dev/null)
    # What dev show gave containers that no longer exist (see _dev_record_shown).
    while read -r _devsync_shown; do
        [[ -n "$_devsync_shown" ]] || continue
        _dev_container_exists "${_devsync_shown#refs/dev-shown/}" \
            || _dev_forget_shown "$_devsync_src_dir" "${_devsync_shown#refs/dev-shown/}"
    done < <(git -C "$_devsync_src_dir" for-each-ref --format='%(refname)' 'refs/dev-shown/' 2>/dev/null)

    # ── 2. Delete in-review/* with no open PR, once it has also gone stale ──
    # A fresh in-review/<feature> with no PR yet is active work you have not run
    # dev pr on, so keep it. Prune only once it has no open PR and no commit for
    # DEV_BACKUP_MAX_AGE_DAYS. The branch is backed up before deletion either way.
    _devsync_now=$(date +%s)
    _devsync_stale_age=$(( DEV_BACKUP_MAX_AGE_DAYS * 86400 ))
    while read -r _devsync_ir; do
        [[ -z "$_devsync_ir" ]] && continue
        _devsync_ir="${_devsync_ir#\* }"
        _devsync_ir="${_devsync_ir## }"

        _devsync_pr_json=$(gh pr list --state open --head "${_devsync_ir}" \
            --repo "${_devsync_key}" --json number,title --jq '.[0] // empty' 2>/dev/null) || true
        if [[ -z "$_devsync_pr_json" ]]; then
            _devsync_pr_json=$(gh pr list --state open --head "${DEV_GHCR_USER}:${_devsync_ir}" \
                --repo "${_devsync_key}" --json number,title --jq '.[0] // empty' 2>/dev/null) || true
        fi

        if [[ -n "$_devsync_pr_json" ]]; then
            _devsync_pr_num=$(echo "$_devsync_pr_json" | jq -r '.number')
            _devsync_pr_title=$(echo "$_devsync_pr_json" | jq -r '.title')
            echo "  ${_devsync_ir} — PR #${_devsync_pr_num}: ${_devsync_pr_title}"
            continue
        fi

        _devsync_last_commit=$(git -C "$_devsync_src_dir" log -1 --format=%ct "$_devsync_ir" 2>/dev/null) || continue
        if (( _devsync_now - _devsync_last_commit > _devsync_stale_age )); then
            echo "  ${_devsync_ir} — no open PR, stale ($(( (_devsync_now - _devsync_last_commit) / 86400 )) days), deleting..."
            _dev_backup_and_delete_branch "$_devsync_src_dir" "$_devsync_ir"
        else
            echo "  ${_devsync_ir} — no PR yet, keeping (active work)"
        fi
    done < <(git -C "$_devsync_src_dir" branch --list 'in-review/*' 2>/dev/null)

    # ── 3. Delete old backup branches ─────────────────────────────────────
    _dev_prune_backup_branches "$_devsync_src_dir"

    # ── 4. Delete stale dev-auto/* branches on the automation fork ─────────
    _dev_prune_automation_fork "$_devsync_src_dir" "$_devsync_repo"

done < "$_devsync_conf"

# ── Drop stored PR reviews for merged/closed or long-stale PRs ────────────────
# The previous-reviews repo spans every upstream (branch names carry owner/repo),
# so this runs once, not per template.
_dev_prune_review_store || true

# ── Drop stored agent state for closed/merged or long-stale containers ────────
# The agent-state repo also spans every upstream (branch names carry
# owner/repo/kind/id), so this too runs once, not per template. A branch goes once
# its linked issue/PR is closed/merged, or — with no linked issue — after
# DEV_AGENT_STATE_MAX_AGE_DAYS.
_dev_prune_agent_state_store || true

# ── Files of study containers on the host ────────────────────────────────────
# Saved workspaces (dev delete, dev recreate) and the files of yours dev merge
# replaced are kept DEV_BACKUP_MAX_AGE_DAYS. A review copy (dev see) goes when
# its container is gone or no dev see refreshed it for as long: dev see fetches
# it again.
find "$DEV_STUDY_SAVE_DIR" -maxdepth 1 -type f -name '*.tar.gz' -mtime +"$DEV_BACKUP_MAX_AGE_DAYS" \
    -printf '  Pruning old study backup: %f\n' -delete 2>/dev/null || true
for _devsync_review in "$DEV_STUDY_SEE_DIR"/*/; do
    [[ -d "$_devsync_review" ]] || continue
    _devsync_review="${_devsync_review%/}"
    if ! _dev_container_exists "${_devsync_review##*/}" \
        || [[ -n "$(find "$_devsync_review" -maxdepth 0 -mtime +"$DEV_BACKUP_MAX_AGE_DAYS")" ]]; then
        echo "  Removing review copy ${_devsync_review} (dev see fetches it again)"
        rm -rf "$_devsync_review"
    fi
done

# Orphaned review stashes: the host copy of a review (_dev_review_stash_capture)
# whose container is gone but was removed without `dev delete` (which clears its
# own). `dev delete` pushes the stash to the review store, so dropping it here only
# loses an unsaved copy of an already-discarded container's review.
_devsync_review_dir="${XDG_CACHE_HOME:-${HOME}/.cache}/dev-sandbox-review"
for _devsync_stash in "$_devsync_review_dir"/*.store.md; do
    [[ -e "$_devsync_stash" ]] || continue
    _devsync_sc="$(basename "$_devsync_stash" .store.md)"
    if ! _dev_container_exists "$_devsync_sc"; then
        rm -f "$_devsync_stash"
        echo "  Removed orphan review stash for ${_devsync_sc}"
    fi
done

# Orphaned agent-state signatures (the dev-see hash-guard marker) whose container
# is gone; a same-named new container recomputes its own anyway.
for _devsync_sig in "$DEV_STUDY_SAVE_DIR"/*.agents.sig; do
    [[ -e "$_devsync_sig" ]] || continue
    _devsync_sc="$(basename "$_devsync_sig" .agents.sig)"
    _dev_container_exists "$_devsync_sc" || rm -f "$_devsync_sig"
done

echo "Branch sync complete."

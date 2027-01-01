#!/bin/bash
# dev see — commit whatever the container's workspace has, push it to
# dev-auto/<name>/main on the automation fork, fetch it and check it out on the
# host: afterwards the host branch dev-auto/<name>/main and its working tree
# are exactly the container's workspace. Commits are kept as they are (no
# squash, no rebase), but those made in the container first lose issue references
# and co-authors there (see dev-workspace-sync.sh); `dev merge` / `dev squash`
# later turn them into your own commit on in-review/<feature>. With -r, the last
# commits are then uncommitted (git reset --soft) for review.
#
# Nothing of the host is carried over. Whatever dev-auto/<name>/main had that
# the container does not — its own commits, uncommitted changes while it is
# checked out (saved as a "WIP" commit first) — is backed up to
# dev-auto/<name>/backup-see/<timestamp> on the automation fork and stays in the
# host's reflog. Uncommitted changes on any other branch are left alone: commit
# or stash them first.
#
# The container may only add commits on top of what dev show / dev . gave it
# (see _devsee_check_integrity); otherwise nothing on the host changes.
#
# For a study container it fetches the files the agents made into a review
# directory on the host instead, and lists them.
set -euo pipefail
source "$(dirname "$(readlink -f "$0")")/dev-common.sh"

_devsee_usage() {
    cat <<'USAGE'
Usage: dev see [-r [N]] [--no-integrity] [name]

Fetches the container's workspace and checks it out as dev-auto/<name>/main.

  -r [N]          Then uncommit the last N commits (git reset --soft HEAD~N,
                  N defaults to 1): their changes are staged for review.
  --no-integrity  Take the container's branch even when it lost or changed
                  commits that dev show or dev . gave it, or added commits in
                  your name.
USAGE
}

_devsee_name_arg=""
_devsee_integrity=true
_devsee_reset=0
while (( $# > 0 )); do
    case "$1" in
        --help|-h) _devsee_usage; exit 0 ;;
        --no-integrity) _devsee_integrity=false ;;
        -r)
            _devsee_reset=1
            if [[ "${2:-}" =~ ^[0-9]+$ ]]; then
                _devsee_reset="$2"
                shift
            fi
            ;;
        -r*)
            _devsee_reset="${1#-r}"
            if [[ ! "$_devsee_reset" =~ ^[0-9]+$ ]]; then
                echo "dev see: -r takes a number of commits, not '${_devsee_reset}'" >&2
                exit 1
            fi
            ;;
        -*) echo "dev see: unknown option '$1'" >&2; _devsee_usage >&2; exit 1 ;;
        *) _devsee_name_arg="$1" ;;
    esac
    shift
done
_devsee_reset=$(( 10#$_devsee_reset ))
readonly _devsee_integrity _devsee_reset

# Only inside the project's source directory, only its containers.
_devsee_name=$(_dev_resolve_project_container "$_devsee_name_arg")
readonly _devsee_name

# A study container: fetch the files the agents made (everything in /workspace
# but the material) into a review directory on the host and list them, newest
# first, against the study directory: A new file, M replaces one of your files
# (same relative path, other content); those with the same content as yours are
# only counted. The study directory is not touched — dev merge takes files from
# the review directory.
if _dev_container_is_study "$_devsee_name"; then
    if (( _devsee_reset > 0 )) || [[ "$_devsee_integrity" == false ]]; then
        echo "Error: ${_devsee_name} is a study container: -r and --no-integrity are for git projects" >&2
        exit 1
    fi
    _devsee_study=$(_dev_container_label "$_devsee_name" "dev-source-dir")
    _devsee_review="${DEV_STUDY_SEE_DIR}/${_devsee_name}"
    _dev_ensure_running "$_devsee_name"
    if ! _dev_study_fetch "$_devsee_name" "$_devsee_review"; then
        _dev_stop_if_was_stopped "$_devsee_name"
        echo "Error: could not fetch the files of '${_devsee_name}'" >&2
        exit 1
    fi
    _dev_stop_if_was_stopped "$_devsee_name"
    echo "Files the agents made, newest first, fetched to ${_devsee_review}/"
    echo "(A new, M replaces your file):"
    (cd "$_devsee_review" && find . -type f -printf '%TY-%Tm-%Td %TH:%TM %s %P\n') \
        | while read -r _d _t _s _p; do
            printf '%s %s %s %s %s\n' "$(_dev_study_mark "${_devsee_review}/${_p}" "${_devsee_study}/${_p}")" "$_d" "$_t" "$_s" "$_p"
        done \
        | sort -r -k2,3 | numfmt --field=4 --to=iec --padding=5 --invalid=ignore \
        | awk '$1 == "=" { same++; next }
               { if (++shown <= 100) print "  " $0 }
               END {
                   if (shown > 100) print "  ... and " shown - 100 " more"
                   if (shown + same == 0) print "  (none yet)"
                   else if (shown == 0) print "  (nothing new or changed)"
                   if (same > 0) print "  (" same " more, the same as yours)"
               }'
    echo "Compare a changed file: diff -u ${_devsee_study}/<path> ${_devsee_review}/<path>"
    echo "Take files into ${_devsee_study}: dev merge (new files only), dev merge --all (all of them, replacing yours, backed up), or dev merge <path>... (only the named ones)"
    exit 0
fi

_devsee_template_key=$(_dev_container_template_key "$_devsee_name")
_devsee_repo="${_devsee_template_key#*/}"
if [[ -z "$_devsee_repo" ]]; then
    echo "Error: could not determine project from container labels" >&2
    exit 1
fi
# The template's source checkout; the current directory for templates without one.
_devsee_src=$(_dev_resolve_src_dir "$_devsee_template_key" 2>/dev/null) || _devsee_src="$(pwd -P)"
if ! git -C "$_devsee_src" rev-parse --is-inside-work-tree &>/dev/null; then
    echo "Error: ${_devsee_src} is not a git repository" >&2
    exit 1
fi

readonly _devsee_branch="dev-auto/${_devsee_name}/main"
_devsee_current=$(git -C "$_devsee_src" branch --show-current 2>/dev/null) || _devsee_current=""

# The container may only add commits on top of what dev show / dev . last gave
# it (refs/dev-shown/<name>, see _dev_record_shown). Every non-upstream commit
# of that must still be on the fetched branch. A commit id is a hash of the
# commit and of all history below it, so this catches amended, reordered,
# squashed and dropped commits without signatures. No commit the container
# added may be in your name (author and committer are your user.email): yours
# come only from the host, and dev show squashes your commits titled ok.
# Before the first dev show / dev . nothing was given, so nothing is checked.
_devsee_check_integrity() {
    local _new="$1" _shown _email _missing _forged="" _count _again
    _shown=$(git -C "$_devsee_src" rev-parse -q --verify "refs/dev-shown/${_devsee_name}^{commit}") || return 0
    _email=$(git -C "$_devsee_src" config user.email 2>/dev/null) || _email=""
    if ! _count=$(git -C "$_devsee_src" rev-list --count "$_shown" --not "$_new" --remotes=origin) \
        || ! _missing=$(git -C "$_devsee_src" log --max-count=20 --format='  %h %s' "$_shown" --not "$_new" --remotes=origin) \
        || { [[ -n "$_email" ]] && ! _forged=$(git -C "$_devsee_src" log --format='%h%x1f%ae%x1f%ce%x1f%s' \
                "$_new" --not "$_shown" --remotes=origin \
                | awk -F $'\x1f' -v e="${_email,,}" 'tolower($2) == e && tolower($3) == e { print "  " $1 " " $4 }'); }; then
        echo "Error: could not compare the container's branch with what you gave it (refs/dev-shown/${_devsee_name})" >&2
        return 1
    fi
    (( _count > 20 )) && _missing+=$'\n'"  ... and $(( _count - 20 )) more"
    if [[ -z "$_missing" && -z "$_forged" ]]; then
        echo "Verified: the container kept every commit you gave it."
        return 0
    fi
    if [[ -n "$_missing" ]]; then
        echo "Error: the container no longer has these commits you gave it (the agent rewrote, reordered or dropped them):" >&2
        printf '%s\n' "$_missing" >&2
    fi
    if [[ -n "$_forged" ]]; then
        echo "Error: the container added commits in your name (author and committer ${_email}), which only the host makes:" >&2
        printf '%s\n' "$_forged" >&2
    fi
    _again="dev see"
    (( _devsee_reset > 0 )) && _again+=" -r ${_devsee_reset}"
    echo "The host is unchanged. The container's branch is on the automation fork as ${_devsee_branch}." >&2
    echo "To take it anyway: ${_again} --no-integrity ${_devsee_name}" >&2
    return 1
}

# Uncommitted changes on another branch would be carried over by the checkout
# (or block it half-way), and the host would not show the container's state.
# Refuse before anything is pushed or fetched.
if [[ "$_devsee_current" != "$_devsee_branch" ]] \
    && [[ -n "$(git -C "$_devsee_src" status --porcelain --untracked-files=no 2>/dev/null)" ]]; then
    echo "Error: ${_devsee_src} has uncommitted changes on ${_devsee_current:-detached HEAD}" >&2
    echo "Commit or stash them first — dev see does not carry them over to ${_devsee_branch}." >&2
    exit 1
fi

_dev_ensure_running "$_devsee_name"

echo "Pushing changes to ${_devsee_branch}..."
_dev_sync_workspace "$_devsee_name" "$_devsee_branch"
echo "Branch: ${_devsee_branch}"
_dev_warn_if_backup_stale "$_devsee_name"

# Back the agents' session state up to the agent-state repo when it changed, so a
# later delete or loss recovers "what was left to do". Host-side; a no-op when
# unchanged or for PR-review containers.
_dev_agentstate_store_push "$_devsee_name" || true

_dev_ensure_automation_remote "$_devsee_src" "$_devsee_repo"

echo "Fetching from ${DEV_AUTOMATION_REMOTE}..."
git -C "$_devsee_src" fetch "$DEV_AUTOMATION_REMOTE" "$_devsee_branch"
# Pin the fetched commit right away: every later fetch overwrites FETCH_HEAD
# (the backup below fetches origin to tell host commits from upstream ones).
_devsee_new=$(git -C "$_devsee_src" rev-parse --verify 'FETCH_HEAD^{commit}')
readonly _devsee_new

if [[ "$_devsee_integrity" == true ]] && ! _devsee_check_integrity "$_devsee_new"; then
    _dev_stop_if_was_stopped "$_devsee_name"
    exit 1
fi
if (( _devsee_reset > 0 )) \
    && ! git -C "$_devsee_src" rev-parse -q --verify "${_devsee_new}~${_devsee_reset}^{commit}" >/dev/null; then
    _dev_stop_if_was_stopped "$_devsee_name"
    echo "Error: -r ${_devsee_reset}: ${_devsee_branch} has fewer than $(( _devsee_reset + 1 )) commits" >&2
    exit 1
fi

if git -C "$_devsee_src" rev-parse -q --verify "refs/heads/${_devsee_branch}" >/dev/null; then
    # Uncommitted changes on the checked-out branch go into a WIP commit: the
    # backup gets them and the checkout below has nothing in its way.
    if [[ "$_devsee_current" == "$_devsee_branch" && -n "$(git -C "$_devsee_src" status --porcelain 2>/dev/null)" ]]; then
        git -C "$_devsee_src" add -A
        git -C "$_devsee_src" commit --quiet -m "WIP" --no-verify
        echo "Uncommitted host changes saved as WIP commit $(git -C "$_devsee_src" rev-parse --short HEAD)."
    fi
    _devsee_old=$(git -C "$_devsee_src" rev-parse "refs/heads/${_devsee_branch}")
    # Nothing to back up when the container's state contains the host's.
    if ! git -C "$_devsee_src" merge-base --is-ancestor "$_devsee_old" "$_devsee_new"; then
        # Not backup/see/: dev-auto/<name>/backup is the container's auto-backup
        # branch, and a branch cannot also be a directory of branches — of the two,
        # the later push is rejected ("cannot lock ref").
        _devsee_backup="dev-auto/${_devsee_name}/backup-see/$(date +%s)"
        echo "Backing up host state ($(git -C "$_devsee_src" rev-parse --short "$_devsee_old")) to ${_devsee_backup}..."
        # Sanitized like dev show: commits made on this host branch can mention issues.
        if ! _devsee_out=$(_dev_push_to_container_branch "$_devsee_src" "$_devsee_name" "$_devsee_old" \
                "$_devsee_repo" "$_devsee_backup" 2>&1); then
            printf '%s\n' "$_devsee_out" >&2
            echo "WARNING: could not back up ${_devsee_branch}; its previous state ${_devsee_old} stays in the host's git reflog" >&2
        fi
    fi
fi

if ! git -C "$_devsee_src" checkout -B "$_devsee_branch" "$_devsee_new"; then
    _dev_stop_if_was_stopped "$_devsee_name"
    echo "Error: could not check out ${_devsee_branch} — see git's message above, then run 'dev see ${_devsee_name}' again" >&2
    echo "(the container's state is already on the automation fork as ${_devsee_branch})" >&2
    exit 1
fi

_dev_stop_if_was_stopped "$_devsee_name"

echo "Done: ${_devsee_branch} is at $(git -C "$_devsee_src" log -1 --format='%h %s' "$_devsee_new")."
if (( _devsee_reset > 0 )); then
    echo "Uncommitted the last ${_devsee_reset} commit(s), their changes are staged:"
    git -C "$_devsee_src" log --first-parent --max-count="$_devsee_reset" --format='  %h %s' "$_devsee_new"
    git -C "$_devsee_src" reset -q --soft "${_devsee_new}~${_devsee_reset}"
fi

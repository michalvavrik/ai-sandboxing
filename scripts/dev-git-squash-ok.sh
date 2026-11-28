#!/bin/bash
# Squash each run of consecutive commits titled "ok" that are your own into one
# commit. dev show runs it before pushing: you commit what you reviewed as "ok"
# (one file or many per commit) and the rest under any other title, and one
# "ok" per run reaches the container instead of a pile of them.
#
# Usage: dev-git-squash-ok.sh [-C <repo>] <head>
#
# Only the branch's own commits count (those not on origin's branches or tags).
# Your own commits are those whose author and committer are the repo's
# user.email, so a colleague's commit or one the container made is never
# squashed. A run ends at the first commit that is not an "ok" of yours, and
# commits are never reordered, so no tree changes and nothing can conflict. The
# squashed commit has the tree of the run's newest commit and the message and
# author of its oldest. Commits above it are recreated on the new parent with
# the same tree, author, committer, dates and message. When commit.gpgsign is
# set, the squashed commit and recreated commits of yours are signed. Other
# recreated commits lose their signature. Nothing is squashed when the own
# commits include a merge.
#
# Prints the new id of <head> (<head> itself when nothing was squashed). No ref
# is moved.
set -euo pipefail

if [[ "${1:-}" == "-C" ]]; then
    cd "${2:?-C needs a directory}"
    shift 2
fi
_sq_head=$(git rev-parse --verify "${1:?usage: dev-git-squash-ok.sh [-C <repo>] <head>}^{commit}")

_sq_email=$(git config user.email 2>/dev/null) || _sq_email=""
_sq_email="${_sq_email,,}"
_sq_sign=false
[[ "$(git config --type=bool commit.gpgsign 2>/dev/null)" == "true" ]] && _sq_sign=true
if [[ -z "$_sq_email" ]]; then
    echo "$_sq_head"
    exit 0
fi

# The own commits, oldest first, with whether each is an "ok" of yours. 0x1f
# separates the fields: a root commit has no parents, and a tab (whitespace to
# `read`) would let that empty field vanish. More than 100 own commits mean
# origin is not the upstream repo; the push refuses that branch anyway.
_sq_ids=() _sq_ok=() _sq_base="" _sq_linear=true
while IFS=$'\x1f' read -r _sq_c _sq_p _sq_ae _sq_ce _sq_s; do
    if (( ${#_sq_ids[@]} == 0 )); then
        _sq_base="$_sq_p"
    elif [[ "$_sq_p" != "${_sq_ids[-1]}" ]]; then
        _sq_linear=false
    fi
    [[ "$_sq_p" == *" "* ]] && _sq_linear=false
    _sq_ids+=("$_sq_c")
    if [[ "$_sq_s" == "ok" && "${_sq_ae,,}" == "$_sq_email" && "${_sq_ce,,}" == "$_sq_email" ]]; then
        _sq_ok+=(true)
    else
        _sq_ok+=(false)
    fi
done < <(git log --topo-order --reverse --max-count=101 --format='%H%x1f%P%x1f%ae%x1f%ce%x1f%s' \
    "$_sq_head" --not --remotes=origin --tags)
_sq_n=${#_sq_ids[@]}

_sq_any=false
for (( _sq_i = 1; _sq_i < _sq_n; _sq_i++ )); do
    if [[ "${_sq_ok[_sq_i]}" == true && "${_sq_ok[_sq_i - 1]}" == true ]]; then
        _sq_any=true
        break
    fi
done
if [[ "$_sq_any" == false ]] || (( _sq_n > 100 )); then
    echo "$_sq_head"
    exit 0
fi
if [[ "$_sq_linear" == false ]]; then
    echo "Not squashing the commits titled ok: the branch has merge commits." >&2
    echo "$_sq_head"
    exit 0
fi

_sq_msgfile=$(mktemp)
trap 'rm -f "$_sq_msgfile"' EXIT

# A commit with the tree and committer of <last>, the message and author of
# <first>, on <parent> ("" for none). Prints its id.
_sq_commit() {
    local _first="$1" _last="$2" _parent="$3" _tree _sign=(--no-gpg-sign)
    local -a _a _c
    _tree=$(git rev-parse "${_last}^{tree}")
    mapfile -t _a < <(git log -1 --format='%an%n%ae%n%ad' --date=raw "$_first")
    mapfile -t _c < <(git log -1 --format='%cn%n%ce%n%cd' --date=raw "$_last")
    # The raw message: everything after the header's terminating empty line.
    git cat-file commit "$_first" | sed '1,/^$/d' > "$_sq_msgfile"
    if [[ "$_sq_sign" == true && "${_c[1],,}" == "$_sq_email" ]]; then
        _sign=(-S)
    fi
    GIT_AUTHOR_NAME="${_a[0]}" GIT_AUTHOR_EMAIL="${_a[1]}" GIT_AUTHOR_DATE="${_a[2]}" \
        GIT_COMMITTER_NAME="${_c[0]}" GIT_COMMITTER_EMAIL="${_c[1]}" GIT_COMMITTER_DATE="${_c[2]}" \
        git commit-tree "$_tree" ${_parent:+-p "$_parent"} "${_sign[@]}" -F "$_sq_msgfile"
}

# Commits below the first run keep their ids (and signatures). From the first
# run on, every commit or run is recreated on the previous result.
_sq_parent="$_sq_base" _sq_rewriting=false _sq_folded=0 _sq_runs=0
_sq_i=0
while (( _sq_i < _sq_n )); do
    _sq_j=$_sq_i
    if [[ "${_sq_ok[_sq_i]}" == true ]]; then
        while (( _sq_j + 1 < _sq_n )) && [[ "${_sq_ok[_sq_j + 1]}" == true ]]; do
            _sq_j=$(( _sq_j + 1 ))
        done
    fi
    if (( _sq_j > _sq_i )); then
        _sq_rewriting=true
        _sq_folded=$(( _sq_folded + _sq_j - _sq_i + 1 ))
        _sq_runs=$(( _sq_runs + 1 ))
    fi
    if [[ "$_sq_rewriting" == true ]]; then
        _sq_parent=$(_sq_commit "${_sq_ids[_sq_i]}" "${_sq_ids[_sq_j]}" "$_sq_parent")
    else
        _sq_parent="${_sq_ids[_sq_i]}"
    fi
    _sq_i=$(( _sq_j + 1 ))
done

echo "Squashed ${_sq_folded} consecutive commits titled ok into ${_sq_runs}." >&2
echo "$_sq_parent"

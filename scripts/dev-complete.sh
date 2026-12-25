#!/bin/bash
# Tab-completion backend for `dev` (called by _dev_completion in dev-shell-init.sh).
#
#   dev-complete.sh <cursor-word-index> <word0> <word1> ...
#
# Words are already re-joined at '=' and ':'. Prints one candidate per line.
# Lines starting with '%' are directives for the shell function:
#   %files    complete local file names      %dirs     complete local directories
#   %nospace  don't append a space           %nosort   keep candidate order
_DEV_NO_REMEMBER=1
source "$(dirname "$(readlink -f "$0")")/dev-common.sh" 2>/dev/null || exit 0
set +euo pipefail

_comp_cword="${1:-0}"
shift 2>/dev/null || true
_comp_words=("$@")
_comp_cur="${_comp_words[_comp_cword]:-}"
_comp_prev=""
(( _comp_cword >= 1 )) && _comp_prev="${_comp_words[_comp_cword-1]}"

_COMP_COMMANDS="new enter recreate delete see show merge squash cp cpout run use list pull sync install review follow backport pr news ."
# What dev run accepts after --then (_DEVRUN_THEN in dev-run.sh).
_COMP_RUN_THEN="enter cp cpout see show merge squash review follow recreate delete"
_COMP_AGENTS="claude bob agy"
_COMP_MODELS="opus fable flash pro carbon"
_COMP_LOOPS="normal best all off bob flash pro carbon opus fable"
_COMP_AUTH="api-key vertex"
_COMP_REVIEW_OPTS="--loop= --agent= --model= --prompt --append-to-prompt --auth-method= --pi"

_comp_emit() { local _w; for _w in "$@"; do printf '%s\n' "$_w"; done; }
_comp_values() { local _p="$1" _w; shift; for _w in "$@"; do printf '%s%s\n' "$_p" "$_w"; done; }
_comp_containers() { podman ps -a --filter="label=${DEV_LABEL}" --format '{{.Names}}' 2>/dev/null; }

# Containers of the current directory's project (dev see/show/merge/squash only
# accept those); every container when not inside a project.
_comp_project_containers() {
    local _tkey
    if _tkey=$(_dev_detect_template_from_cwd 2>/dev/null) && [[ -n "$_tkey" ]]; then
        _dev_project_containers "$_tkey"
    else
        _comp_containers
    fi
}

# Paths of what the last dev see fetched from the current study directory's
# container (dev merge in a study directory).
_comp_study_paths() {
    local _name _review
    _name=$(_dev_resolve_project_container "" 2>/dev/null) || return 0
    _review="${DEV_STUDY_SEE_DIR}/${_name}"
    [[ -d "$_review" ]] || return 0
    echo '%nospace'
    (cd "$_review" && ls -dp ${_comp_cur}* 2>/dev/null)
}

# Remote path listing inside the current container (dev cpout, dev cp --to).
_comp_remote_paths() {
    local _name _prefix="/workspace/"
    _name=$(_dev_resolve_name "" 2>/dev/null) || return 0
    _dev_container_running "$_name" || return 0
    _dev_update_ssh_config "$_name" 2>/dev/null || return 0
    [[ "$_comp_cur" == /* ]] && _prefix=""
    echo '%nospace'
    ssh -q -o ConnectTimeout=2 -o BatchMode=yes "$_name" \
        "ls -dp ${_prefix}${_comp_cur}* 2>/dev/null" </dev/null | sed "s|^${_prefix}||"
}

# Open PRs you authored in the current project (dev pr resolve). Caches the gh
# result ~60s so repeat tabs stay instant, and on the first (empty) tab prints
# "number  title" to the tty as a hint — bash cannot show descriptions in the
# candidates themselves, which are the bare numbers.
_comp_pr_numbers() {
    local _tkey _cache _dir _now _age
    _tkey=$(_dev_detect_template_from_cwd 2>/dev/null) || return 0
    [[ -n "$_tkey" ]] || return 0
    _dir="${XDG_CACHE_HOME:-$HOME/.cache}/dev-sandbox-prlist"
    _cache="${_dir}/${_tkey//\//_}"
    mkdir -p "$_dir" 2>/dev/null
    _now=$(date +%s)
    _age=$(( _now - $(stat -c %Y "$_cache" 2>/dev/null || echo 0) ))
    if [[ ! -s "$_cache" ]] || (( _age > 60 )); then
        if gh pr list --repo "$_tkey" --author "@me" --state open --limit 100 \
                --json number,title --jq '.[] | "\(.number)\t\(.title)"' > "${_cache}.tmp" 2>/dev/null; then
            mv -f "${_cache}.tmp" "$_cache"
        else
            rm -f "${_cache}.tmp"
        fi
    fi
    [[ -s "$_cache" ]] || return 0
    if [[ -z "$_comp_cur" && -w /dev/tty ]]; then
        { printf '\n'; awk -F'\t' '{printf "  %-6s %s\n", $1, $2}' "$_cache"; } >/dev/tty 2>/dev/null || true
    fi
    awk -F'\t' '{print $1}' "$_cache"
}

# ── Option values ─────────────────────────────────────────────────────────────
case "$_comp_cur" in
    --auth-method=*) _comp_values "--auth-method=" $_COMP_AUTH; exit 0 ;;
    --pi=*)          _comp_values "--pi=" on off; exit 0 ;;
    --name=*)        _comp_containers | sed 's/^/--name=/'; exit 0 ;;
    --agent=*)       _comp_values "--agent=" $_COMP_AGENTS; exit 0 ;;
    --model=*)       _comp_values "--model=" $_COMP_MODELS; exit 0 ;;
    --loop=*)
        # Comma-separated list: complete the last entry, keep what was typed,
        # and do not offer what the list already has.
        _comp_list="${_comp_cur#--loop=}"
        _comp_pfx="--loop="
        _comp_have=","
        if [[ "$_comp_list" == *,* ]]; then
            _comp_pfx="--loop=${_comp_list%,*},"
            _comp_have=",${_comp_list%,*},"
        fi
        for _comp_w in $_COMP_LOOPS; do
            [[ "$_comp_have" == *",${_comp_w},"* ]] || printf '%s%s\n' "$_comp_pfx" "$_comp_w"
        done
        exit 0
        ;;
esac
case "$_comp_prev" in
    --agent) _comp_emit $_COMP_AGENTS; exit 0 ;;
    --model) _comp_emit $_COMP_MODELS; exit 0 ;;
    --prompt|--append-to-prompt) exit 0 ;;
esac

# ── Locate the subcommand (first non-option word before the cursor) ───────────
_comp_cmd=""
_comp_cmd_idx=0
for (( _comp_i = 1; _comp_i < _comp_cword; _comp_i++ )); do
    if [[ "${_comp_words[_comp_i]}" != -* ]]; then
        _comp_cmd="${_comp_words[_comp_i]}"
        _comp_cmd_idx=$_comp_i
        break
    fi
done

if [[ -z "$_comp_cmd" ]]; then
    if [[ "$_comp_cur" == -* ]]; then
        _comp_emit "--auth-method=" "--pi"
    else
        _comp_emit $_COMP_COMMANDS
    fi
    exit 0
fi

# ── Per-command candidates ────────────────────────────────────────────────────
_comp_is_opt=false
[[ "$_comp_cur" == -* ]] && _comp_is_opt=true

# dev run: the words after its last --then are a dev subcommand of their own.
if [[ "$_comp_cmd" == "run" ]]; then
    _comp_then=0
    for (( _comp_j = _comp_cmd_idx + 1; _comp_j < _comp_cword; _comp_j++ )); do
        [[ "${_comp_words[_comp_j]}" == "--then" ]] && _comp_then=$_comp_j
    done
    if (( _comp_then > 0 )); then
        if (( _comp_then == _comp_cword - 1 )); then
            _comp_emit $_COMP_RUN_THEN
            exit 0
        fi
        $_comp_is_opt && _comp_emit "--then"
        _comp_cmd="${_comp_words[_comp_then + 1]}"
        _comp_cmd_idx=$(( _comp_then + 1 ))
    fi
fi

case "$_comp_cmd" in
    new)
        $_comp_is_opt && _comp_emit "--auth-method=" "--pi"
        ;;
    enter|use)
        $_comp_is_opt || _comp_containers
        ;;
    see)
        if $_comp_is_opt; then _comp_emit "-r" "--no-integrity"; else _comp_project_containers; fi
        ;;
    show)
        $_comp_is_opt || _comp_project_containers
        ;;
    pr)
        # Sub-subcommand = first non-option word after `pr`.
        _comp_prsub=""
        for (( _comp_j = _comp_cmd_idx + 1; _comp_j < _comp_cword; _comp_j++ )); do
            if [[ "${_comp_words[_comp_j]}" != -* ]]; then _comp_prsub="${_comp_words[_comp_j]}"; break; fi
        done
        if [[ -z "$_comp_prsub" ]]; then
            $_comp_is_opt || _comp_emit resolve push open list
        else
            case "$_comp_prsub" in
                resolve) $_comp_is_opt || { _comp_emit "."; _comp_pr_numbers; } ;;
                push)    if $_comp_is_opt; then _comp_emit "--keep"; else _comp_project_containers; fi ;;
                open)    $_comp_is_opt || _comp_project_containers ;;
            esac
        fi
        ;;
    backport)
        $_comp_is_opt && _comp_emit "-b"
        ;;
    squash)
        if $_comp_is_opt; then _comp_emit "-p"; else _comp_project_containers; fi
        ;;
    merge)
        if [[ "$_comp_prev" == "-m" ]]; then exit 0
        elif _comp_tkey=$(_dev_detect_template_from_cwd 2>/dev/null) && _dev_template_is_study "$_comp_tkey"; then
            if $_comp_is_opt; then _comp_emit "--all"; else _comp_study_paths; fi
        elif $_comp_is_opt; then _comp_emit "-m" "-p"
        else _comp_project_containers
        fi
        ;;
    recreate)
        if $_comp_is_opt; then _comp_emit "--auth-method=" "--pi" "--pi=off"; else _comp_containers; fi
        ;;
    delete)
        if $_comp_is_opt; then _comp_emit "--dont-sync"; else _comp_containers; fi
        ;;
    review)
        if $_comp_is_opt; then _comp_emit $_COMP_REVIEW_OPTS; else _comp_emit "."; _comp_containers; fi
        ;;
    follow)
        if $_comp_is_opt; then _comp_emit "--mirror-only"; else _comp_containers; fi
        ;;
    http://*|https://*|.)
        $_comp_is_opt && _comp_emit $_COMP_REVIEW_OPTS
        ;;
    cp)
        if [[ "$_comp_prev" == "--to" ]]; then _comp_remote_paths
        elif $_comp_is_opt; then _comp_emit "--to"
        else echo '%files'
        fi
        ;;
    cpout)
        if [[ "$_comp_prev" == "--to" ]]; then echo '%dirs'
        elif $_comp_is_opt; then _comp_emit "--to"
        else _comp_remote_paths
        fi
        ;;
    run)
        if [[ "$_comp_prev" == "--name" ]]; then _comp_containers
        elif $_comp_is_opt; then _comp_emit "--name" "--then"
        else echo '%files'
        fi
        ;;
    news)
        $_comp_is_opt || _comp_emit open pull status setup
        ;;
esac
exit 0

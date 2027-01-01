#!/bin/bash
# dev state — inspect and restore the agent session state the sandbox backs up to
# the private agent-state repo (transcripts, to-dos, memory). Deterministic and
# host-side with your own git credentials; the container never touches the store.
#
#   dev state list             stored states: container, linked issue/PR + state, age
#   dev state show [name]      the newest "what was left to do" for a container
#   dev state restore [name]   fetch a container's own stored state back into it
set -euo pipefail
source "$(dirname "$(readlink -f "$0")")/dev-common.sh"

_devstate_usage() {
    cat <<'USAGE'
Usage: dev state <command>

  list              List every stored agent state: container, the linked issue/PR
                    and its state, and how long ago it was captured.
  show [name]       Print the newest "what was left to do" for a container (works
                    even after the container is gone).
  restore [name]    Fetch a container's own stored state back into it (running).
USAGE
}

_devstate_cmd="${1:-}"
(( $# > 0 )) && shift || true

case "$_devstate_cmd" in
    ""|--help|-h|help)
        _devstate_usage
        exit 0
        ;;

    list)
        _devstate_url=$(_dev_agentstate_repo_url)
        _devstate_tmp=$(mktemp -d)
        trap 'rm -rf "$_devstate_tmp"' EXIT
        if ! git -C "$_devstate_tmp" init -q \
            || ! git -C "$_devstate_tmp" fetch -q --depth 1 "$_devstate_url" '+refs/heads/state/*:refs/remotes/st/state/*' 2>/dev/null; then
            echo "No agent state stored (or ${DEV_GHCR_USER}/${DEV_AGENT_STATE_REPO} is unreachable)."
            exit 0
        fi
        _devstate_now=$(date +%s)
        _devstate_any=false
        printf '%-34s  %-26s  %-8s  %s\n' "CONTAINER" "LINKED" "STATE" "AGE"
        while read -r _devstate_date _devstate_ref; do
            [[ -n "$_devstate_ref" && -n "$_devstate_date" ]] || continue
            _devstate_parsed=$(_dev_agentstate_parse_ref "$_devstate_ref") || continue
            IFS=$'\t' read -r _devstate_o _devstate_r _devstate_k _devstate_id <<< "$_devstate_parsed"
            case "$_devstate_k" in
                issue) _devstate_linked="${_devstate_o}/${_devstate_r}#${_devstate_id}"
                       _devstate_st=$(gh issue view "$_devstate_id" --repo "${_devstate_o}/${_devstate_r}" --json state --jq '.state' 2>/dev/null) || _devstate_st="?" ;;
                pull)  _devstate_linked="${_devstate_o}/${_devstate_r}#${_devstate_id} (PR)"
                       _devstate_st=$(gh pr view "$_devstate_id" --repo "${_devstate_o}/${_devstate_r}" --json state --jq '.state' 2>/dev/null) || _devstate_st="?" ;;
                *)     _devstate_linked="(none)"; _devstate_st="-" ;;
            esac
            _devstate_disp=$(_dev_agentstate_ref_container_name "$_devstate_o" "$_devstate_r" "$_devstate_k" "$_devstate_id")
            printf '%-34s  %-26s  %-8s  %sd\n' "$_devstate_disp" "$_devstate_linked" "${_devstate_st:-?}" "$(( (_devstate_now - _devstate_date) / 86400 ))"
            _devstate_any=true
        done < <(git -C "$_devstate_tmp" for-each-ref --format='%(committerdate:unix) %(refname)' 'refs/remotes/st/' 2>/dev/null | sort -rn)
        [[ "$_devstate_any" == true ]] || echo "(no agent state stored yet)"
        ;;

    show)
        _devstate_name="${1:-}"
        [[ -z "$_devstate_name" ]] && _devstate_name=$(_dev_resolve_name "" 2>/dev/null || true)
        if [[ -z "$_devstate_name" ]]; then
            echo "Usage: dev state show <name>  (see 'dev state list')" >&2
            exit 1
        fi
        # Prefer the live container's own identity; fall back to matching the store
        # by name so a container that is already gone can still be shown.
        if _dev_container_exists "$_devstate_name"; then
            _devstate_parsed=$(_dev_agentstate_container_ref "$_devstate_name") || _devstate_parsed=""
        else
            _devstate_parsed=$(_dev_agentstate_resolve_ref_from_store "$_devstate_name") || _devstate_parsed=""
        fi
        if [[ -z "$_devstate_parsed" ]]; then
            echo "No stored state for '${_devstate_name}' (see 'dev state list')."
            exit 0
        fi
        IFS=$'\t' read -r _devstate_o _devstate_r _devstate_k _devstate_id <<< "$_devstate_parsed"
        if ! _dev_agentstate_view_fetch "$_devstate_o" "$_devstate_r" "$_devstate_k" "$_devstate_id"; then
            echo "No stored state for '${_devstate_name}' (see 'dev state list')."
            exit 0
        fi
        ;;

    restore)
        _devstate_name=$(_dev_resolve_name "${1:-}")
        if ! _dev_container_exists "$_devstate_name"; then
            echo "Error: container '${_devstate_name}' does not exist — recreate it first (dev <issue-url>), then dev state restore." >&2
            exit 1
        fi
        _dev_ensure_running "$_devstate_name"
        if _dev_agentstate_restore_from_store "$_devstate_name"; then
            echo "Restored the agents' session state into '${_devstate_name}'."
        else
            echo "No stored state for '${_devstate_name}' (nothing restored)." >&2
            exit 1
        fi
        ;;

    *)
        echo "dev state: unknown command '${_devstate_cmd}'" >&2
        _devstate_usage >&2
        exit 1
        ;;
esac

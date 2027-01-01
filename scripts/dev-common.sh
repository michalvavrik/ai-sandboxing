#!/bin/bash
set -euo pipefail

readonly DEV_SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly DEV_BASE_DIR="$(dirname "$DEV_SCRIPTS_DIR")"
readonly DEV_KEYS_DIR="${DEV_BASE_DIR}/keys"
readonly DEV_CONFIGS_DIR="${DEV_BASE_DIR}/configs"

if [[ ! -f "${DEV_BASE_DIR}/config.local" ]]; then
    echo "Error: ${DEV_BASE_DIR}/config.local not found. Run 'dev install' first." >&2
    exit 1
fi
source "${DEV_BASE_DIR}/config.local"
source "${DEV_SCRIPTS_DIR}/dev-pane.sh"

readonly DEV_AUTOMATION_USER DEV_AUTOMATION_EMAIL DEV_AUTOMATION_NAME
readonly DEV_GHCR_USER DEV_IMAGE DEV_SOURCES_DIR
# Parent directory of study projects (templates with the `study` profile).
readonly DEV_EDUCATION_DIR="${DEV_EDUCATION_DIR:-${HOME}/education}"
readonly DEV_LABEL="dev-sandbox"
readonly DEV_RUNTIME="krun"
readonly DEV_DEFAULT_RAM=8192
readonly DEV_DEFAULT_CPUS=4
readonly DEV_DEFAULT_DISK_GIB=15
readonly DEV_DEFAULT_PROFILES="java"
readonly DEV_DISK_DIR="${HOME}/.local/share/dev-sandbox-disks"
# Workspaces of deleted and recreated study containers (see _dev_study_save_workspace).
readonly DEV_STUDY_SAVE_DIR="${HOME}/.local/share/dev-sandbox-saved"
# What `dev see` fetched from each study container, for review (see _dev_study_fetch).
readonly DEV_STUDY_SEE_DIR="${XDG_CACHE_HOME:-${HOME}/.cache}/dev-sandbox-see"
# Local daily digest: raw/ mirrors the public digest-data branch, gist/ holds the
# locally-summarized gists, html/ the rendered report (see scripts/dev-news.sh).
readonly DEV_DIGEST_DIR="${XDG_CACHE_HOME:-${HOME}/.cache}/dev-sandbox-digest"
readonly DEV_PROXY_BASE_PORT=9222
# Base port + container slots (DEV_PROXY_PORTS in config.local; default 9 =
# 8 containers). `dev install` rejects the whole range from the network — re-run
# it after raising the number: _dev_assign_proxy_port refuses ports the host
# firewall does not cover.
readonly DEV_PROXY_PORT_COUNT="${DEV_PROXY_PORTS:-9}"
# How long a dev command's lease keeps the proxy up for a container that does
# not run yet (see _dev_maybe_stop_proxy).
readonly DEV_PROXY_LEASE_SECONDS=300
readonly DEV_CLAUDE_TOKEN_FILE="${DEV_KEYS_DIR}/claude-oauth-token"
# Anthropic API key (Claude Console) for pi. Stays on the host: dev-proxy.py
# adds it to the requests of containers created with --pi.
readonly DEV_PI_API_KEY_FILE="${DEV_KEYS_DIR}/claude-api-key"
# SSH to a container without its `Host <name>` entry (the same parameters
# _dev_update_ssh_config writes there): the entry only exists once a dev command
# has used the container since boot, and `dev list` reads every running
# container without ever writing one. Usage: ssh "${DEV_SSH_DIRECT_OPTS[@]}" -p <port> dev@127.0.0.1 ...
readonly -a DEV_SSH_DIRECT_OPTS=(-o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=no
    -o UserKnownHostsFile=/dev/null -o IdentitiesOnly=yes -i "${DEV_KEYS_DIR}/id_ed25519_container")

_dev_has_profile() {
    [[ ",${1}," == *",${2},"* ]]
}

# Absolute path of a template's source_dir: a relative one is under
# DEV_EDUCATION_DIR for study templates, under DEV_SOURCES_DIR otherwise.
_dev_template_dir() {
    local _dev_dir="$1" _dev_profiles="$2"
    if [[ -z "$_dev_dir" || "$_dev_dir" == /* ]]; then
        echo "$_dev_dir"
    elif _dev_has_profile "$_dev_profiles" "study"; then
        echo "${DEV_EDUCATION_DIR}/${_dev_dir}"
    else
        echo "${DEV_SOURCES_DIR}/${_dev_dir}"
    fi
}

# Parse a GitHub URL into globals _DEV_URL_ORG, _DEV_URL_REPO, _DEV_URL_TYPE
# (issues|pull|tree), _DEV_URL_NUMBER and _DEV_URL_BRANCH. Returns 1 when the URL
# is not recognized. Shared by dev-issue.sh and dev-backport.sh.
_dev_parse_github_url() {
    local _dev_url="$1"
    _DEV_URL_ORG=""
    _DEV_URL_REPO=""
    _DEV_URL_TYPE=""
    _DEV_URL_NUMBER=""
    _DEV_URL_BRANCH=""
    if [[ "$_dev_url" =~ ^https?://github\.com/([^/]+)/([^/]+)/(issues|pull)/([0-9]+) ]]; then
        _DEV_URL_ORG="${BASH_REMATCH[1]}"
        _DEV_URL_REPO="${BASH_REMATCH[2]}"
        _DEV_URL_TYPE="${BASH_REMATCH[3]}"
        _DEV_URL_NUMBER="${BASH_REMATCH[4]}"
    elif [[ "$_dev_url" =~ ^https?://github\.com/([^/]+)/([^/]+)/(tree|pull/new)/(.+)$ ]]; then
        _DEV_URL_ORG="${BASH_REMATCH[1]}"
        _DEV_URL_REPO="${BASH_REMATCH[2]}"
        _DEV_URL_TYPE="tree"
        _DEV_URL_BRANCH="${BASH_REMATCH[4]}"
    elif [[ "$_dev_url" =~ ^https?://github\.com/([^/]+)/([^/]+)/compare/.*\.\.\.([^:]+):([^:]+):(.+) ]]; then
        _DEV_URL_ORG="${BASH_REMATCH[3]}"
        _DEV_URL_REPO="${BASH_REMATCH[4]}"
        _DEV_URL_TYPE="tree"
        _DEV_URL_BRANCH="${BASH_REMATCH[5]%%\?*}"
    else
        return 1
    fi
    return 0
}

# Echo a project's backport fields "label_source|label_prefix|branch_template|closes"
# from configs/backport.conf, or return 1 when the project has no row. Modelled on
# _dev_lookup_template; the file documents the format.
_dev_backport_row() {
    local _dev_key="$1" _dev_conf="${DEV_CONFIGS_DIR}/backport.conf" _dev_k _dev_rest
    [[ -f "$_dev_conf" ]] || return 1
    while IFS='|' read -r _dev_k _dev_rest; do
        [[ "$_dev_k" =~ ^[[:space:]]*# || -z "$_dev_k" ]] && continue
        if [[ "$_dev_k" == "$_dev_key" ]]; then
            echo "$_dev_rest"
            return 0
        fi
    done < "$_dev_conf"
    return 1
}

# The maintenance branch for a version, from a branch_template whose %s is the
# version (release/%s + 26.8 -> release/26.8).
_dev_backport_branch() {
    local _dev_tmpl="$1" _dev_ver="$2"
    echo "${_dev_tmpl//%s/$_dev_ver}"
}

# Echo the MAJOR.MINOR versions named by labels matching <prefix><MAJOR.MINOR>,
# one per line. Version-less labels (backport/main, triage/backport?) do not match
# and are skipped. Usage: _dev_backport_versions_from_labels <prefix> <label>...
_dev_backport_versions_from_labels() {
    local _dev_prefix="$1" _dev_label _dev_ver
    shift
    for _dev_label in "$@"; do
        [[ "$_dev_label" == "${_dev_prefix}"* ]] || continue
        _dev_ver="${_dev_label#"$_dev_prefix"}"
        if [[ "$_dev_ver" =~ ^[0-9]+\.[0-9]+$ ]]; then
            echo "$_dev_ver"
        fi
    done
}

# Run one agent pass headless in a container, streaming progress to stderr. Shared
# by dev-review.sh and dev-backport.sh; the caller resolves <model_arg> and
# <agent_continue> and prints its own "Running ..." line first. The agent is asked
# to write <report_file> in the container, and its captured output is saved there
# when it did not. The session id for follow-ups goes to <session_file>. <label> is
# the word used in messages (default: run). Returns 1 when the agent produced no
# output.
# Usage: _dev_run_agent <name> <agent> <model_arg> <agent_continue> <report_file> <session_file> <prompt> [<label>]
_dev_run_agent() {
    local _dev_name="$1" _dev_agent="$2" _dev_model_arg="$3" _dev_continue="$4"
    local _dev_report="$5" _dev_session="$6" _dev_prompt="$7" _dev_label="${8:-run}"
    local _dev_tmp _dev_rc=0 _dev_line _dev_evt _dev_sub _dev_ct _dev_tool _dev_input _dev_thought
    _dev_tmp=$(mktemp /tmp/dev-agent-prompt.XXXXXX)

    printf '%s\n' "$_dev_prompt" > "$_dev_tmp"
    scp -q "$_dev_tmp" "${_dev_name}:/tmp/dev-agent-prompt.txt"
    rm -f "$_dev_tmp.out"

    ssh -q "$_dev_name" "mkdir -p '$(dirname "$_dev_report")' && grep -qxF '.reviews' /workspace/.git/info/exclude 2>/dev/null || echo '.reviews' >> /workspace/.git/info/exclude" </dev/null

    case "$_dev_agent" in
        claude)
            ssh -q "$_dev_name" \
                "cd /workspace && claude ${_dev_continue} ${_dev_model_arg} -p --verbose --output-format stream-json \"\$(cat /tmp/dev-agent-prompt.txt)\"" \
                < /dev/null \
            | while IFS= read -r _dev_line; do
                _dev_evt=$(printf '%s' "$_dev_line" | jq -r '.type // empty' 2>/dev/null) || continue
                case "$_dev_evt" in
                    system)
                        _dev_sub=$(printf '%s' "$_dev_line" | jq -r '.subtype // empty' 2>/dev/null)
                        [[ "$_dev_sub" == "init" ]] && printf '  ⚡ agent ready\n' >&2
                        ;;
                    assistant)
                        _dev_ct=$(printf '%s' "$_dev_line" | jq -r '.message.content[-1].type // empty' 2>/dev/null)
                        case "$_dev_ct" in
                            tool_use)
                                _dev_tool=$(printf '%s' "$_dev_line" | jq -r '.message.content[-1].name // empty' 2>/dev/null)
                                _dev_input=$(printf '%s' "$_dev_line" | jq -r '(.message.content[-1].input.command // .message.content[-1].input.file_path // .message.content[-1].input.query // "") | tostring | .[0:120]' 2>/dev/null)
                                printf '  → %s %s\n' "$_dev_tool" "$_dev_input" >&2
                                ;;
                            thinking)
                                _dev_thought=$(printf '%s' "$_dev_line" | jq -r '.message.content[-1].thinking // empty' 2>/dev/null)
                                [[ -n "$_dev_thought" ]] && printf '  ✦ %s\n' "$_dev_thought" >&2
                                ;;
                            text)
                                printf '%s' "$_dev_line" | jq -r '.message.content[-1].text // empty' 2>/dev/null >&2
                                ;;
                        esac
                        ;;
                    result)
                        printf '\n════════════════════ %s ════════════════════\n\n' "${_dev_label^^}" >&2
                        printf '%s' "$_dev_line" | jq -r '.result // empty' | tee "$_dev_tmp.out"
                        printf '%s' "$_dev_line" | jq -r '.session_id // empty' > "${_dev_session}.tmp"
                        break
                        ;;
                esac
            done || true
            echo
            [[ -s "$_dev_tmp.out" ]] || _dev_rc=1
            if [[ -s "${_dev_session}.tmp" ]]; then
                mv "${_dev_session}.tmp" "$_dev_session"
                # Also record it in the container for `claude-resume`.
                ssh -q "$_dev_name" "mkdir -p /home/dev/.config/dev-sandbox && printf '%s\n' '$(cat "$_dev_session")' > /home/dev/.config/dev-sandbox/last-review-session" </dev/null 2>/dev/null || true
            fi
            ;;
        bob)
            ssh -qt "$_dev_name" \
                "cd /workspace && bob run ${_dev_continue} -- \"\$(cat /tmp/dev-agent-prompt.txt)\"" \
                | tee "$_dev_tmp.out" || _dev_rc=1
            sed -r 's/\x1b\[[0-9;]*[a-zA-Z]//g' "$_dev_tmp.out" | awk '/Task ID:/ {id=$NF} END {if (id) print id}' > "${_dev_session}.tmp"
            [[ -s "${_dev_session}.tmp" ]] && mv "${_dev_session}.tmp" "$_dev_session"
            ;;
        agy)
            ssh -qt "$_dev_name" \
                "cd /workspace && exec agy ${_dev_continue} ${_dev_model_arg} -p \"\$(cat /tmp/dev-agent-prompt.txt)\"" \
                | tee "$_dev_tmp.out" || _dev_rc=1
            ;;
    esac
    rm -f "${_dev_session}.tmp"

    if [[ -s "$_dev_tmp.out" ]]; then
        if ssh -q "$_dev_name" "test -s '${_dev_report}'" </dev/null; then
            echo "${_dev_label^} saved to ${_dev_report}" >&2
        elif scp -q "$_dev_tmp.out" "${_dev_name}:${_dev_report}" 2>/dev/null; then
            echo "${_dev_label^} saved to ${_dev_report}" >&2
        fi
    fi
    if [[ -f "$_dev_session" ]]; then
        if [[ "$_dev_agent" == "claude" ]]; then
            echo "Session: $(cat "$_dev_session") (continue it: dev review \"question\", or dev enter + claude-resume)" >&2
        else
            echo "Session: $(cat "$_dev_session")" >&2
        fi
    fi
    rm -f "$_dev_tmp" "$_dev_tmp.out"
    return "$_dev_rc"
}

# Print stdin without the lines that name the automation account the way git does: by
# its name, its address or its GitHub noreply address. Extra arguments go to grep.
_dev_drop_automation() {
    grep -viF -e "${DEV_AUTOMATION_NAME:?}" -e "${DEV_AUTOMATION_EMAIL:?}" \
        -e "${DEV_AUTOMATION_USER:?}@users.noreply.github.com" "$@" || true
}

# Create a commit under the host git identity (author and committer = the repo's
# user.name/user.email), signed when commit.gpgsign is set, with no extra trailers.
# --author sets another author, empty values mean the host identity. These commits end
# up in PRs, so message lines naming the automation account are dropped and a commit
# that still names it is an error.
# Echoes the new commit sha, or returns 1 when no identity is configured.
# <author_date> may be empty (then the commit time is now).
# Usage: _dev_commit_as_host [--author <name> <email>] <src_dir> <tree> <message-file> <author_date> <parent>...
_dev_commit_as_host() {
    local _dev_an="" _dev_ae=""
    if [[ "$1" == "--author" ]]; then
        _dev_an="$2" _dev_ae="$3"
        shift 3
    fi
    local _dev_src="$1" _dev_tree="$2" _dev_msgfile="$3" _dev_adate="$4"
    shift 4
    local _dev_cah_name _dev_cah_email
    _dev_cah_name=$(git -C "$_dev_src" config user.name 2>/dev/null) || true
    _dev_cah_email=$(git -C "$_dev_src" config user.email 2>/dev/null) || true
    if [[ -z "$_dev_cah_name" || -z "$_dev_cah_email" ]]; then
        echo "Error: set git user.name and user.email in ${_dev_src} before committing" >&2
        return 1
    fi
    if [[ -z "$_dev_an" || -z "$_dev_ae" ]]; then
        _dev_an="$_dev_cah_name" _dev_ae="$_dev_cah_email"
    fi
    local _dev_sign=()
    if [[ "$(git -C "$_dev_src" config --type=bool commit.gpgsign 2>/dev/null)" == "true" ]]; then
        _dev_sign=(-S)
    fi
    local _dev_parents=() _dev_p
    for _dev_p in "$@"; do
        _dev_parents+=(-p "$_dev_p")
    done
    local _dev_env=("GIT_AUTHOR_NAME=$_dev_an" "GIT_AUTHOR_EMAIL=$_dev_ae"
                    "GIT_COMMITTER_NAME=$_dev_cah_name" "GIT_COMMITTER_EMAIL=$_dev_cah_email")
    if [[ -n "$_dev_adate" ]]; then
        _dev_env+=("GIT_AUTHOR_DATE=$_dev_adate")
    fi
    local _dev_msg _dev_new _dev_obj
    _dev_msg=$(_dev_drop_automation < "$_dev_msgfile" | git stripspace) || return 1
    # -m ends the message with exactly one newline, commit-tree -F does not.
    _dev_new=$(env "${_dev_env[@]}" git -C "$_dev_src" commit-tree "$_dev_tree" \
        ${_dev_parents[@]+"${_dev_parents[@]}"} ${_dev_sign[@]+"${_dev_sign[@]}"} -m "$_dev_msg") || return 1
    _dev_obj=$(git -C "$_dev_src" cat-file commit "$_dev_new") || return 1
    if [[ "$(_dev_drop_automation <<< "$_dev_obj")" != "$_dev_obj" ]]; then
        echo "Error: the commit would name the automation account, refusing it (check git user.name and user.email in ${_dev_src})" >&2
        return 1
    fi
    echo "$_dev_new"
}

_dev_podman_storage_gib() {
    echo 6
}

# ── Workspace auto-backup status (written by scripts/dev-auto-backup.sh) ──────
# Human-readable age of an epoch ("42s ago"), "never" if empty or no number.
# Integer math only (no `date -d`) to stay macOS-safe.
_dev_fmt_age() {
    local _epoch="${1:-}" _now="${2:-$(date +%s)}" _age
    [[ "$_epoch" =~ ^[0-9]+$ ]] || { echo "never"; return 0; }
    _age=$(( _now - 10#$_epoch ))
    (( _age < 0 )) && _age=0
    if   (( _age < 60 ));    then echo "${_age}s ago"
    elif (( _age < 3600 ));  then echo "$(( _age / 60 ))m ago"
    elif (( _age < 86400 )); then echo "$(( _age / 3600 ))h ago"
    else                          echo "$(( _age / 86400 ))d ago"
    fi
}

# Value of <key> in the raw backup status <status> ("" when unset).
_dev_backup_status_value() {
    printf '%s\n' "$1" | sed -n "s/^${2}=//p" | tail -1
}

# State of an auto-backup from its raw status: the age of the loop's last run,
# "STALE (...)" once older than the threshold or "never" (the loop is not
# running), or "PUSH FAILING (last ok: <age>)" when it runs but its last push
# failed — the backup on the automation fork is then that old. Only numbers
# are taken from the status: the container writes it.
_dev_fmt_backup_state() {
    local _status="$1" _now="${2:-$(date +%s)}" _thresh="${DEV_BACKUP_STALE_SECS:-90}" _run _push _fail
    _run=$(_dev_backup_status_value "$_status" last_run)
    _push=$(_dev_backup_status_value "$_status" last_push)
    _fail=$(_dev_backup_status_value "$_status" last_fail)
    [[ "$_push" =~ ^[0-9]+$ ]] || _push=""
    if [[ ! "$_run" =~ ^[0-9]+$ ]]; then
        echo "never"
    elif (( _now - 10#$_run > _thresh )); then
        echo "STALE ($(_dev_fmt_age "$_run" "$_now"))"
    elif [[ "$_fail" =~ ^[0-9]+$ ]] && (( 10#$_fail > 10#${_push:-0} )); then
        echo "PUSH FAILING (last ok: $(_dev_fmt_age "$_push" "$_now"))"
    else
        _dev_fmt_age "$_run" "$_now"
    fi
}

# Raw backup status file of a container, best-effort: SSH while running, else
# read the stopped container's disk image read-only via debugfs (no mount/root).
# Fails when SSH does; a missing status file is not a failure (no output).
# <ssh-port>: the container's SSH port as `podman ps` reported it (dev list) —
# the container is then known to be running and podman is not asked again.
# The connection does not use the container's SSH config entry (see
# DEV_SSH_DIRECT_OPTS): `dev list` never writes one, and after a reboot or a
# `dev enter` that started the container none exists, which showed as "?".
# </dev/null: ssh would otherwise swallow the caller's stdin (dev list's loop).
_dev_backup_status_raw() {
    local _name="$1" _port="${2:-}" _img="${DEV_DISK_DIR}/${1}.img"
    local _cmd='cat /mnt/bounded/backup/status 2>/dev/null || true'
    if [[ -z "$_port" && "$(podman inspect "$_name" --format '{{.State.Running}}' 2>/dev/null)" == "true" ]]; then
        _port=$(_dev_ssh_port "$_name")
    fi
    if [[ -n "$_port" ]]; then
        ssh -q "${DEV_SSH_DIRECT_OPTS[@]}" -p "$_port" dev@127.0.0.1 "$_cmd" </dev/null 2>/dev/null
    elif command -v debugfs >/dev/null 2>&1 && [[ -f "$_img" ]]; then
        debugfs -R "cat /backup/status" "$_img" 2>/dev/null
    fi
}

# State of a container's auto-backup (see _dev_fmt_backup_state), "?" when its
# status could not be read. <ssh-port>: see _dev_backup_status_raw.
_dev_backup_state() {
    local _status
    _status=$(_dev_backup_status_raw "$1" "${2:-}") || { echo "?"; return 0; }
    _dev_fmt_backup_state "$_status"
}

# Warn (stderr) when a running container's auto-backup loop looks dead/stale,
# or cannot push — with git's error, cut to printable characters (the container
# writes it). Skips freshly-started containers (the loop needs one interval to
# run first) to avoid false alarms. The start time is asked for as an epoch:
# podman's own format ("... +0000 UTC") is one `date -d` cannot read.
_dev_warn_if_backup_stale() {
    local _name="$1" _started _up _status _state
    [[ "$(podman inspect "$_name" --format '{{.State.Running}}' 2>/dev/null)" == "true" ]] || return 0
    _started=$(podman inspect "$_name" --format '{{.State.StartedAt.Unix}}' 2>/dev/null) || return 0
    [[ "$_started" =~ ^[0-9]+$ ]] || return 0
    _up=$(( $(date +%s) - _started ))
    (( _up < 120 )) && return 0
    _status=$(_dev_backup_status_raw "$_name") || return 0
    _state=$(_dev_fmt_backup_state "$_status")
    case "$_state" in
        never | STALE*)
            echo "WARNING: auto-backup for '${_name}' looks inactive (last run: ${_state})." >&2
            echo "         Check /mnt/bounded/backup/log inside the container." >&2
            ;;
        PUSH\ FAILING*)
            echo "WARNING: auto-backup for '${_name}' cannot push to the automation fork ${_state#PUSH FAILING }:" >&2
            _dev_backup_status_value "$_status" last_error \
                | LC_ALL=C tr -cd '[:print:]' | cut -c1-300 | sed 's/^/         /' >&2
            ;;
    esac
}

_dev_pid_file() {
    echo "${DEV_PROXY_PID_FILE:-/run/user/$(id -u)/dev-proxy.pid}"
}

_dev_port_file() {
    echo "${DEV_PROXY_PORT_FILE:-/run/user/$(id -u)/dev-proxy.port}"
}

_dev_proxy_mapping_file() {
    echo "${DEV_PROXY_MAPPING_FILE:-$(dirname "$(_dev_pid_file)")/dev-proxy-ports.json}"
}

_dev_proxy_known_hosts_file() {
    echo "$(dirname "$(_dev_pid_file)")/dev-proxy-known-hosts"
}

_dev_proxy_reload() {
    local _dev_pf
    _dev_pf="$(_dev_pid_file)"
    if [[ -f "$_dev_pf" ]] && kill -0 "$(cat "$_dev_pf")" 2>/dev/null; then
        kill -HUP "$(cat "$_dev_pf")" 2>/dev/null || true
    fi
}

# The proxy listens on 0.0.0.0, so a container port is only safe while the
# host firewall rejects it from the network (the rich rules `dev install`
# writes for the whole port range, IPv4 and IPv6). Succeeds when the runtime
# rules cover <port>; fails closed when firewall-cmd is missing or unreadable.
_dev_port_firewalled() {
    local _dev_port="$1" _dev_rules _dev_fam _dev_ok _dev_line _dev_lo _dev_hi
    _dev_rules=$(firewall-cmd --list-rich-rules 2>/dev/null) || return 1
    for _dev_fam in ipv4 ipv6; do
        _dev_ok=false
        while read -r _dev_line; do
            [[ "$_dev_line" == *"family=\"${_dev_fam}\""* && "$_dev_line" == *'protocol="tcp"'* && "$_dev_line" == *reject* ]] || continue
            [[ "$_dev_line" =~ port\ port=\"([0-9]+)(-([0-9]+))?\" ]] || continue
            _dev_lo="${BASH_REMATCH[1]}"
            _dev_hi="${BASH_REMATCH[3]:-$_dev_lo}"
            if (( _dev_port >= _dev_lo && _dev_port <= _dev_hi )); then
                _dev_ok=true
                break
            fi
        done <<< "$_dev_rules"
        [[ "$_dev_ok" == true ]] || return 1
    done
}

_dev_assign_proxy_port() {
    local _dev_container="$1"
    local _dev_auth="${2:-vertex}"
    local _dev_repo="${3:-}"
    # true: the port also serves pi's API key route (container created with --pi)
    local _dev_pi="false"
    [[ "${4:-off}" == "on" ]] && _dev_pi="true"
    local _dev_mapfile
    _dev_mapfile="$(_dev_proxy_mapping_file)"
    local _dev_mapping="{}"

    if [[ -f "$_dev_mapfile" ]]; then
        _dev_mapping=$(cat "$_dev_mapfile")
    fi

    local _dev_existing_port
    _dev_existing_port=$(echo "$_dev_mapping" | jq -r --arg c "$_dev_container" \
        'first(to_entries[] | select(.value.container == $c) | .key) // empty' 2>/dev/null) || true
    if [[ -n "$_dev_existing_port" ]]; then
        echo "$_dev_mapping" | jq --arg p "$_dev_existing_port" --arg a "$_dev_auth" --arg r "$_dev_repo" \
            --argjson pi "$_dev_pi" '.[$p].auth = $a | .[$p].repo = $r | .[$p].pi = $pi' > "$_dev_mapfile"
        _dev_proxy_reload
        echo "$_dev_existing_port"
        return 0
    fi

    local _dev_port
    for (( _dev_port = DEV_PROXY_BASE_PORT + 1; _dev_port < DEV_PROXY_BASE_PORT + DEV_PROXY_PORT_COUNT; _dev_port++ )); do
        if ! echo "$_dev_mapping" | jq -e --arg p "$_dev_port" 'has($p)' &>/dev/null; then
            if ! _dev_port_firewalled "$_dev_port"; then
                echo "Error: the host firewall does not reject proxy port ${_dev_port} from the network — run 'dev install' first" >&2
                echo "       (it covers ${DEV_PROXY_BASE_PORT}-$(( DEV_PROXY_BASE_PORT + DEV_PROXY_PORT_COUNT - 1 )) for DEV_PROXY_PORTS=${DEV_PROXY_PORT_COUNT})" >&2
                return 1
            fi
            echo "$_dev_mapping" | jq --arg p "$_dev_port" \
                --arg c "$_dev_container" \
                --arg b "dev-auto/${_dev_container}" \
                --arg a "$_dev_auth" \
                --arg r "$_dev_repo" \
                --argjson pi "$_dev_pi" \
                '. + {($p): {container: $c, branch: $b, auth: $a, repo: $r, pi: $pi}}' > "$_dev_mapfile"
            _dev_proxy_reload
            echo "$_dev_port"
            return 0
        fi
    done

    echo "Error: all $(( DEV_PROXY_PORT_COUNT - 1 )) proxy port slots are in use. Delete a container first." >&2
    return 1
}

_dev_release_proxy_port() {
    local _dev_container="$1"
    local _dev_mapfile
    _dev_mapfile="$(_dev_proxy_mapping_file)"

    if [[ ! -f "$_dev_mapfile" ]]; then
        return 0
    fi

    local _dev_updated
    _dev_updated=$(jq --arg c "$_dev_container" \
        'with_entries(select(.value.container != $c))' "$_dev_mapfile" 2>/dev/null) || return 0

    if [[ "$_dev_updated" != "$(cat "$_dev_mapfile")" ]]; then
        printf '%s\n' "$_dev_updated" > "$_dev_mapfile"
        _dev_proxy_reload
    fi
}

# The XDG runtime dir holding the remembered-container pointers. DEV_RUN_DIR
# overrides it (tests point it at a tmp dir so they never touch real state).
_dev_run_dir() {
    echo "${DEV_RUN_DIR:-/run/user/$(id -u)}"
}

# Report the container a command works with. dev.sh reads the per-shell file
# (dev-last-container.<shell pid>) after each command to update
# DEV_LAST_CONTAINER in the calling shell; the global file lets a shell without a
# container of its own resume the same one (see _dev_last_container_global). Tab
# completion sets _DEV_NO_REMEMBER so it never changes state.
_dev_remember_container() {
    local _dev_name="${1:-}"
    [[ -z "$_dev_name" || -n "${_DEV_NO_REMEMBER:-}" ]] && return 0
    local _dev_run; _dev_run="$(_dev_run_dir)"
    echo "$_dev_name" > "${_dev_run}/dev-last-container" 2>/dev/null || true
    if [[ -n "${_DEV_SHELL_PID:-}" ]]; then
        echo "$_dev_name" > "${_dev_run}/dev-last-container.${_DEV_SHELL_PID}" 2>/dev/null || true
        # For panes opened while the command still runs. On the tty: callers capture stdout.
        _dev_pane_report "$_DEV_SHELL_PID" "$_dev_name" 2>/dev/null >/dev/tty || true
    fi
}

# The container remembered across shells, echoed only when it still exists, so a
# shell that took none over from another terminal (see dev-pane.sh) resumes the
# last-used container with no `dev use`. Empty when the pointer is missing or the
# container is gone.
_dev_last_container_global() {
    local _dev_file _dev_name
    _dev_file="$(_dev_run_dir)/dev-last-container"
    [[ -r "$_dev_file" ]] || return 0
    _dev_name="$(<"$_dev_file")"
    if [[ -n "$_dev_name" ]] && _dev_container_exists "$_dev_name"; then
        printf '%s\n' "$_dev_name"
    fi
    return 0
}

_dev_resolve_name() {
    local _dev_name="${1:-${DEV_LAST_CONTAINER:-}}"
    if [[ -z "$_dev_name" ]]; then
        local _dev_all
        _dev_all=$(podman ps -a --filter="label=${DEV_LABEL}" --format '{{.Names}}' 2>/dev/null)
        if [[ $(echo "$_dev_all" | wc -l) -eq 1 && -n "$_dev_all" ]]; then
            _dev_name="$_dev_all"
        else
            local _dev_tkey
            _dev_tkey=$(_dev_detect_template_from_cwd) || true
            if [[ -n "$_dev_tkey" ]]; then
                local _dev_matched="" _dev_match_count=0 _dev_cname _dev_ctkey
                while read -r _dev_cname; do
                    [[ -z "$_dev_cname" ]] && continue
                    _dev_ctkey=$(_dev_container_template_key "$_dev_cname")
                    if [[ "$_dev_ctkey" == "$_dev_tkey" ]]; then
                        _dev_matched="$_dev_cname"
                        _dev_match_count=$((_dev_match_count + 1))
                    fi
                done <<< "$_dev_all"
                if [[ $_dev_match_count -eq 1 ]]; then
                    _dev_name="$_dev_matched"
                fi
            fi
            if [[ -z "$_dev_name" ]]; then
                _dev_name="$(_dev_last_container_global)"
            fi
            if [[ -z "$_dev_name" ]]; then
                echo "Error: no container specified and multiple (or zero) exist. Use 'dev use <name>' first." >&2
                return 1
            fi
        fi
    fi
    _dev_remember_container "$_dev_name"
    echo "$_dev_name"
}

# ── Terminal tab title + cross-shell cleanup ─────────────────────────────────

# Build the tab title shown while a container is actively in use:
# "<name> - <subject>", or just "<name>" when there is no subject. The subject is
# an untrusted PR/issue title, so it passes a strict [A-Za-z0-9 space] allowlist:
# no escape, control, C1 or bidi byte can reach the terminal. The name we generated
# keeps its own safe characters. Capped so a long title never overflows the tab.
_dev_build_title() {
    local _dev_name="$1" _dev_subject="${2:-}" _dev_n _dev_s _dev_title
    _dev_n=$(printf '%s' "$_dev_name" | LC_ALL=C tr -cd 'A-Za-z0-9._/-')
    _dev_s=$(printf '%s' "$_dev_subject" | LC_ALL=C tr -cd 'A-Za-z0-9 ' | tr -s ' ')
    _dev_s="${_dev_s# }"; _dev_s="${_dev_s% }"
    if [[ -n "$_dev_s" ]]; then
        _dev_title="${_dev_n} - ${_dev_s}"
    else
        _dev_title="$_dev_n"
    fi
    printf '%s' "${_dev_title:0:72}"
}

# The PR/issue title stored for a container (the dev-subject label, set at creation
# when known), empty otherwise.
_dev_container_subject() {
    _dev_container_label "$1" "dev-subject"
}

# Title the terminal tab for the container now in use, and restore it afterwards,
# only when stdout is a TTY. The title is pushed on the terminal's title stack so
# the reset restores whatever was there before (a terminal without the stack keeps
# the title until the next prompt). Only _dev_build_title's allowlisted bytes are
# emitted, so the viewer's no-escape-injection guarantee holds here too.
_dev_set_terminal_title() {
    [[ -t 1 ]] || return 0
    local _dev_title
    _dev_title=$(_dev_build_title "$1" "$(_dev_container_subject "$1")")
    [[ -n "$_dev_title" ]] || return 0
    printf '\033[22;2t\033]2;%s\007' "$_dev_title"
}

_dev_reset_terminal_title() {
    [[ -t 1 ]] || return 0
    printf '\033[23;2t'
}

# Drop the cross-shell pointer (and any per-shell copies) when it names <container>,
# so after `dev delete` a fresh split does not resume a container that is gone.
_dev_forget_container() {
    local _dev_name="$1" _dev_run _dev_f
    [[ -n "$_dev_name" ]] || return 0
    _dev_run="$(_dev_run_dir)"
    for _dev_f in "${_dev_run}/dev-last-container" "${_dev_run}"/dev-last-container.*; do
        [[ -f "$_dev_f" ]] || continue
        if [[ "$(<"$_dev_f")" == "$_dev_name" ]]; then rm -f "$_dev_f"; fi
    done
    return 0
}

# Model to use for a Claude alias (opus, fable) in a Vertex container, where
# the alias itself may resolve to a model the project cannot use. Configure
# DEV_VERTEX_OPUS_MODEL / DEV_VERTEX_FABLE_MODEL in config.local; opus falls
# back to the image default from configs/claude-settings.json.
_dev_vertex_model() {
    local _dev_model=""
    case "$1" in
        opus)
            _dev_model="${DEV_VERTEX_OPUS_MODEL:-}"
            if [[ -z "$_dev_model" ]]; then
                _dev_model=$(jq -r '.model // empty' "${DEV_CONFIGS_DIR}/claude-settings.json" 2>/dev/null) || true
            fi
            ;;
        fable) _dev_model="${DEV_VERTEX_FABLE_MODEL:-}" ;;
    esac
    [[ -n "$_dev_model" ]] || return 1
    echo "$_dev_model"
}

_dev_reconcile_port_mapping() {
    local _dev_mapfile
    _dev_mapfile="$(_dev_proxy_mapping_file)"

    local _dev_mapping="{}"
    local _dev_cname _dev_port _dev_auth _dev_pi
    while read -r _dev_cname; do
        [[ -z "$_dev_cname" ]] && continue
        _dev_port=$(podman inspect --format '{{range .Config.Env}}{{.}}{{"\n"}}{{end}}' "$_dev_cname" 2>/dev/null \
            | sed -n 's/^PROXY_PORT=//p') || _dev_port=""
        [[ -z "$_dev_port" ]] && continue
        _dev_auth=$(podman inspect --format '{{index .Config.Labels "dev-auth-method"}}' "$_dev_cname" 2>/dev/null) || _dev_auth=""
        [[ "$_dev_auth" == "api-key" ]] || _dev_auth="vertex"
        _dev_pi="false"
        [[ "$(_dev_container_label "$_dev_cname" "dev-pi")" == "on" ]] && _dev_pi="true"
        local _dev_tkey _dev_repo
        _dev_tkey=$(_dev_container_template_key "$_dev_cname")
        _dev_repo=""
        # Study containers get no repo: the git bridge refuses them everything.
        [[ -n "$_dev_tkey" ]] && ! _dev_container_is_study "$_dev_cname" \
            && _dev_repo="${DEV_AUTOMATION_USER}/${_dev_tkey#*/}"
        _dev_mapping=$(echo "$_dev_mapping" | jq --arg p "$_dev_port" \
            --arg c "$_dev_cname" \
            --arg b "dev-auto/${_dev_cname}" \
            --arg a "$_dev_auth" \
            --arg r "$_dev_repo" \
            --argjson pi "$_dev_pi" \
            '. + {($p): {container: $c, branch: $b, auth: $a, repo: $r, pi: $pi}}')
    done < <(podman ps -a --filter="label=${DEV_LABEL}" --format '{{.Names}}' 2>/dev/null)

    if [[ "$_dev_mapping" == "{}" && ! -f "$_dev_mapfile" ]]; then
        return 0
    fi

    local _dev_old_norm=""
    [[ -f "$_dev_mapfile" ]] && _dev_old_norm=$(jq -S . "$_dev_mapfile" 2>/dev/null) || true
    if [[ "$(echo "$_dev_mapping" | jq -S .)" != "$_dev_old_norm" ]]; then
        echo "$_dev_mapping" > "$_dev_mapfile"
        _dev_proxy_reload
    fi
}

# Launch dev-proxy.py confined with bubblewrap. The proxy holds real credentials
# (the automation SSH key, Claude/Vertex tokens, pi's API key) and parses
# untrusted guest traffic, so it runs in a filesystem/namespace jail that exposes
# only what it needs — its own script, the three keys it actually uses (not the
# rest of keys/), the gcloud ADC and ~/.claude.json, the runtime dir, and
# (read-only) GitHub's host keys from ~/.ssh/known_hosts — so a compromise can't
# read the rest of $HOME or the other keys. A key file is bound when the proxy
# starts: rewriting, emptying or deleting it is seen at once, one created later
# or moved over the old one only after a proxy restart (requests needing it fail
# until then). It still runs as the same user (file perms unchanged) and must
# outlive the dev command, so no pid/user/net unshare and no --die-with-parent.
# Refuses to run unconfined if bwrap is missing.
_dev_run_proxy() {
    local _dev_py=(python3 "${DEV_SCRIPTS_DIR}/dev-proxy.py")
    if ! command -v bwrap >/dev/null 2>&1; then
        echo "FATAL: bwrap not found — refusing to run the proxy unconfined." >&2
        exit 1
    fi
    local _dev_rt="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
    local _dev_kh
    _dev_kh="$(_dev_proxy_known_hosts_file)"
    exec bwrap \
        --ro-bind /usr /usr \
        --ro-bind /etc /etc \
        --symlink usr/lib /lib --symlink usr/lib64 /lib64 \
        --symlink usr/bin /bin --symlink usr/sbin /sbin \
        --proc /proc --dev /dev --tmpfs /tmp \
        --ro-bind-try /run/systemd/resolve /run/systemd/resolve \
        --tmpfs "$HOME" \
        --ro-bind "$DEV_SCRIPTS_DIR" "$DEV_SCRIPTS_DIR" \
        --ro-bind-try "${DEV_KEYS_DIR}/id_ed25519_dev_automation" "${DEV_KEYS_DIR}/id_ed25519_dev_automation" \
        --ro-bind-try "${DEV_KEYS_DIR}/claude-oauth-token" "${DEV_KEYS_DIR}/claude-oauth-token" \
        --ro-bind-try "$DEV_PI_API_KEY_FILE" "$DEV_PI_API_KEY_FILE" \
        --ro-bind-try "${HOME}/.claude.json" "${HOME}/.claude.json" \
        --ro-bind-try "${HOME}/.config/gcloud" "${HOME}/.config/gcloud" \
        --bind "$_dev_rt" "$_dev_rt" \
        --ro-bind-try "$_dev_kh" "$_dev_kh" \
        --unshare-ipc --unshare-uts --unshare-cgroup-try \
        --setenv HOME "$HOME" \
        "${_dev_py[@]}"
}

# A running proxy keeps the dev-proxy.py it started with (git pull does not
# restart it), and sees only the key files that existed when it started (see
# _dev_run_proxy). Warn while any of them is newer than the proxy, whose pid
# file is written at its start. A key rewritten in place warns too; the
# restart is harmless then.
_dev_warn_stale_proxy() {
    local _dev_pf="$1" _dev_f _dev_changed=()
    for _dev_f in "${DEV_SCRIPTS_DIR}/dev-proxy.py" "$DEV_CLAUDE_TOKEN_FILE" "$DEV_PI_API_KEY_FILE"; do
        [[ "$_dev_f" -nt "$_dev_pf" ]] && _dev_changed+=("${_dev_f##*/}")
    done
    (( ${#_dev_changed[@]} )) || return 0
    echo "WARNING: ${_dev_changed[*]} changed after the dev proxy started, which may still use the old version." >&2
    echo "         Restart it: kill \"\$(cat ${_dev_pf})\"   (the next dev command starts it again)" >&2
}

# The proxy runs while a dev container needs it. A dev command about to start a
# container takes a lease on the proxy for it first: a file named after the
# container, dated when it was taken (_dev_ensure_proxy <name>). When a
# container stops or goes through dev, the command gives its lease up and stops
# the proxy unless another dev container runs or holds a recent lease
# (_dev_maybe_stop_proxy). Both hold a lock, so that a stop cannot fall between
# another command's lease and its container start.
_dev_proxy_lease_dir() {
    echo "$(dirname "$(_dev_pid_file)")/dev-proxy-leases"
}

# fd 9 (fd 8 is the container-creation lock). Closing it releases the lock, so
# the proxy daemon must not inherit it. Held a minute, something hangs: go on.
_dev_proxy_lock() {
    exec 9>>"$(dirname "$(_dev_pid_file)")/dev-proxy.lock"
    flock -w 60 9 || true
}

_dev_proxy_unlock() {
    exec 9>&-
}

# Make sure the proxy runs; with <name>, take a lease for that container first.
_dev_ensure_proxy() {
    local _dev_rc=0 _dev_leases
    _dev_proxy_lock
    if [[ -n "${1:-}" ]]; then
        _dev_leases="$(_dev_proxy_lease_dir)"
        { mkdir -p "$_dev_leases" && touch "${_dev_leases}/$1"; } || true
    fi
    _dev_start_proxy || _dev_rc=$?
    _dev_proxy_unlock
    return "$_dev_rc"
}

_dev_start_proxy() {
    local _dev_pf _dev_ptf
    _dev_pf="$(_dev_pid_file)"
    _dev_ptf="$(_dev_port_file)"

    _dev_reconcile_port_mapping

    if [[ -f "$_dev_pf" ]] && kill -0 "$(cat "$_dev_pf")" 2>/dev/null; then
        _dev_warn_stale_proxy "$_dev_pf"
        return 0
    fi

    # Fail closed: the proxy holds real credentials, so never run it unconfined.
    if ! command -v bwrap >/dev/null 2>&1; then
        echo "Error: bwrap (bubblewrap) is required to sandbox the proxy but is not installed." >&2
        echo "       Install it with 'sudo dnf install bubblewrap' (or re-run 'dev install')." >&2
        return 1
    fi

    # The jail hides ~/.ssh: the proxy checks github.com against a copy of only
    # GitHub's lines from your known_hosts, taken at every proxy start.
    if ! ssh-keygen -F github.com -f "${HOME}/.ssh/known_hosts" \
        > "$(_dev_proxy_known_hosts_file)" 2>/dev/null; then
        echo "WARNING: no github.com entry in ~/.ssh/known_hosts — git fetch/push from containers will be refused." >&2
        echo "         Run 'ssh -T git@github.com' once and check the fingerprint against GitHub's published keys." >&2
    fi

    echo "Starting dev proxy..."
    # The daemon outlives this command, so it gets none of its streams: an
    # inherited stdout keeps a pipe the command writes to (dev ... | tee) open,
    # its reader waiting, until the proxy stops. Nor the container-creation lock
    # (fd 8) or the proxy lock (fd 9): it would hold them as long as it runs.
    DEV_PROXY_PID_FILE="$_dev_pf" DEV_PROXY_PORT_FILE="$_dev_ptf" \
        _dev_run_proxy </dev/null >/dev/null 2>&1 8>&- 9>&- &
    disown

    local _dev_wait=0
    while [[ ! -f "$_dev_ptf" ]] && (( _dev_wait < 10 )); do
        sleep 1
        _dev_wait=$(( _dev_wait + 1 ))
    done

    if [[ ! -f "$_dev_ptf" ]]; then
        echo "Error: proxy did not write port file within 10s" >&2
        return 1
    fi
}

# Give up the lease of <name>, a container that stopped or was deleted, and stop
# the proxy when no dev container needs it any more: none runs, and no lease is
# younger than DEV_PROXY_LEASE_SECONDS (a container being started right now).
# An older lease of a container that does not run was left by a session that
# ended without this check, such as a closed terminal, and goes. When podman
# cannot tell what runs, the proxy stays.
_dev_maybe_stop_proxy() {
    local _dev_gone="${1:-}" _dev_leases _dev_lease _dev_running _dev_taken _dev_now
    local _dev_needed=false _dev_pf _dev_ptf
    _dev_pf="$(_dev_pid_file)"
    _dev_ptf="$(_dev_port_file)"
    _dev_leases="$(_dev_proxy_lease_dir)"
    _dev_proxy_lock
    [[ -z "$_dev_gone" ]] || rm -f "${_dev_leases}/${_dev_gone}"
    if ! _dev_running=$(podman ps --filter="label=${DEV_LABEL}" --filter=status=running --format '{{.Names}}' 2>/dev/null); then
        _dev_proxy_unlock
        return 0
    fi
    [[ -z "$_dev_running" ]] || _dev_needed=true
    _dev_now=$(date +%s)
    for _dev_lease in "$_dev_leases"/*; do
        _dev_taken=$(stat -c %Y "$_dev_lease" 2>/dev/null) || continue
        if grep -qxF "${_dev_lease##*/}" <<< "$_dev_running" \
            || (( _dev_now - _dev_taken < DEV_PROXY_LEASE_SECONDS )); then
            _dev_needed=true
        else
            rm -f "$_dev_lease"
        fi
    done
    # No dev container left at all: their port mapping goes too.
    if [[ -z "$(podman ps -a --filter="label=${DEV_LABEL}" --format '{{.Names}}' 2>/dev/null)" ]]; then
        rm -f "$(_dev_proxy_mapping_file)"
    fi
    if [[ "$_dev_needed" == false && -f "$_dev_pf" ]]; then
        kill "$(cat "$_dev_pf")" 2>/dev/null || true
        rm -f "$_dev_pf" "$_dev_ptf"
        echo "Proxy stopped (no dev container runs)."
    fi
    _dev_proxy_unlock
}

# Attach to the console of container <name>, starting it, until its main shell
# ends; then stop the proxy if nothing needs it any more. Detaching (ctrl-p
# ctrl-q) leaves the container running, which keeps the proxy. Returns the exit
# status of that shell.
_dev_console() {
    local _dev_rc=0
    _dev_ensure_proxy "$1"
    _dev_set_terminal_title "$1"
    podman start -ai "$1" || _dev_rc=$?
    _dev_reset_terminal_title
    _dev_maybe_stop_proxy "$1" || true
    return "$_dev_rc"
}

_dev_proxy_port() {
    local _dev_ptf
    _dev_ptf="$(_dev_port_file)"

    if [[ ! -f "$_dev_ptf" ]]; then
        echo "Error: proxy not running (no port file)" >&2
        return 1
    fi
    cat "$_dev_ptf"
}

_dev_container_exists() {
    local _dev_name="$1"
    podman container exists "$_dev_name" 2>/dev/null
}

_dev_container_running() {
    local _dev_name="$1"
    local _dev_state
    _dev_state=$(podman inspect --format '{{.State.Running}}' "$_dev_name" 2>/dev/null) || return 1
    [[ "$_dev_state" == "true" ]]
}

_dev_container_template_key() {
    podman inspect --format '{{index .Config.Labels "dev-template-key"}}' "$1" 2>/dev/null || true
}

# Succeeds when container <name> was created from a study template.
_dev_container_is_study() {
    _dev_has_profile "$(_dev_container_label "$1" "dev-profiles")" "study"
}

# Succeeds when template <org/repo> has the `study` profile.
_dev_template_is_study() {
    local _dev_tmpl
    _dev_tmpl=$(_dev_lookup_template "$1") || return 1
    _dev_has_profile "$(echo "$_dev_tmpl" | cut -d'|' -f5)" "study"
}

_dev_find_template_key_by_repo() {
    local _dev_repo="$1"
    local _dev_conf="${DEV_CONFIGS_DIR}/project-templates.conf"
    local _dev_line _dev_tkey

    while IFS= read -r _dev_line; do
        [[ "$_dev_line" =~ ^[[:space:]]*# || -z "$_dev_line" ]] && continue
        [[ "$_dev_line" =~ ^DEFAULT\| ]] && continue
        _dev_tkey="${_dev_line%%|*}"
        if [[ "${_dev_tkey#*/}" == "$_dev_repo" ]]; then
            echo "$_dev_tkey"
            return 0
        fi
    done < "$_dev_conf"

    return 1
}

_dev_lookup_template() {
    local _dev_key="$1"
    local _dev_conf="${DEV_CONFIGS_DIR}/project-templates.conf"
    local _dev_line _dev_default=""

    while IFS= read -r _dev_line; do
        [[ "$_dev_line" =~ ^[[:space:]]*# || -z "$_dev_line" ]] && continue
        if [[ "$_dev_line" =~ ^DEFAULT\| ]]; then
            _dev_default="$_dev_line"
            continue
        fi
        local _dev_tmpl_key="${_dev_line%%|*}"
        if [[ "$_dev_tmpl_key" == "$_dev_key" ]]; then
            echo "${_dev_line#*|}"
            return 0
        fi
    done < "$_dev_conf"

    if [[ -n "$_dev_default" ]]; then
        echo "${_dev_default#*|}"
        return 0
    fi

    return 1
}

# Claude subscription token (from `claude setup-token`). Stays on the host:
# only dev-proxy.py reads it. Prompts on first use, stores it in keys/ (600).
_dev_ensure_claude_token() {
    if [[ ! -s "$DEV_CLAUDE_TOKEN_FILE" ]]; then
        if [[ ! -t 0 ]]; then
            echo "Error: ${DEV_CLAUDE_TOKEN_FILE} not found. Run 'env -u CLAUDE_CODE_USE_VERTEX claude setup-token' on the host and save the token there (mode 600)." >&2
            return 1
        fi
        echo "No Claude subscription token found. One-time setup:"
        echo ""
        echo "  1. In another terminal on the host run:"
        echo "       env -u CLAUDE_CODE_USE_VERTEX claude setup-token"
        echo "  2. Approve access in the browser (Claude Pro/Max account)"
        echo "  3. Paste the printed token below"
        echo ""
        local _dev_claude_token
        read -rs -p "Token: " _dev_claude_token
        echo ""
        if [[ -z "$_dev_claude_token" ]]; then
            echo "Error: empty token" >&2
            return 1
        fi
        mkdir -p "$DEV_KEYS_DIR"
        (umask 077 && printf '%s\n' "$_dev_claude_token" > "$DEV_CLAUDE_TOKEN_FILE")
        echo "Token saved to ${DEV_CLAUDE_TOKEN_FILE}."
    fi
    chmod 600 "$DEV_CLAUDE_TOKEN_FILE"
}

# Check the pi setting (on, off) of a container about to be created: on needs
# the API key file, which only the proxy reads.
_dev_check_pi() {
    case "$1" in
        on)
            if [[ ! -s "$DEV_PI_API_KEY_FILE" ]]; then
                echo "Error: pi needs an Anthropic API key in ${DEV_PI_API_KEY_FILE} (Claude Console, mode 600)." >&2
                echo "       Save it there, or create the container with --pi=off." >&2
                return 1
            fi
            chmod 600 "$DEV_PI_API_KEY_FILE"
            ;;
        off) ;;
        *)
            echo "Error: unknown pi setting '$1' (use: --pi, --pi=on, --pi=off; DEV_PI=on|off)" >&2
            return 1
            ;;
    esac
}

_dev_create_container() {
    local _dev_name="$1"
    local _dev_template_key="${2:-}"

    if [[ ! "$_dev_name" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]]; then
        echo "Error: invalid container name '${_dev_name}'" >&2
        echo "Names must start with a letter/digit and contain only [a-zA-Z0-9._-]" >&2
        return 1
    fi

    if _dev_container_exists "$_dev_name"; then
        echo "Error: container '${_dev_name}' already exists" >&2
        echo "Use 'dev enter ${_dev_name}' or 'dev delete ${_dev_name}' first." >&2
        return 1
    fi

    # Resolve template: explicit key > cwd detection > name heuristic > DEFAULT
    if [[ -z "$_dev_template_key" ]]; then
        _dev_template_key=$(_dev_detect_template_from_cwd) || true
    fi

    if [[ -z "$_dev_template_key" ]]; then
        local _dev_best_key="" _dev_best_len=0 _dev_tline _dev_tkey _dev_trepo
        while IFS= read -r _dev_tline; do
            [[ "$_dev_tline" =~ ^[[:space:]]*# || -z "$_dev_tline" ]] && continue
            [[ "$_dev_tline" =~ ^DEFAULT\| ]] && continue
            _dev_tkey="${_dev_tline%%|*}"
            _dev_trepo="${_dev_tkey#*/}"
            if [[ "$_dev_name" == "$_dev_trepo" || "$_dev_name" == "${_dev_trepo}-"* ]]; then
                if (( ${#_dev_trepo} > _dev_best_len )); then
                    _dev_best_key="$_dev_tkey"
                    _dev_best_len=${#_dev_trepo}
                fi
            fi
        done < "${DEV_CONFIGS_DIR}/project-templates.conf"
        _dev_template_key="${_dev_best_key:-}"
    fi

    local _dev_source_dir="" _dev_ram="$DEV_DEFAULT_RAM" _dev_cpus="$DEV_DEFAULT_CPUS"
    local _dev_disk_gib="$DEV_DEFAULT_DISK_GIB" _dev_profiles="$DEV_DEFAULT_PROFILES"

    if [[ -n "$_dev_template_key" ]]; then
        local _dev_tmpl
        _dev_tmpl=$(_dev_lookup_template "$_dev_template_key") || true
        if [[ -n "$_dev_tmpl" ]]; then
            IFS='|' read -r _dev_source_dir _dev_ram _dev_cpus _dev_disk_gib _dev_profiles <<< "$_dev_tmpl"
            _dev_disk_gib="${_dev_disk_gib:-$DEV_DEFAULT_DISK_GIB}"
            _dev_profiles="${_dev_profiles:-$DEV_DEFAULT_PROFILES}"
            echo "Matched template: ${_dev_template_key} (profiles=${_dev_profiles}, RAM=${_dev_ram}MiB, CPUs=${_dev_cpus}, Disk=${_dev_disk_gib}GiB)"
        fi
    else
        local _dev_tmpl
        _dev_tmpl=$(_dev_lookup_template "DEFAULT") || true
        if [[ -n "$_dev_tmpl" ]]; then
            IFS='|' read -r _dev_source_dir _dev_ram _dev_cpus _dev_disk_gib _dev_profiles <<< "$_dev_tmpl"
            _dev_disk_gib="${_dev_disk_gib:-$DEV_DEFAULT_DISK_GIB}"
            _dev_profiles="${_dev_profiles:-$DEV_DEFAULT_PROFILES}"
        fi
        echo "Using default template (profiles=${_dev_profiles}, RAM=${_dev_ram}MiB, CPUs=${_dev_cpus}, Disk=${_dev_disk_gib}GiB)"
    fi

    _dev_source_dir=$(_dev_template_dir "$_dev_source_dir" "$_dev_profiles")

    # Study containers have their directory as the material, nothing else.
    local _dev_study=false
    if _dev_has_profile "$_dev_profiles" "study"; then
        _dev_study=true
        if [[ ! -d "$_dev_source_dir" || "$_dev_source_dir" != "${DEV_EDUCATION_DIR}/"* ]]; then
            echo "Error: study directory '${_dev_source_dir}' does not exist or is not under ${DEV_EDUCATION_DIR}/" >&2
            return 1
        fi
    fi

    # A new container has been given nothing yet: forget what an earlier
    # container of this name was given (one removed without dev delete would
    # fail dev see). dev recreate puts its own record back.
    if [[ "$_dev_study" != true && -n "$_dev_template_key" ]]; then
        _dev_forget_shown "$(_dev_resolve_src_dir "$_dev_template_key" 2>/dev/null || true)" "$_dev_name"
    fi

    # pi, opt-in per container: only a container created with it can spend the
    # API key's credit through the proxy. --pi on the command line wins over
    # DEV_PI from config.local. Checked before the proxy starts, which sees
    # only the key files that exist at its start.
    local _dev_pi="${DEV_PI_OVERRIDE:-${DEV_PI:-off}}"
    _dev_check_pi "$_dev_pi" || return 1

    _dev_ensure_proxy "$_dev_name"

    # Warn if image is stale (>4 days old)
    local _dev_img_date
    _dev_img_date=$(podman image inspect "$DEV_IMAGE" --format '{{.Created}}' 2>/dev/null | cut -d' ' -f1) || true
    if [[ -n "$_dev_img_date" ]]; then
        local _dev_age=$(( ($(date +%s) - $(date -d "$_dev_img_date" +%s)) / 86400 ))
        if (( _dev_age > 4 )); then
            echo "WARNING: dev image is ${_dev_age} days old. Check if background pull is working." >&2
        fi
    fi

    if ! podman image exists "$DEV_IMAGE" 2>/dev/null; then
        echo "Image not found locally, pulling ${_dev_full_image}..."
        _dev_ensure_ghcr_auth
        podman pull "$DEV_IMAGE"
    fi

    # Build volume mounts (only specific key files — never the whole keys/ dir)
    local _dev_volumes=()
    for _dev_keyfile in id_ed25519_container.pub gh-pat-container; do
        [[ -f "${DEV_KEYS_DIR}/${_dev_keyfile}" ]] && \
            _dev_volumes+=(-v "${DEV_KEYS_DIR}/${_dev_keyfile}:/opt/dev-keys/${_dev_keyfile}:ro")
    done

    # Bob Shell API key via podman secret (never mounted as a file).
    # DEV_BOB_SECRET=off leaves it out, for containers that never run Bob.
    local _dev_bob_secret=()
    if [[ "${DEV_BOB_SECRET:-on}" != off ]] && podman secret inspect bob-api-key &>/dev/null; then
        _dev_bob_secret=(--secret bob-api-key,mode=0400)
    fi

    # Claude Code auth, both via the host proxy (credentials never enter the VM):
    # api-key (Claude subscription token, default) or vertex. --auth-method on
    # the command line wins over DEV_AUTH_METHOD from config.local.
    # Bob and agy are not affected.
    local _dev_auth_method="${DEV_AUTH_METHOD_OVERRIDE:-${DEV_AUTH_METHOD:-api-key}}"
    local _dev_auth_args=()
    case "$_dev_auth_method" in
        vertex) ;;
        api-key)
            _dev_ensure_claude_token || return 1
            echo "Claude Code auth: Claude subscription via host proxy (api-key)"
            ;;
        *)
            echo "Error: unknown auth method '${_dev_auth_method}' (use: vertex, api-key)" >&2
            return 1
            ;;
    esac
    if _dev_has_profile "$_dev_profiles" "java" && [[ -d "${HOME}/.m2/repository" ]]; then
        _dev_volumes+=(-v "${HOME}/.m2/repository:/opt/m2-base:ro")
    fi
    local _dev_host_podman_storage="${HOME}/.local/share/containers/storage"
    if [[ -d "$_dev_host_podman_storage" ]]; then
        _dev_volumes+=(-v "${_dev_host_podman_storage}:/opt/host-podman-storage:ro")
    fi
    if [[ "$_dev_study" == true ]]; then
        _dev_volumes+=(-v "${_dev_source_dir}:/opt/project-src:ro")
    elif [[ -n "$_dev_source_dir" && -d "$_dev_source_dir" && "$_dev_source_dir" == "${DEV_SOURCES_DIR}/"* ]]; then
        _dev_volumes+=(-v "${_dev_source_dir}:/opt/project-src:ro")
    elif [[ -n "$_dev_source_dir" ]]; then
        echo "WARNING: source dir '${_dev_source_dir}' is not under ${DEV_SOURCES_DIR}/, skipping mount" >&2
    fi

    # Create per-container disk images (sparse ext4 loopbacks, cap host disk usage)
    local _dev_disk_img="${DEV_DISK_DIR}/${_dev_name}.img"
    local _dev_podman_img="${DEV_DISK_DIR}/${_dev_name}-podman.img"
    local _dev_podman_gib
    _dev_podman_gib=$(_dev_podman_storage_gib)
    mkdir -p "$DEV_DISK_DIR"
    if [[ -f "$_dev_disk_img" ]]; then
        echo "Reusing existing bounded disk for '${_dev_name}' (${_dev_disk_gib}GiB cap)."
    else
        truncate -s "${_dev_disk_gib}G" "$_dev_disk_img"
        mkfs.ext4 -F -m 0 -q "$_dev_disk_img"
        echo "Created bounded disk: ${_dev_disk_gib}GiB cap."
    fi
    if [[ ! -f "$_dev_podman_img" ]]; then
        truncate -s "${_dev_podman_gib}G" "$_dev_podman_img"
        mkfs.ext4 -F -m 0 -q "$_dev_podman_img"
        echo "Created podman storage disk: ${_dev_podman_gib}GiB cap."
    fi
    _dev_volumes+=(-v "${_dev_disk_img}:/opt/bounded-disk.img:rw")
    _dev_volumes+=(-v "${_dev_podman_img}:/opt/podman-disk.img:rw")

    # Containers created from an issue URL or by `dev new` have no host branch
    # yet; label them with the in-review branch `dev merge` will create.
    if [[ -z "${DEV_ORIGINAL_BRANCH:-}" && -n "$_dev_template_key" && "$_dev_study" != true ]]; then
        export DEV_ORIGINAL_BRANCH="in-review/$(_dev_container_name_to_feature "$_dev_name" "${_dev_template_key#*/}")"
    fi

    # The automation fork the git bridge lets the container use; none for
    # study containers, so the bridge refuses them everything.
    local _dev_fork_repo=""
    if [[ -n "$_dev_template_key" && "$_dev_study" != true ]]; then
        _dev_fork_repo="${DEV_AUTOMATION_USER}/${_dev_template_key#*/}"
    fi
    local _dev_port
    _dev_port=$(_dev_assign_proxy_port "$_dev_name" "$_dev_auth_method" "$_dev_fork_repo" "$_dev_pi") || return 1
    [[ "$_dev_pi" == "on" ]] && echo "pi: Anthropic API key via host proxy"

    if [[ "$_dev_auth_method" == "api-key" ]]; then
        _dev_auth_args=(
            -e "ANTHROPIC_BASE_URL=http://host.internal:${_dev_port}/anthropic"
            -e "ANTHROPIC_AUTH_TOKEN=sandbox-proxy"
            -e "ANTHROPIC_MODEL=${DEV_SUBSCRIPTION_MODEL:-opus}"
        )
    else
        _dev_auth_args=(
            -e "CLAUDE_CODE_USE_VERTEX=1"
            -e "CLAUDE_CODE_SKIP_VERTEX_AUTH=1"
            -e "ANTHROPIC_VERTEX_BASE_URL=http://host.internal:${_dev_port}"
            -e "ANTHROPIC_VERTEX_PROJECT_ID=${ANTHROPIC_VERTEX_PROJECT_ID}"
            -e "CLOUD_ML_REGION=${CLOUD_ML_REGION:-global}"
        )
        # Pin what the `opus` / `fable` aliases (used by the in-container
        # shortcuts and `dev review --model=`) mean on Vertex, where the newest
        # model of a family may not be enabled for the project.
        local _dev_vertex_model
        if _dev_vertex_model=$(_dev_vertex_model opus); then
            _dev_auth_args+=(-e "ANTHROPIC_DEFAULT_OPUS_MODEL=${_dev_vertex_model}")
        fi
        if _dev_vertex_model=$(_dev_vertex_model fable); then
            _dev_auth_args+=(-e "ANTHROPIC_DEFAULT_FABLE_MODEL=${_dev_vertex_model}")
        fi
    fi

    # The PR/issue title (set by dev-issue.sh from the gh call it already makes).
    # An array, not an unquoted ${:+}, because the title contains spaces.
    local _dev_subject_label=()
    [[ -n "${DEV_SUBJECT:-}" ]] && _dev_subject_label=(--label="dev-subject=${DEV_SUBJECT}")

    echo "Creating container '${_dev_name}'..."
    if ! podman create -it \
        --runtime="$DEV_RUNTIME" \
        --name="$_dev_name" \
        --privileged \
        --ulimit nofile=4194304:4194304 \
        --annotation "krun.ram_mib=${_dev_ram}" \
        --annotation "krun.cpus=${_dev_cpus}" \
        --annotation "krun.use_passt=1" \
        --add-host=host.internal:host-gateway \
        --hostname="$_dev_name" \
        --label="$DEV_LABEL" \
        --label="dev-source-dir=${_dev_source_dir}" \
        --label="dev-template-key=${_dev_template_key}" \
        --label="dev-profiles=${_dev_profiles}" \
        --label="dev-auth-method=${_dev_auth_method}" \
        --label="dev-pi=${_dev_pi}" \
        ${DEV_ORIGINAL_BRANCH:+--label="dev-original-branch=${DEV_ORIGINAL_BRANCH}"} \
        ${DEV_BACKPORT_PR:+--label="dev-backport-pr=${DEV_BACKPORT_PR}"} \
        ${DEV_BACKPORT_SOURCE_URL:+--label="dev-backport-source-url=${DEV_BACKPORT_SOURCE_URL}"} \
        ${DEV_BACKPORT_BRANCH:+--label="dev-backport-branch=${DEV_BACKPORT_BRANCH}"} \
        ${DEV_BACKPORT_TARGET:+--label="dev-backport-target=${DEV_BACKPORT_TARGET}"} \
        ${DEV_BACKPORT_ISSUE:+--label="dev-backport-issue=${DEV_BACKPORT_ISSUE}"} \
        ${DEV_RESOLVE_PR:+--label="dev-resolve-pr=${DEV_RESOLVE_PR}"} \
        ${DEV_RESOLVE_HEAD_REF:+--label="dev-resolve-head-ref=${DEV_RESOLVE_HEAD_REF}"} \
        ${DEV_RESOLVE_HEAD_REPO:+--label="dev-resolve-head-repo=${DEV_RESOLVE_HEAD_REPO}"} \
        ${DEV_RESOLVE_BASE_REF:+--label="dev-resolve-base-ref=${DEV_RESOLVE_BASE_REF}"} \
        ${DEV_RESOLVE_MODE:+--label="dev-resolve-mode=${DEV_RESOLVE_MODE}"} \
        "${_dev_subject_label[@]+"${_dev_subject_label[@]}"}" \
        -e "PROXY_PORT=${_dev_port}" \
        -e "DEV_PI=${_dev_pi}" \
        "${_dev_auth_args[@]}" \
        -e "CLAUDE_CODE_EFFORT_LEVEL=${CLAUDE_CODE_EFFORT_LEVEL:-max}" \
        -e "DEV_AUTOMATION_USER=${DEV_AUTOMATION_USER}" \
        -e "DEV_AUTOMATION_EMAIL=${DEV_AUTOMATION_EMAIL}" \
        -e "DEV_AUTOMATION_NAME=${DEV_AUTOMATION_NAME}" \
        -e "DEV_TEMPLATE_KEY=${_dev_template_key}" \
        -e "DEV_PROFILES=${_dev_profiles}" \
        -e "DEV_PODMAN_STORAGE_GIB=${_dev_podman_gib}" \
        ${DEV_PR_NUMBER:+-e "DEV_PR_NUMBER=${DEV_PR_NUMBER}"} \
        ${DEV_ISSUE_NUMBER:+-e "DEV_ISSUE_NUMBER=${DEV_ISSUE_NUMBER}"} \
        ${DEV_FORK_ORG:+-e "DEV_FORK_ORG=${DEV_FORK_ORG}"} \
        ${DEV_BRANCH_NAME:+-e "DEV_BRANCH_NAME=${DEV_BRANCH_NAME}"} \
        ${DEV_BASE_COMMIT:+-e "DEV_BASE_COMMIT=${DEV_BASE_COMMIT}"} \
        ${DEV_BACKPORT_PR:+-e "DEV_BACKPORT_PR=${DEV_BACKPORT_PR}"} \
        ${DEV_BACKPORT_SOURCE_URL:+-e "DEV_BACKPORT_SOURCE_URL=${DEV_BACKPORT_SOURCE_URL}"} \
        ${DEV_BACKPORT_MERGE_COMMIT:+-e "DEV_BACKPORT_MERGE_COMMIT=${DEV_BACKPORT_MERGE_COMMIT}"} \
        ${DEV_BACKPORT_BRANCH:+-e "DEV_BACKPORT_BRANCH=${DEV_BACKPORT_BRANCH}"} \
        ${DEV_BACKPORT_TARGET:+-e "DEV_BACKPORT_TARGET=${DEV_BACKPORT_TARGET}"} \
        ${DEV_BACKPORT_ISSUE:+-e "DEV_BACKPORT_ISSUE=${DEV_BACKPORT_ISSUE}"} \
        ${DEV_RESOLVE_PR:+-e "DEV_RESOLVE_PR=${DEV_RESOLVE_PR}"} \
        ${DEV_RESOLVE_PR_URL:+-e "DEV_RESOLVE_PR_URL=${DEV_RESOLVE_PR_URL}"} \
        ${DEV_RESOLVE_HEAD_REF:+-e "DEV_RESOLVE_HEAD_REF=${DEV_RESOLVE_HEAD_REF}"} \
        ${DEV_RESOLVE_HEAD_REPO:+-e "DEV_RESOLVE_HEAD_REPO=${DEV_RESOLVE_HEAD_REPO}"} \
        ${DEV_RESOLVE_BASE_REF:+-e "DEV_RESOLVE_BASE_REF=${DEV_RESOLVE_BASE_REF}"} \
        ${DEV_RESOLVE_ISSUE_URL:+-e "DEV_RESOLVE_ISSUE_URL=${DEV_RESOLVE_ISSUE_URL}"} \
        ${DEV_RESOLVE_CONTEXT:+-e "DEV_RESOLVE_CONTEXT=${DEV_RESOLVE_CONTEXT}"} \
        ${DEV_RESOLVE_MODE:+-e "DEV_RESOLVE_MODE=${DEV_RESOLVE_MODE}"} \
        -p "127.0.0.1::2222" \
        "${_dev_volumes[@]}" \
        "${_dev_bob_secret[@]}" \
        "$DEV_IMAGE"; then
        _dev_release_proxy_port "$_dev_name"
        return 1
    fi
    _dev_remember_container "$_dev_name"
}

_dev_ssh_port() {
    local _dev_name="$1"
    podman port "$_dev_name" 2222/tcp 2>/dev/null | cut -d: -f2
}

_DEV_WAS_STOPPED=false

# Poll until the container answers SSH. A krun microVM boot + full entrypoint
# (mounts, firewall, workspace, and sshd only at the very end) takes well over a
# fixed short sleep, so commands must wait for readiness. Requires the SSH config
# entry (Host <name>) to already exist.
_dev_wait_ssh() {
    local _dev_name="$1"
    local _dev_max="${2:-120}"
    # Bound each probe: ConnectTimeout caps only the TCP connect, so an ssh that
    # wedges after connecting (e.g. a broken system krb5 config stalling GSSAPI)
    # would otherwise never return and the cap below would never be reached.
    local _dev_probe="${DEV_SSH_PROBE_TIMEOUT:-10}"
    local _dev_deadline=$(( SECONDS + _dev_max ))
    while ! timeout -k 1 "$_dev_probe" ssh -q -o ConnectTimeout=1 -o BatchMode=yes "$_dev_name" true &>/dev/null; do
        (( SECONDS >= _dev_deadline )) && return 1
        sleep 2
    done
}

# When an SSH-readiness wait gives up, explain whether the container is wedged
# (up, but sshd never came up — first-run setup likely hung before starting it)
# or simply not running, and what to do about it. The callers print it to stderr.
_dev_ssh_unreachable_hint() {
    local _dev_name="$1"
    if _dev_container_running "$_dev_name"; then
        echo "Container '${_dev_name}' is running but sshd never became reachable — first-run setup may have hung before starting sshd."
        echo "  Inspect: podman logs ${_dev_name}"
        echo "  Remove:  dev delete --dont-sync ${_dev_name}"
    else
        echo "Container '${_dev_name}' is not running — see 'podman logs ${_dev_name}'."
    fi
}

_dev_ensure_running() {
    local _dev_name="$1"
    _DEV_WAS_STOPPED=false
    if ! _dev_container_running "$_dev_name"; then
        _DEV_WAS_STOPPED=true
        _dev_ensure_proxy "$_dev_name"
        podman start "$_dev_name" >/dev/null
        _dev_update_ssh_config "$_dev_name"
        if ! _dev_wait_ssh "$_dev_name"; then
            echo "Error: container '${_dev_name}' did not become reachable via SSH in time" >&2
            _dev_ssh_unreachable_hint "$_dev_name" >&2
            return 1
        fi
    else
        _dev_update_ssh_config "$_dev_name"
    fi
}

_dev_stop_if_was_stopped() {
    local _dev_name="$1"
    if [[ "$_DEV_WAS_STOPPED" == true ]]; then
        # `podman stop` ends in a SIGKILL of the microVM (its PID 1 ignores
        # SIGTERM), which throws away whatever the guest has not flushed to the
        # bounded disk yet — such as the git files a dev command just wrote.
        # Flush first; a plain `sync` needs no privileges.
        _dev_ssh_cmd "$_dev_name" sync </dev/null 2>/dev/null || true
        # Copy out a PR review while the container is still up, so `dev delete` can
        # save it later without restarting the container (no-op for others).
        _dev_review_stash_capture "$_dev_name" || true
        podman stop "$_dev_name" >/dev/null
        _dev_maybe_stop_proxy "$_dev_name" || true
    fi
}

# Commit the container's workspace and push it to <branch> on the automation
# fork (dev-workspace-sync.sh). The image's sanitizer may be older than the
# host's, so the container gets a copy.
_dev_sync_workspace() {
    local _dev_name="$1"
    local _dev_branch="$2"
    local _dev_shown
    # Without a source checkout, git -C "" reads the current directory's
    # repository, the one dev see uses then.
    _dev_shown=$(git -C "$(_dev_container_src_dir "$_dev_name")" \
        rev-parse -q --verify "refs/dev-shown/${_dev_name}" 2>/dev/null) || _dev_shown=""
    scp -q "${DEV_SCRIPTS_DIR}/dev-git-sanitize.sh" "${_dev_name}:/tmp/dev-git-sanitize.sh" || return 1
    _dev_ssh_cmd "$_dev_name" "bash -s -- '${_dev_branch}' ${_dev_shown}" \
        < "${DEV_SCRIPTS_DIR}/dev-workspace-sync.sh"
}

# A study container's workspace is no git repository: what the agents produced
# exists only on its bounded disk. Save it — /workspace without the read-only
# material at /workspace/<subject> — to a tarball in DEV_STUDY_SAVE_DIR (pruned
# by `dev sync` after DEV_BACKUP_MAX_AGE_DAYS) and print the tarball's path.
# The container must be running. tar's exit code 1 (a file changed while it was
# read) still makes a complete archive.
_dev_study_save_workspace() {
    local _dev_name="$1" _dev_subject _dev_file
    _dev_subject=$(_dev_container_template_key "$_dev_name")
    _dev_subject="${_dev_subject#*/}"
    mkdir -p "$DEV_STUDY_SAVE_DIR"
    _dev_file=$(mktemp --suffix=.tar.gz "${DEV_STUDY_SAVE_DIR}/${_dev_name}-$(date +%s)-XXXX") || return 1
    if ! _dev_ssh_cmd "$_dev_name" \
        "tar --one-file-system --exclude='./${_dev_subject}' -C /workspace -czf - .; [ \$? -le 1 ]" \
        < /dev/null > "$_dev_file"; then
        rm -f "$_dev_file"
        return 1
    fi
    echo "$_dev_file"
}

# What `dev recreate` carries over to the new container besides the workspace:
# the agents' sessions and everything else they keep, relative to /. Left out
# are what the image or the entrypoint provides (settings, instructions: the
# new container's own stay), credentials (none may leave the VM; agy's is
# revoked by dev delete anyway) and caches and per-process state, which the
# agents rebuild. A file the image or entrypoint starts to provide under these
# directories belongs in the excludes too. Paths that do not exist are skipped.
readonly -a DEV_AGENT_STATE_PATHS=(
    home/dev/.claude home/dev/.pi/agent home/dev/.gemini home/dev/.bob
    home/dev/.config/dev-sandbox workspace/.reviews tmp/workspace
)
readonly -a DEV_AGENT_STATE_EXCLUDES=(
    home/dev/.claude/settings.json home/dev/.claude/CLAUDE.md
    home/dev/.claude/cache home/dev/.claude/backups home/dev/.claude/debug
    home/dev/.claude/shell-snapshots home/dev/.claude/sessions home/dev/.claude/statsig home/dev/.claude/ide
    home/dev/.pi/agent/settings.json home/dev/.pi/agent/models.json home/dev/.pi/agent/AGENTS.md
    home/dev/.pi/agent/auth.json home/dev/.pi/agent/install home/dev/.pi/agent/bin
    home/dev/.pi/agent/models-store.json
    home/dev/.gemini/GEMINI.md home/dev/.gemini/antigravity-cli/settings.json 'home/dev/.gemini/*oauth*'
    home/dev/.bob/settings.json home/dev/.bob/trustedFolders.json home/dev/.bob/AGENTS.md
    home/dev/.bob/.env home/dev/.bob/settings/auth-secrets.json home/dev/.bob/tmp
)

# Save the agents' state of running container <name> (DEV_AGENT_STATE_PATHS)
# to a new tarball in DEV_STUDY_SAVE_DIR (mode 600, pruned by dev sync after
# DEV_BACKUP_MAX_AGE_DAYS) and echo its path. The host only stores the stream:
# it never unpacks what comes from the VM, and takes at most what the
# container's bounded disk can hold. Fails when anything goes wrong, so that
# dev recreate deletes nothing it could not save.
_dev_save_agent_state() {
    local _dev_name="$1" _dev_file _dev_max _dev_p _dev_list="" _dev_excl=""
    _dev_max=$(stat -c %s "${DEV_DISK_DIR}/${_dev_name}.img") || return 1
    for _dev_p in "${DEV_AGENT_STATE_PATHS[@]}"; do _dev_list+=" ${_dev_p}"; done
    for _dev_p in "${DEV_AGENT_STATE_EXCLUDES[@]}"; do _dev_excl+=" --exclude='${_dev_p}'"; done
    mkdir -p "$DEV_STUDY_SAVE_DIR"
    _dev_file=$(mktemp --suffix=.tar.gz "${DEV_STUDY_SAVE_DIR}/${_dev_name}-agents-$(date +%s)-XXXX") || return 1
    # tar exits 1 when a file changed while it was read (an agent still
    # writing): the archive is complete, with that file as it was then.
    if ! _dev_ssh_cmd "$_dev_name" \
        "cd / && for p in${_dev_list}; do [ -e \"\$p\" ] && printf '%s\n' \"\$p\"; done | tar --one-file-system${_dev_excl} -czf - -T -; [ \$? -le 1 ]" \
        < /dev/null | head -c "$_dev_max" > "$_dev_file" \
        || (( $(stat -c %s "$_dev_file") >= _dev_max )); then
        rm -f "$_dev_file"
        return 1
    fi
    echo "$_dev_file"
}

# Unpack tarball <file> of _dev_save_agent_state in running container <name>,
# as dev, inside the VM.
_dev_restore_agent_state() {
    _dev_ssh_cmd "$1" "tar -C / -xzf -" < "$2"
}

# Replace <dest> with the files the agents made in running study container
# <name>: the regular files of /workspace, without the material, at the same
# relative paths. The stream comes from the agent's side, so the host keeps
# nothing but regular files and directories (no symlinks or devices), made
# read-only (it is a snapshot: the next dev see replaces it), and takes at most
# what the container's bounded disk can hold.
_dev_study_fetch() {
    local _dev_name="$1" _dev_dest="$2" _dev_max
    _dev_max=$(stat -c %s "${DEV_DISK_DIR}/${_dev_name}.img") || return 1
    rm -rf "$_dev_dest"
    mkdir -p "$_dev_dest"
    _dev_ssh_cmd "$_dev_name" "cd /workspace && find . -xdev -type f -print0 | tar --null -T - -cf -" \
        < /dev/null | head -c "$_dev_max" | tar -C "$_dev_dest" -xf - || return 1
    find "$_dev_dest" -mindepth 1 ! -type f ! -type d -delete
    find "$_dev_dest" -type f -exec chmod 0444 {} +
}

# How file <agents-file> relates to <your-file>, the same relative path in the
# study directory: A (yours does not exist), = (same content), M (it differs).
_dev_study_mark() {
    if [[ ! -e "$2" ]]; then
        echo "A"
    elif cmp -s "$1" "$2"; then
        echo "="
    else
        echo "M"
    fi
}

_dev_ssh_cmd() {
    local _dev_name="$1"
    shift
    local _dev_sport
    _dev_sport=$(_dev_ssh_port "$_dev_name")
    if [[ -z "$_dev_sport" ]]; then
        echo "Error: could not determine SSH port for '${_dev_name}'" >&2
        return 1
    fi
    if [[ $# -eq 0 ]]; then
        local _dev_rc=0
        _dev_set_terminal_title "$_dev_name"
        ssh -qt "$_dev_name" "cd /workspace 2>/dev/null; exec \$SHELL -l" || _dev_rc=$?
        _dev_reset_terminal_title
        return "$_dev_rc"
    else
        ssh -q "$_dev_name" "$@"
    fi
}

_dev_remove_ssh_config() {
    local _dev_name="$1"
    local _dev_ssh_conf="/run/user/$(id -u)/dev-sandbox-ssh.conf"
    sed -i "/^# dev-sandbox: ${_dev_name}$/,/^$/d" "$_dev_ssh_conf" 2>/dev/null || true
}

_dev_update_ssh_config() {
    local _dev_name="$1"
    local _dev_sport
    _dev_sport=$(_dev_ssh_port "$_dev_name")
    if [[ -z "$_dev_sport" ]]; then
        return 1
    fi
    local _dev_ssh_conf="/run/user/$(id -u)/dev-sandbox-ssh.conf"

    _dev_remove_ssh_config "$_dev_name"

    # Write new entry (the same parameters as DEV_SSH_DIRECT_OPTS)
    cat >> "$_dev_ssh_conf" <<SSHENTRY
# dev-sandbox: ${_dev_name}
Host ${_dev_name}
    HostName 127.0.0.1
    Port ${_dev_sport}
    User dev
    IdentityFile ${DEV_KEYS_DIR}/id_ed25519_container
    IdentitiesOnly yes
    AddKeysToAgent yes
    StrictHostKeyChecking no
    UserKnownHostsFile /dev/null

SSHENTRY
}

_dev_check_container_pat() {
    local _dev_pat_file="${DEV_KEYS_DIR}/gh-pat-container"
    if [[ ! -f "$_dev_pat_file" ]]; then
        return 0
    fi

    local _dev_expiry_header
    _dev_expiry_header=$(GH_TOKEN="$(cat "$_dev_pat_file")" gh api /user -i 2>/dev/null \
        | grep -i 'Github-Authentication-Token-Expiration' \
        | sed 's/.*: //') || true

    if [[ -z "$_dev_expiry_header" ]]; then
        return 0
    fi

    local _dev_expiry_epoch _dev_now_epoch _dev_days_left
    _dev_expiry_epoch=$(date -d "$_dev_expiry_header" +%s 2>/dev/null) || return 0
    _dev_now_epoch=$(date +%s)
    _dev_days_left=$(( (_dev_expiry_epoch - _dev_now_epoch) / 86400 ))

    if (( _dev_days_left < 0 )); then
        echo "ERROR: Container GitHub token EXPIRED on ${_dev_expiry_header}" >&2
        echo "Rotate it: create a new fine-grained PAT and save to ${_dev_pat_file}" >&2
        return 1
    elif (( _dev_days_left <= 1 )); then
        echo "WARNING: Container GitHub token expires TOMORROW (${_dev_expiry_header})" >&2
    elif (( _dev_days_left <= 2 )); then
        echo "WARNING: Container GitHub token expires in ${_dev_days_left} days (${_dev_expiry_header})" >&2
    fi
}

_dev_ensure_ghcr_auth() {
    if ! podman login --get-login ghcr.io &>/dev/null; then
        echo "Re-authenticating to GHCR..."
        gh auth token | podman login ghcr.io -u "$DEV_GHCR_USER" --password-stdin
    fi
}

_dev_detect_template_from_cwd() {
    local _dev_cwd _dev_conf _dev_line _dev_src_dir
    _dev_cwd="$(pwd -P)"
    _dev_conf="${DEV_CONFIGS_DIR}/project-templates.conf"

    while IFS= read -r _dev_line; do
        [[ "$_dev_line" =~ ^[[:space:]]*# || -z "$_dev_line" ]] && continue
        [[ "$_dev_line" =~ ^DEFAULT\| ]] && continue
        _dev_src_dir=$(_dev_template_dir "$(echo "$_dev_line" | cut -d'|' -f2)" "$(echo "$_dev_line" | cut -d'|' -f6)")
        # Compare resolved paths: DEV_SOURCES_DIR may go through a symlink.
        if [[ -n "$_dev_src_dir" ]]; then
            _dev_src_dir=$(cd "$_dev_src_dir" 2>/dev/null && pwd -P) || _dev_src_dir=""
        fi
        if [[ -n "$_dev_src_dir" && ("$_dev_cwd" == "$_dev_src_dir" || "$_dev_cwd" == "$_dev_src_dir"/*) ]]; then
            echo "${_dev_line%%|*}"
            return 0
        fi
    done < "$_dev_conf"

    return 1
}

# ── Automation fork (the agent's GitHub account) ─────────────────────────────

readonly DEV_AUTOMATION_REMOTE="dev-automation"

_dev_git_ssh() {
    # -F /dev/null: ignore ~/.ssh/config so a personal `Host github.com`
    # IdentityFile (e.g. one added by key rotation) can't override the pinned
    # automation identity and push as the wrong GitHub account.
    echo "ssh -F /dev/null -i ${DEV_KEYS_DIR}/id_ed25519_dev_automation -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new"
}

_dev_automation_remote_url() {
    echo "git@github.com:${DEV_AUTOMATION_USER}/${1}.git"
}

# Make sure the host repo has the `dev-automation` remote pointing at the
# automation fork of <repo>.
_dev_ensure_automation_remote() {
    local _dev_src_dir="$1" _dev_repo="$2" _dev_url
    _dev_url=$(_dev_automation_remote_url "$_dev_repo")
    if ! git -C "$_dev_src_dir" remote get-url "$DEV_AUTOMATION_REMOTE" &>/dev/null; then
        echo "Adding remote '${DEV_AUTOMATION_REMOTE}' -> ${_dev_url}"
        git -C "$_dev_src_dir" remote add "$DEV_AUTOMATION_REMOTE" "$_dev_url"
    elif [[ "$(git -C "$_dev_src_dir" remote get-url "$DEV_AUTOMATION_REMOTE")" != "$_dev_url" ]]; then
        git -C "$_dev_src_dir" remote set-url "$DEV_AUTOMATION_REMOTE" "$_dev_url"
    fi
}

# Default branch of the host repo's origin (main/master), without network.
_dev_default_branch() {
    local _dev_src_dir="$1" _dev_b
    if _dev_b=$(git -C "$_dev_src_dir" symbolic-ref -q --short refs/remotes/origin/HEAD 2>/dev/null); then
        echo "${_dev_b#origin/}"
        return 0
    fi
    for _dev_b in main master; do
        if git -C "$_dev_src_dir" rev-parse -q --verify "refs/remotes/origin/${_dev_b}" >/dev/null 2>&1; then
            echo "$_dev_b"
            return 0
        fi
    done
    return 1
}

# Set by _dev_push_to_container_branch: the upstream commit the pushed branch
# is based on (see _dev_write_base), and the commit pushed (the sanitized copy
# of <rev>).
_DEV_PUSHED_BASE=""
_DEV_PUSHED_HEAD=""

# Push the host's <rev> to <branch> (default dev-auto/<name>/main) on the
# automation fork. Every commit that is not already on the upstream repo
# (origin's branches and tags) is first rewritten by dev-git-sanitize.sh so that
# no commit message references a GitHub issue or PR — otherwise GitHub would
# list the automation fork in the issue's timeline. The host branch itself is
# never changed.
# Usage: _dev_push_to_container_branch <src-dir> <name> <rev> [<repo>] [<branch>]
_dev_push_to_container_branch() {
    local _dev_src_dir="$1" _dev_name="$2" _dev_rev="$3"
    local _dev_repo _dev_branch _dev_head _dev_new _dev_count _dev_commits=() _dev_oldest
    _dev_repo="${4:-$(_dev_container_template_key "$_dev_name")}"
    _dev_repo="${_dev_repo#*/}"
    _dev_branch="${5:-dev-auto/${_dev_name}/main}"

    # Upstream refs must be current, otherwise upstream commits the container
    # already has could be mistaken for branch commits and get rewritten.
    # --no-write-fetch-head: callers may hold a FETCH_HEAD of their own (dev see
    # fetches the container's branch before it backs up the host's), and this
    # fetch must not replace it with origin's first branch.
    if ! git -C "$_dev_src_dir" fetch -q --no-write-fetch-head origin 2>/dev/null; then
        echo "Error: could not fetch origin in ${_dev_src_dir} (needed to tell your commits from upstream ones)" >&2
        return 1
    fi
    _dev_head=$(git -C "$_dev_src_dir" rev-parse --verify "${_dev_rev}^{commit}") || return 1
    mapfile -t _dev_commits < <(git -C "$_dev_src_dir" rev-list "$_dev_head" --not --remotes=origin --tags)
    _dev_count=${#_dev_commits[@]}
    if (( _dev_count > 100 )); then
        echo "Error: ${_dev_count} commits on ${_dev_rev} are not on origin; refusing to rewrite that many (is origin the upstream repo?)" >&2
        return 1
    fi
    # The upstream commit the branch is based on (parent of its oldest own
    # commit along the first parents): recorded in the container as .base, see
    # _dev_write_base. The rewrite below does not change it.
    _DEV_PUSHED_BASE="$_dev_head"
    if (( _dev_count > 0 )); then
        _dev_oldest=$(git -C "$_dev_src_dir" rev-list --first-parent "$_dev_head" --not --remotes=origin --tags | tail -n1)
        _DEV_PUSHED_BASE=$(git -C "$_dev_src_dir" rev-parse -q --verify "${_dev_oldest}^" 2>/dev/null) || _DEV_PUSHED_BASE=""
    fi
    _dev_new=$("${DEV_SCRIPTS_DIR}/dev-git-sanitize.sh" -C "$_dev_src_dir" "$_dev_head" "${_dev_commits[@]}") || return 1
    _DEV_PUSHED_HEAD="$_dev_new"

    echo "Pushing to ${_dev_branch} on ${DEV_AUTOMATION_USER}/${_dev_repo}..."
    GIT_SSH_COMMAND="$(_dev_git_ssh)" \
        git -C "$_dev_src_dir" push -f "$(_dev_automation_remote_url "$_dev_repo")" \
        "${_dev_new}:refs/heads/${_dev_branch}"
}

# ── What the host gave a container (dev see's integrity check) ───────────────
# refs/dev-shown/<container> in the project's host repo is the commit dev show
# or dev . last pushed to the container's branch, as pushed (the sanitized
# copy). The container may only add commits on top of it: dev see refuses a
# branch that lost any of its commits that are not upstream. A ref outside
# refs/heads, so `git branch` and IDEs do not list it; the container cannot
# touch it.
_dev_record_shown() {
    git -C "$1" update-ref "refs/dev-shown/$2" "$3"
}

# Forget it when the container's branch was replaced by something the host did
# not push (a PR refresh), or the container is gone. <src-dir> may be "".
_dev_forget_shown() {
    [[ -n "$1" ]] || return 0
    git -C "$1" update-ref -d "refs/dev-shown/$2" 2>/dev/null || true
}

# Record in /workspace/.base the upstream commit the container's branch is
# based on; reviews diff against it. The workspace is a shallow clone whose
# history of the upstream branch ends at the clone, so git there cannot find
# the merge base of a branch that started from an older commit. Excluded from
# git like .pr and .issue.
_dev_write_base() {
    local _dev_name="$1" _dev_base="$2"
    [[ "$_dev_base" =~ ^[0-9a-f]{40}$ ]] || return 0
    _dev_ssh_cmd "$_dev_name" "cd /workspace && printf '%s\n' '${_dev_base}' > .base && { grep -qxF '.base' .git/info/exclude 2>/dev/null || echo '.base' >> .git/info/exclude; }" </dev/null 2>/dev/null \
        || echo "WARNING: could not record the branch's base commit in the container (.base)" >&2
}

# Rewrite the given commits inside a container (see dev-git-sanitize.sh) and
# move the workspace's HEAD to the result. Used after a PR or fork branch was
# fetched from GitHub into the container.
_dev_sanitize_in_container() {
    local _dev_name="$1"
    shift
    local _dev_new
    (( $# > 0 )) || return 0
    _dev_new=$(_dev_ssh_cmd "$_dev_name" "bash -s -- -C /workspace HEAD $*" \
        < "${DEV_SCRIPTS_DIR}/dev-git-sanitize.sh") || return 1
    _dev_ssh_cmd "$_dev_name" "git -C /workspace reset -q --soft '${_dev_new}'"
}

# Commits of a PR as GitHub lists them (base...head), oldest first.
_dev_pr_commits() {
    gh pr view "$2" --repo "$1" --json commits --jq '.commits[].oid' 2>/dev/null
}

# Commits of <org>:<branch> that are not on the upstream default branch.
_dev_fork_branch_commits() {
    local _dev_tkey="$1" _dev_org="$2" _dev_branch="$3" _dev_default
    _dev_default=$(gh repo view "$_dev_tkey" --json defaultBranchRef --jq '.defaultBranchRef.name' 2>/dev/null) || return 1
    gh api --paginate "repos/${_dev_tkey}/compare/${_dev_default}...${_dev_org}:${_dev_branch}" \
        --jq '.commits[].sha' 2>/dev/null
}

# Delete branches on the automation fork of <repo> that nothing needs any more:
# dev-auto/<container>/* of containers that no longer exist, and
# dev-auto/<container>/backup-{see,show}/<timestamp> older than
# DEV_BACKUP_MAX_AGE_DAYS. `dev delete` normally removes a container's branches;
# this catches containers removed otherwise (podman rm, failed delete).
# Anything below dev-auto/<container>/backup/ (the dev see/show backups' old
# name) goes at once: while it exists, the container's auto-backup cannot push
# dev-auto/<container>/backup. What they backed up is in the host's (see) or
# the container's (show) reflog.
_dev_prune_automation_fork() {
    local _dev_src_dir="$1" _dev_repo="$2"
    local _dev_url _dev_ref _dev_branch _dev_cname _dev_rest _dev_ts _dev_now _dev_max_age
    local _dev_delete=()
    _dev_url=$(_dev_automation_remote_url "$_dev_repo")
    _dev_now=$(date +%s)
    _dev_max_age=$(( DEV_BACKUP_MAX_AGE_DAYS * 86400 ))

    while read -r _dev_ref; do
        [[ -z "$_dev_ref" ]] && continue
        _dev_branch="${_dev_ref#refs/heads/}"
        [[ "$_dev_branch" =~ ^dev-auto/([^/]+)(/.*)?$ ]] || continue
        _dev_cname="${BASH_REMATCH[1]}"
        _dev_rest="${BASH_REMATCH[2]:-}"
        if ! _dev_container_exists "$_dev_cname"; then
            echo "  ${_dev_branch} — no container '${_dev_cname}', deleting from ${DEV_AUTOMATION_USER}/${_dev_repo}..."
            _dev_delete+=("$_dev_ref")
        elif [[ "$_dev_rest" =~ ^/backup-(see|show)/([0-9]+)$ ]]; then
            _dev_ts="${BASH_REMATCH[2]}"
            if (( _dev_now - _dev_ts > _dev_max_age )); then
                echo "  ${_dev_branch} — backup older than ${DEV_BACKUP_MAX_AGE_DAYS} days, deleting..."
                _dev_delete+=("$_dev_ref")
            fi
        elif [[ "$_dev_rest" == /backup/* ]]; then
            echo "  ${_dev_branch} — blocks the auto-backup branch dev-auto/${_dev_cname}/backup, deleting..."
            _dev_delete+=("$_dev_ref")
        fi
    done < <(GIT_SSH_COMMAND="$(_dev_git_ssh)" \
        git -C "$_dev_src_dir" ls-remote --refs "$_dev_url" 'refs/heads/dev-auto/*' 2>/dev/null | awk '{print $2}')

    if (( ${#_dev_delete[@]} > 0 )); then
        GIT_SSH_COMMAND="$(_dev_git_ssh)" \
            git -C "$_dev_src_dir" push -q "$_dev_url" --delete "${_dev_delete[@]}" \
            || echo "WARNING: could not delete some branches on ${DEV_AUTOMATION_USER}/${_dev_repo}" >&2
    fi
}

# ── Per-PR review store (the previous-reviews repo) ──────────────────────────
# A review of someone else's PR runs in a throwaway container recreated for each
# push, so every run starts with an empty .reviews/ and the reviewers re-derive
# (and often restate) things you already judged. To carry context across pushes,
# the review is copied out to a host stash while the container is up (end of
# `dev review`, or when a dev command stops it); `dev delete` pushes that stash to
# a PRIVATE repo under your own account, one branch per PR; the next
# `dev review <pr-url>` fetches it back into the container's .prev-reviews/ for the
# agents to read as untrusted prior notes, re-verified against the new push.
# `dev sync` drops a PR's branch once the PR is merged or closed, or when no
# review has refreshed it for DEV_REVIEW_MAX_AGE_DAYS.
#
# The store is under DEV_GHCR_USER (you), reached with your own host git
# credentials — never the automation key, never the proxy, never the container.
# The container holds only the automation account's read-only PAT and a public
# SSH key (the automation private key lives in the proxy jail, see _dev_run_proxy),
# so a compromised agent cannot push to or tamper with the store. Keep the
# automation account off the repo's collaborators.
readonly DEV_REVIEWS_REPO="previous-reviews"
readonly DEV_REVIEW_MAX_AGE_DAYS=30

# SSH URL of the store, under your account, pushed/fetched with your default host
# git identity (no GIT_SSH_COMMAND override — not the automation key).
_dev_reviews_repo_url() {
    echo "git@github.com:${DEV_GHCR_USER}/${DEV_REVIEWS_REPO}.git"
}

# Host-side copy of a container's latest review, captured while the container is up
# so `dev delete` can push it without restarting the by-then-exited container.
_dev_review_stash_path() {
    echo "${XDG_CACHE_HOME:-${HOME}/.cache}/dev-sandbox-review/${1}.store.md"
}

# The branch that holds a PR's carried-over review: pr/<owner>/<repo>/<number>.
_dev_review_store_ref() {
    echo "pr/${1}/${2}/${3}"
}

# Parse a store ref — bare, or with any refs/heads/ or refs/remotes/<x>/ prefix —
# into "owner<TAB>repo<TAB>number". Non-zero, no output, when it is not one.
_dev_review_parse_ref() {
    [[ "$1" =~ (^|/)pr/([^/]+)/([^/]+)/([0-9]+)$ ]] || return 1
    printf '%s\t%s\t%s\n' "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" "${BASH_REMATCH[4]}"
}

# Neutralise a review before it is stored or fed to the next agent: drop control
# and escape bytes so a crafted review cannot drive a terminal, but keep tab and
# newline and leave UTF-8 (the cards' box-drawing) untouched. stdin -> stdout.
_dev_sanitize_review_text() {
    LC_ALL=C tr -d '\000-\010\013-\037\177'
}

# Whether `dev sync` should drop a stored PR review. A merged or closed PR goes
# at once; an open PR, or one whose state could not be read (UNKNOWN), is kept
# until its last review is older than <max-age-seconds>. Echoes delete | keep.
_dev_review_prune_decision() {
    local _state="${1^^}" _age="$2" _max="$3"
    case "$_state" in
        MERGED|CLOSED) echo "delete"; return 0 ;;
    esac
    if (( _age > _max )); then echo "delete"; else echo "keep"; fi
}

# Print the newest review in the container's .reviews/ — exactly what `dev follow`
# shows (newest *.md by mtime) — to stdout. Non-zero, no output, when none.
_dev_review_newest_in_container() {
    local _name="$1" _remote
    _remote='f=$(find /workspace/.reviews -name "*.md" -printf "%T@ %p\n" 2>/dev/null | sort -rn | head -1); p=${f#* }; [ -n "$p" ] && [ -f "$p" ] && cat "$p"'
    ssh -q "$_name" "$_remote" </dev/null 2>/dev/null
}

# Copy a PR-review container's newest review out to the host stash while it is
# still running (called at the end of `dev review` and before a dev command stops
# the container). The content is sanitised here, once. No-op for non-PR-review
# containers or when there is no review yet. Best-effort.
_dev_review_stash_capture() {
    local _name="$1" _stash _dir _content
    _dev_container_is_pr_review "$_name" || return 0
    _content=$(_dev_review_newest_in_container "$_name") || return 0
    [[ -n "${_content//[[:space:]]/}" ]] || return 0
    _stash=$(_dev_review_stash_path "$_name")
    _dir=$(dirname "$_stash")
    mkdir -p "$_dir" || return 0
    printf '%s\n' "$_content" | _dev_sanitize_review_text > "$_stash"
}

# Visibility of the store via the host gh (authed as you, so it can read your own
# repo): private | public | unknown. Only a confirmed-public repo blocks a push.
_dev_reviews_private_state() {
    local _priv
    _priv=$(gh repo view "${DEV_GHCR_USER}/${DEV_REVIEWS_REPO}" --json isPrivate --jq '.isPrivate' 2>/dev/null) || _priv=""
    case "$_priv" in
        true)  echo private ;;
        false) echo public ;;
        *)     echo unknown ;;
    esac
}

# Ensure the private review store repo exists on your account. Host-side and
# idempotent; `dev install` calls it so a fresh machine needs no manual setup.
# Echoes: exists | created | failed.
_dev_reviews_ensure_repo() {
    if gh repo view "${DEV_GHCR_USER}/${DEV_REVIEWS_REPO}" >/dev/null 2>&1; then
        echo exists
        return 0
    fi
    if gh repo create "${DEV_GHCR_USER}/${DEV_REVIEWS_REPO}" --private \
        --description "dev-sandbox: per-PR review notes carried across pushes" >/dev/null 2>&1; then
        echo created
        return 0
    fi
    echo failed
    return 1
}

# Push a PR's captured review (the host stash) to the store, one branch per PR,
# latest only (force-pushed). Reads the host stash, so it never restarts the
# (by now exited) container. Entirely host-side with your own git credentials: the
# container and the proxy are not involved. Scope: a review of someone else's PR.
# Best-effort — it never blocks `dev delete`. Removes the stash afterwards.
_dev_review_store_push() {
    local _name="$1" _tkey _owner _repo _number _stash _content _ref _url _tmp _rc
    _dev_container_is_pr_review "$_name" || return 0
    _stash=$(_dev_review_stash_path "$_name")
    # If nothing was captured but the container happens to still be running, grab it
    # now (no restart). If it is stopped and there is no stash, skip — never restart
    # a container just to read its review (you never delete from inside one).
    if [[ ! -s "$_stash" ]] && _dev_container_running "$_name"; then
        _dev_review_stash_capture "$_name" || true
    fi
    [[ -s "$_stash" ]] || return 0
    _tkey=$(_dev_container_template_key "$_name")
    _number=$(_dev_container_pr_number "$_name")
    _owner="${_tkey%%/*}"
    _repo="${_tkey#*/}"
    [[ -n "$_owner" && -n "$_repo" && "$_number" =~ ^[0-9]+$ ]] || return 0
    _content=$(cat "$_stash" 2>/dev/null) || _content=""
    [[ -n "${_content//[[:space:]]/}" ]] || { rm -f "$_stash"; return 0; }

    if [[ "$(_dev_reviews_private_state)" == public ]]; then
        echo "WARNING: ${DEV_GHCR_USER}/${DEV_REVIEWS_REPO} is PUBLIC — refusing to save the review there. Make it private." >&2
        return 0
    fi

    _ref=$(_dev_review_store_ref "$_owner" "$_repo" "$_number")
    _url=$(_dev_reviews_repo_url)
    _tmp=$(mktemp -d)
    _rc=0
    (
        cd "$_tmp" || exit 1
        git init -q
        cp "$_stash" previous-review.md   # already sanitised at capture
        git add previous-review.md
        git -c user.name="dev-sandbox" -c user.email="dev-sandbox@localhost" \
            commit -q -m "review ${_owner}/${_repo} PR ${_number}"
        git push -q -f "$_url" "HEAD:refs/heads/${_ref}"
    ) || _rc=$?
    rm -rf "$_tmp"
    if (( _rc == 0 )); then
        echo "Saved this PR's review to ${DEV_GHCR_USER}/${DEV_REVIEWS_REPO} (${_ref})."
    else
        echo "WARNING: could not save the review to ${DEV_GHCR_USER}/${DEV_REVIEWS_REPO} — skipped" >&2
    fi
    rm -f "$_stash"
    return 0
}

# Fetch a PR's stored review from the store; print it to stdout. Non-zero, no
# output, when there is none. Host-side, your own git credentials.
_dev_review_store_fetch() {
    local _owner="$1" _repo="$2" _number="$3" _ref _url _tmp _content
    _ref=$(_dev_review_store_ref "$_owner" "$_repo" "$_number")
    _url=$(_dev_reviews_repo_url)
    _tmp=$(mktemp -d)
    _content=""
    if git -C "$_tmp" init -q \
        && git -C "$_tmp" fetch -q --depth 1 "$_url" "refs/heads/${_ref}" 2>/dev/null; then
        _content=$(git -C "$_tmp" show FETCH_HEAD:previous-review.md 2>/dev/null) || _content=""
    fi
    rm -rf "$_tmp"
    [[ -n "$_content" ]] || return 1
    printf '%s\n' "$_content"
}

# Carry a PR's stored review into a freshly set-up PR-review container, as
# .prev-reviews/previous-review.md, for the reviewers to read as untrusted prior
# notes (see configs/review-prompts/base.txt). Host-side fetch + scp; the content
# is re-sanitised on the way in. Best-effort — it never fails the review.
_dev_review_inject() {
    local _name="$1" _tkey _owner _repo _number _content _tmp
    _dev_container_is_pr_review "$_name" || return 0
    _tkey=$(_dev_container_template_key "$_name")
    _number=$(_dev_container_pr_number "$_name")
    _owner="${_tkey%%/*}"
    _repo="${_tkey#*/}"
    [[ -n "$_owner" && -n "$_repo" && "$_number" =~ ^[0-9]+$ ]] || return 0

    _content=$(_dev_review_store_fetch "$_owner" "$_repo" "$_number") || return 0   # none stored
    _dev_wait_ssh "$_name" || return 0

    _tmp=$(mktemp)
    printf '%s\n' "$_content" | _dev_sanitize_review_text > "$_tmp"
    if ssh -q "$_name" "mkdir -p /workspace/.prev-reviews && { grep -qxF '.prev-reviews' /workspace/.git/info/exclude 2>/dev/null || echo '.prev-reviews' >> /workspace/.git/info/exclude; }" </dev/null 2>/dev/null \
        && scp -q "$_tmp" "${_name}:/workspace/.prev-reviews/previous-review.md" 2>/dev/null; then
        echo "Carried this PR's previous review into .prev-reviews/ for the reviewers."
    fi
    rm -f "$_tmp"
    return 0
}

# Drop stored PR reviews nothing needs any more: the PR is merged or closed, or
# no review has refreshed it for DEV_REVIEW_MAX_AGE_DAYS. Runs from `dev sync`,
# host-side with your own git credentials. One batched shallow fetch gives every
# branch's tip date; gh gives each PR's state (a gh failure never deletes on merge
# grounds — only the age catch-all applies then).
_dev_prune_review_store() {
    local _url _tmp _now _max _parsed _owner _repo _number _state _age _date _ref _decision
    local _delete=()
    _url=$(_dev_reviews_repo_url)
    _now=$(date +%s)
    _max=$(( DEV_REVIEW_MAX_AGE_DAYS * 86400 ))
    _tmp=$(mktemp -d)

    if ! git -C "$_tmp" init -q \
        || ! git -C "$_tmp" fetch -q --depth 1 "$_url" '+refs/heads/pr/*:refs/remotes/rev/pr/*' 2>/dev/null; then
        rm -rf "$_tmp"
        return 0   # empty or unreachable store — nothing to prune
    fi

    echo "Pruning stored PR reviews in ${DEV_GHCR_USER}/${DEV_REVIEWS_REPO}..."
    while read -r _date _ref; do
        [[ -n "$_ref" && -n "$_date" ]] || continue
        _parsed=$(_dev_review_parse_ref "$_ref") || continue
        IFS=$'\t' read -r _owner _repo _number <<< "$_parsed"
        _state=$(gh pr view "$_number" --repo "${_owner}/${_repo}" --json state --jq '.state' 2>/dev/null) || _state="UNKNOWN"
        [[ -n "$_state" ]] || _state="UNKNOWN"
        _age=$(( _now - _date ))
        _decision=$(_dev_review_prune_decision "$_state" "$_age" "$_max")
        if [[ "$_decision" == delete ]]; then
            echo "  ${_owner}/${_repo} PR ${_number} — ${_state}, $(( _age / 86400 ))d since last review — deleting"
            _delete+=("refs/heads/$(_dev_review_store_ref "$_owner" "$_repo" "$_number")")
        fi
    done < <(git -C "$_tmp" for-each-ref --format='%(committerdate:unix) %(refname)' 'refs/remotes/rev/' 2>/dev/null)

    if (( ${#_delete[@]} > 0 )); then
        git -C "$_tmp" push -q "$_url" --delete "${_delete[@]}" 2>/dev/null \
            || echo "WARNING: could not delete some stored reviews in ${DEV_GHCR_USER}/${DEV_REVIEWS_REPO}" >&2
    fi
    rm -rf "$_tmp"
}

# ── Per-container agent-state store (the agent-state repo) ───────────────────
# An agent's session state — transcripts, to-dos, memory (DEV_AGENT_STATE_PATHS,
# minus DEV_AGENT_STATE_EXCLUDES) — lives only in the container's bounded disk.
# dev recreate already saves and restores it, but a plain dev delete did not, so
# deleting a container once lost the "what is left to do" that the /workspace
# auto-backup never holds. This store keeps it: captured host-side from the live
# container and pushed, one branch per container, to a PRIVATE repo on your own
# account. dev delete pushes the latest (and drops it at once when the linked
# issue/PR is already closed), dev see pushes when it changed, dev recreate pushes
# what it saved; dev sync prunes a branch once its linked issue/PR is
# closed/merged, or — with no linked issue — after DEV_AGENT_STATE_MAX_AGE_DAYS.
#
# Like the review store it is reached only host-side with your own git credentials
# (never the automation key, the proxy or the container) and never pushed to a
# public repo. A container only ever gets its OWN state back; it cannot reach the
# store. Credential files are dropped at capture (DEV_AGENT_STATE_EXCLUDES).
readonly DEV_AGENT_STATE_REPO="agent-state"
readonly DEV_AGENT_STATE_MAX_AGE_DAYS=15

# SSH URL of the store, under your account, your default host git identity (no
# GIT_SSH_COMMAND override — not the automation key).
_dev_agentstate_repo_url() {
    echo "git@github.com:${DEV_GHCR_USER}/${DEV_AGENT_STATE_REPO}.git"
}

# The branch that holds a container's state: state/<owner>/<repo>/<kind>/<id>.
# kind issue|pull is keyed by the number, kind none by the container name.
_dev_agentstate_store_ref() {
    echo "state/${1}/${2}/${3}/${4}"
}

# Parse a store ref — bare, or with any refs/heads/ or refs/remotes/<x>/ prefix —
# into "owner<TAB>repo<TAB>kind<TAB>id". issue/pull ids must be numeric. Non-zero,
# no output, when it is not one.
_dev_agentstate_parse_ref() {
    [[ "$1" =~ (^|/)state/([^/]+)/([^/]+)/(issue|pull|none)/([^/]+)$ ]] || return 1
    # Copy every group out before the inner =~ below overwrites BASH_REMATCH.
    local _dev_owner="${BASH_REMATCH[2]}" _dev_repo="${BASH_REMATCH[3]}" _dev_kind="${BASH_REMATCH[4]}" _dev_id="${BASH_REMATCH[5]}"
    if [[ "$_dev_kind" == issue || "$_dev_kind" == pull ]]; then
        [[ "$_dev_id" =~ ^[0-9]+$ ]] || return 1
    fi
    printf '%s\t%s\t%s\t%s\n' "$_dev_owner" "$_dev_repo" "$_dev_kind" "$_dev_id"
}

# The container name a store ref stands for, so dev state can find a container
# that is already gone: an issue -> <repo>-<n>, a PR -> <repo>-pr-<n> (see
# dev-issue.sh), otherwise the stored name itself.
_dev_agentstate_ref_container_name() {
    case "$3" in
        issue) echo "${2}-${4}" ;;
        pull)  echo "${2}-pr-${4}" ;;
        *)     echo "$4" ;;
    esac
}

# Whether a dev-see capture is worth pushing: a forced push always is; otherwise
# only when the state's signature changed (an empty or absent signature counts as
# changed, so nothing is skipped on doubt). Echoes push | skip.
_dev_agentstate_should_push() {
    local _dev_cur="$1" _dev_last="$2" _dev_force="${3:-false}"
    if [[ "$_dev_force" == true ]]; then echo push; return 0; fi
    if [[ -n "$_dev_cur" && "$_dev_cur" == "$_dev_last" ]]; then echo skip; else echo push; fi
}

# Visibility of the store via the host gh (authed as you): private | public |
# unknown. Only a confirmed-public repo blocks a push.
_dev_agentstate_private_state() {
    local _dev_priv
    _dev_priv=$(gh repo view "${DEV_GHCR_USER}/${DEV_AGENT_STATE_REPO}" --json isPrivate --jq '.isPrivate' 2>/dev/null) || _dev_priv=""
    case "$_dev_priv" in
        true)  echo private ;;
        false) echo public ;;
        *)     echo unknown ;;
    esac
}

# Ensure the private agent-state repo exists on your account. Host-side and
# idempotent; dev install calls it. Echoes: exists | created | failed.
_dev_agentstate_ensure_repo() {
    if gh repo view "${DEV_GHCR_USER}/${DEV_AGENT_STATE_REPO}" >/dev/null 2>&1; then
        echo exists
        return 0
    fi
    if gh repo create "${DEV_GHCR_USER}/${DEV_AGENT_STATE_REPO}" --private \
        --description "dev-sandbox: per-container agent session state, recoverable after delete" >/dev/null 2>&1; then
        echo created
        return 0
    fi
    echo failed
    return 1
}

# The issue number a container was created for (dev-issue.sh's issue path sets
# DEV_ISSUE_NUMBER), empty when it is not an issue container.
_dev_container_issue_number() {
    podman inspect --format '{{range .Config.Env}}{{.}}{{"\n"}}{{end}}' "$1" 2>/dev/null \
        | sed -n 's/^DEV_ISSUE_NUMBER=//p' || true
}

# The store-ref parts of a live container — "owner<TAB>repo<TAB>kind<TAB>id". A PR
# container keys by its PR number, an issue container by its issue number, anything
# else by the container name (kind none). Non-zero when the template key has no
# owner/repo.
_dev_agentstate_container_ref() {
    local _dev_name="$1" _dev_tkey _dev_owner _dev_repo _dev_pr _dev_issue
    _dev_tkey=$(_dev_container_template_key "$_dev_name")
    _dev_owner="${_dev_tkey%%/*}"
    _dev_repo="${_dev_tkey#*/}"
    [[ -n "$_dev_owner" && -n "$_dev_repo" && "$_dev_owner" != "$_dev_repo" ]] || return 1
    _dev_pr=$(_dev_container_pr_number "$_dev_name")
    _dev_issue=$(_dev_container_issue_number "$_dev_name")
    if [[ "$_dev_pr" =~ ^[0-9]+$ ]]; then
        printf '%s\t%s\t%s\t%s\n' "$_dev_owner" "$_dev_repo" pull "$_dev_pr"
    elif [[ "$_dev_issue" =~ ^[0-9]+$ ]]; then
        printf '%s\t%s\t%s\t%s\n' "$_dev_owner" "$_dev_repo" issue "$_dev_issue"
    else
        printf '%s\t%s\t%s\t%s\n' "$_dev_owner" "$_dev_repo" none "$_dev_name"
    fi
}

# The state of a live container's linked issue/PR, read host-side with your own
# gh: CLOSED | MERGED | OPEN | NONE | UNKNOWN (gh unreachable).
_dev_agentstate_linked_state() {
    local _dev_name="$1" _dev_parsed _dev_owner _dev_repo _dev_kind _dev_id _dev_state
    _dev_parsed=$(_dev_agentstate_container_ref "$_dev_name") || { echo UNKNOWN; return 0; }
    IFS=$'\t' read -r _dev_owner _dev_repo _dev_kind _dev_id <<< "$_dev_parsed"
    case "$_dev_kind" in
        issue) _dev_state=$(gh issue view "$_dev_id" --repo "${_dev_owner}/${_dev_repo}" --json state --jq '.state' 2>/dev/null) || _dev_state="" ;;
        pull)  _dev_state=$(gh pr view "$_dev_id" --repo "${_dev_owner}/${_dev_repo}" --json state --jq '.state' 2>/dev/null) || _dev_state="" ;;
        *)     echo NONE; return 0 ;;
    esac
    [[ -n "$_dev_state" ]] && echo "${_dev_state^^}" || echo UNKNOWN
}

# Host path of a container's last-pushed state signature (the dev-see hash-guard).
_dev_agentstate_sig_path() {
    echo "${DEV_STUDY_SAVE_DIR}/${1}.agents.sig"
}

# A cheap signature (path, size, mtime of every kept file) of a running
# container's agent state, so dev see can skip a push when nothing changed.
_dev_agentstate_sig() {
    local _dev_name="$1" _dev_list="" _dev_p
    for _dev_p in "${DEV_AGENT_STATE_PATHS[@]}"; do _dev_list+=" ${_dev_p}"; done
    _dev_ssh_cmd "$_dev_name" \
        "cd / && for p in${_dev_list}; do [ -e \"\$p\" ] && find \"\$p\" -type f -printf '%p %s %T@\n'; done 2>/dev/null | LC_ALL=C sort | sha256sum | cut -d' ' -f1" \
        < /dev/null 2>/dev/null
}

# A short, deterministic "what was left to do" for a running container, generated
# INSIDE it by dev-agent-state-view.sh (no agent). Sanitised on the way out.
# Best-effort: empty when it cannot be produced.
_dev_agentstate_view_capture() {
    local _dev_name="$1"
    scp -q "${DEV_SCRIPTS_DIR}/dev-agent-state-view.sh" "${_dev_name}:/tmp/dev-agent-state-view.sh" 2>/dev/null || return 0
    _dev_ssh_cmd "$_dev_name" "bash /tmp/dev-agent-state-view.sh" < /dev/null 2>/dev/null | _dev_sanitize_review_text
}

# Capture the agent state of running container <name> and push it to the store,
# one branch per container, latest only (force-pushed). --force pushes even when
# unchanged (dev delete, dev recreate); without it the push is skipped when the
# signature matches the last one (dev see). --tarball <path> reuses a tarball dev
# recreate already made instead of capturing again (and is left in place).
# Host-side with your own git credentials. Best-effort — never blocks the caller.
# Skips study and PR-review containers, and refuses a public store.
_dev_agentstate_store_push() {
    local _dev_name="$1"; shift
    local _dev_force=false _dev_tarball=""
    while (( $# > 0 )); do
        case "$1" in
            --force)   _dev_force=true ;;
            --tarball) _dev_tarball="${2:-}"; shift ;;
        esac
        shift
    done
    _dev_container_is_study "$_dev_name" && return 0
    _dev_container_is_pr_review "$_dev_name" && return 0

    local _dev_parsed _dev_owner _dev_repo _dev_kind _dev_id
    _dev_parsed=$(_dev_agentstate_container_ref "$_dev_name") || return 0
    IFS=$'\t' read -r _dev_owner _dev_repo _dev_kind _dev_id <<< "$_dev_parsed"

    # Skip an unchanged state (unless forced); the signature is recorded only
    # after a successful push, so a failed push is retried next time.
    local _dev_sig _dev_sigfile _dev_last=""
    _dev_sigfile=$(_dev_agentstate_sig_path "$_dev_name")
    _dev_sig=$(_dev_agentstate_sig "$_dev_name") || _dev_sig=""
    [[ -f "$_dev_sigfile" ]] && _dev_last=$(cat "$_dev_sigfile" 2>/dev/null)
    [[ "$(_dev_agentstate_should_push "$_dev_sig" "$_dev_last" "$_dev_force")" == push ]] || return 0

    if [[ "$(_dev_agentstate_private_state)" == public ]]; then
        echo "WARNING: ${DEV_GHCR_USER}/${DEV_AGENT_STATE_REPO} is PUBLIC — refusing to save agent state there. Make it private." >&2
        return 0
    fi

    # Reuse dev recreate's tarball when given; otherwise capture now (and remove
    # the one we made after the push — the store holds it).
    local _dev_made_tarball=false
    if [[ -z "$_dev_tarball" || ! -s "$_dev_tarball" ]]; then
        _dev_tarball=$(_dev_save_agent_state "$_dev_name") || return 0
        _dev_made_tarball=true
    fi
    [[ -s "$_dev_tarball" ]] || { [[ "$_dev_made_tarball" == true ]] && rm -f "$_dev_tarball"; return 0; }

    local _dev_view _dev_ref _dev_url _dev_tmp _dev_rc=0
    _dev_view=$(_dev_agentstate_view_capture "$_dev_name") || _dev_view=""
    _dev_ref=$(_dev_agentstate_store_ref "$_dev_owner" "$_dev_repo" "$_dev_kind" "$_dev_id")
    _dev_url=$(_dev_agentstate_repo_url)
    _dev_tmp=$(mktemp -d)
    (
        cd "$_dev_tmp" || exit 1
        git init -q
        cp "$_dev_tarball" state.tar.gz
        printf '%s\n' "$_dev_view" > view.md
        {
            printf 'template_key=%s/%s\n' "$_dev_owner" "$_dev_repo"
            printf 'kind=%s\n' "$_dev_kind"
            printf 'id=%s\n' "$_dev_id"
            printf 'container=%s\n' "$_dev_name"
            printf 'captured=%s\n' "$(date +%s)"
        } > meta
        git add state.tar.gz view.md meta
        git -c user.name="dev-sandbox" -c user.email="dev-sandbox@localhost" \
            commit -q -m "state ${_dev_name}"
        git push -q -f "$_dev_url" "HEAD:refs/heads/${_dev_ref}"
    ) || _dev_rc=$?
    rm -rf "$_dev_tmp"

    if (( _dev_rc == 0 )); then
        # Drop a tarball we made only now that the store holds it; a tarball dev
        # recreate passed in (--tarball) is left for its own restore.
        [[ "$_dev_made_tarball" == true ]] && rm -f "$_dev_tarball"
        mkdir -p "$(dirname "$_dev_sigfile")"
        printf '%s' "$_dev_sig" > "$_dev_sigfile"
        echo "Saved the agents' session state to ${DEV_GHCR_USER}/${DEV_AGENT_STATE_REPO} (${_dev_ref})."
    elif [[ "$_dev_made_tarball" == true ]]; then
        # Keep the tarball as a fallback (dev delete has no other copy); dev sync
        # prunes it after DEV_BACKUP_MAX_AGE_DAYS. Restore it with _dev_restore_agent_state.
        echo "WARNING: could not save the agents' session state to ${DEV_GHCR_USER}/${DEV_AGENT_STATE_REPO} — it stays in ${_dev_tarball}" >&2
    else
        echo "WARNING: could not save the agents' session state to ${DEV_GHCR_USER}/${DEV_AGENT_STATE_REPO} — skipped" >&2
    fi
    return 0
}

# Drop a container's stored state at once (dev delete, when the linked issue/PR is
# already closed). Host-side, best-effort, no-op when nothing is stored.
_dev_agentstate_store_drop() {
    local _dev_name="$1" _dev_parsed _dev_owner _dev_repo _dev_kind _dev_id _dev_ref _dev_url
    _dev_parsed=$(_dev_agentstate_container_ref "$_dev_name") || return 0
    IFS=$'\t' read -r _dev_owner _dev_repo _dev_kind _dev_id <<< "$_dev_parsed"
    _dev_ref=$(_dev_agentstate_store_ref "$_dev_owner" "$_dev_repo" "$_dev_kind" "$_dev_id")
    _dev_url=$(_dev_agentstate_repo_url)
    git ls-remote "$_dev_url" "refs/heads/${_dev_ref}" 2>/dev/null | grep -q . || return 0
    if git push -q "$_dev_url" --delete "refs/heads/${_dev_ref}" 2>/dev/null; then
        echo "Linked issue/PR closed — dropped the stored agent state (${_dev_ref})."
    else
        echo "WARNING: could not drop the stored agent state (${_dev_ref})" >&2
    fi
    rm -f "$(_dev_agentstate_sig_path "$_dev_name")"
    return 0
}

# Print a container's stored view.md (the "what was left to do") to stdout.
# Non-zero, no output, when there is none. Host-side, your own git credentials.
_dev_agentstate_view_fetch() {
    local _dev_owner="$1" _dev_repo="$2" _dev_kind="$3" _dev_id="$4" _dev_ref _dev_url _dev_tmp _dev_content
    _dev_ref=$(_dev_agentstate_store_ref "$_dev_owner" "$_dev_repo" "$_dev_kind" "$_dev_id")
    _dev_url=$(_dev_agentstate_repo_url)
    _dev_tmp=$(mktemp -d)
    _dev_content=""
    if git -C "$_dev_tmp" init -q \
        && git -C "$_dev_tmp" fetch -q --depth 1 "$_dev_url" "refs/heads/${_dev_ref}" 2>/dev/null; then
        _dev_content=$(git -C "$_dev_tmp" show FETCH_HEAD:view.md 2>/dev/null) || _dev_content=""
    fi
    rm -rf "$_dev_tmp"
    [[ -n "$_dev_content" ]] || return 1
    printf '%s\n' "$_dev_content"
}

# Fetch a container's stored state.tar.gz to <dest-file>. Non-zero when there is
# none. Host-side, your own git credentials.
_dev_agentstate_tarball_fetch() {
    local _dev_owner="$1" _dev_repo="$2" _dev_kind="$3" _dev_id="$4" _dev_dest="$5" _dev_ref _dev_url _dev_tmp _dev_rc=1
    _dev_ref=$(_dev_agentstate_store_ref "$_dev_owner" "$_dev_repo" "$_dev_kind" "$_dev_id")
    _dev_url=$(_dev_agentstate_repo_url)
    _dev_tmp=$(mktemp -d)
    if git -C "$_dev_tmp" init -q \
        && git -C "$_dev_tmp" fetch -q --depth 1 "$_dev_url" "refs/heads/${_dev_ref}" 2>/dev/null \
        && git -C "$_dev_tmp" show FETCH_HEAD:state.tar.gz > "$_dev_dest" 2>/dev/null \
        && [[ -s "$_dev_dest" ]]; then
        _dev_rc=0
    fi
    rm -rf "$_dev_tmp"
    return "$_dev_rc"
}

# Find the stored ref whose container name is <name> — "owner<TAB>repo<TAB>kind
# <TAB>id" — so dev state can show a container that is already gone. Host-side.
_dev_agentstate_resolve_ref_from_store() {
    local _dev_name="$1" _dev_url _dev_tmp _dev_ref _dev_parsed _dev_o _dev_r _dev_k _dev_id _dev_hit=""
    _dev_url=$(_dev_agentstate_repo_url)
    _dev_tmp=$(mktemp -d)
    if git -C "$_dev_tmp" init -q \
        && git -C "$_dev_tmp" fetch -q --depth 1 "$_dev_url" '+refs/heads/state/*:refs/remotes/st/state/*' 2>/dev/null; then
        while read -r _dev_ref; do
            _dev_parsed=$(_dev_agentstate_parse_ref "$_dev_ref") || continue
            IFS=$'\t' read -r _dev_o _dev_r _dev_k _dev_id <<< "$_dev_parsed"
            if [[ "$(_dev_agentstate_ref_container_name "$_dev_o" "$_dev_r" "$_dev_k" "$_dev_id")" == "$_dev_name" ]]; then
                _dev_hit=$(printf '%s\t%s\t%s\t%s' "$_dev_o" "$_dev_r" "$_dev_k" "$_dev_id")
                break
            fi
        done < <(git -C "$_dev_tmp" for-each-ref --format='%(refname)' 'refs/remotes/st/' 2>/dev/null)
    fi
    rm -rf "$_dev_tmp"
    [[ -n "$_dev_hit" ]] || return 1
    printf '%s\n' "$_dev_hit"
}

# Restore a running container's OWN stored state back into it (the ref is derived
# from the container, so no other container's state can reach it). Best-effort.
_dev_agentstate_restore_from_store() {
    local _dev_name="$1" _dev_parsed _dev_owner _dev_repo _dev_kind _dev_id _dev_tar _dev_rc
    _dev_parsed=$(_dev_agentstate_container_ref "$_dev_name") || return 1
    IFS=$'\t' read -r _dev_owner _dev_repo _dev_kind _dev_id <<< "$_dev_parsed"
    _dev_tar=$(mktemp --suffix=.tar.gz)
    if ! _dev_agentstate_tarball_fetch "$_dev_owner" "$_dev_repo" "$_dev_kind" "$_dev_id" "$_dev_tar"; then
        rm -f "$_dev_tar"
        return 1
    fi
    _dev_restore_agent_state "$_dev_name" "$_dev_tar"
    _dev_rc=$?
    rm -f "$_dev_tar"
    return "$_dev_rc"
}

# Drop stored agent state nothing needs any more: the linked issue/PR is merged or
# closed, or — with no linked issue — the state is older than
# DEV_AGENT_STATE_MAX_AGE_DAYS. Runs from dev sync, host-side with your own git
# credentials. One batched shallow fetch gives every branch's tip date; gh gives
# each linked issue/PR's state (a gh failure never deletes on closed grounds —
# only the age catch-all applies then). The store spans every upstream, so this
# runs once, not per template. Reuses _dev_review_prune_decision.
_dev_prune_agent_state_store() {
    local _dev_url _dev_tmp _dev_now _dev_max _dev_parsed _dev_owner _dev_repo _dev_kind _dev_id
    local _dev_state _dev_age _dev_date _dev_ref _dev_decision
    local _dev_delete=()
    _dev_url=$(_dev_agentstate_repo_url)
    _dev_now=$(date +%s)
    _dev_max=$(( DEV_AGENT_STATE_MAX_AGE_DAYS * 86400 ))
    _dev_tmp=$(mktemp -d)

    if ! git -C "$_dev_tmp" init -q \
        || ! git -C "$_dev_tmp" fetch -q --depth 1 "$_dev_url" '+refs/heads/state/*:refs/remotes/st/state/*' 2>/dev/null; then
        rm -rf "$_dev_tmp"
        return 0   # empty or unreachable store — nothing to prune
    fi

    echo "Pruning stored agent state in ${DEV_GHCR_USER}/${DEV_AGENT_STATE_REPO}..."
    while read -r _dev_date _dev_ref; do
        [[ -n "$_dev_ref" && -n "$_dev_date" ]] || continue
        _dev_parsed=$(_dev_agentstate_parse_ref "$_dev_ref") || continue
        IFS=$'\t' read -r _dev_owner _dev_repo _dev_kind _dev_id <<< "$_dev_parsed"
        case "$_dev_kind" in
            issue) _dev_state=$(gh issue view "$_dev_id" --repo "${_dev_owner}/${_dev_repo}" --json state --jq '.state' 2>/dev/null) || _dev_state="UNKNOWN" ;;
            pull)  _dev_state=$(gh pr view "$_dev_id" --repo "${_dev_owner}/${_dev_repo}" --json state --jq '.state' 2>/dev/null) || _dev_state="UNKNOWN" ;;
            *)     _dev_state="NONE" ;;
        esac
        [[ -n "$_dev_state" ]] || _dev_state="UNKNOWN"
        _dev_age=$(( _dev_now - _dev_date ))
        _dev_decision=$(_dev_review_prune_decision "$_dev_state" "$_dev_age" "$_dev_max")
        if [[ "$_dev_decision" == delete ]]; then
            echo "  ${_dev_owner}/${_dev_repo} ${_dev_kind} ${_dev_id} — ${_dev_state}, $(( _dev_age / 86400 ))d — deleting"
            _dev_delete+=("refs/heads/$(_dev_agentstate_store_ref "$_dev_owner" "$_dev_repo" "$_dev_kind" "$_dev_id")")
        fi
    done < <(git -C "$_dev_tmp" for-each-ref --format='%(committerdate:unix) %(refname)' 'refs/remotes/st/' 2>/dev/null)

    if (( ${#_dev_delete[@]} > 0 )); then
        git -C "$_dev_tmp" push -q "$_dev_url" --delete "${_dev_delete[@]}" 2>/dev/null \
            || echo "WARNING: could not delete some stored agent state in ${DEV_GHCR_USER}/${DEV_AGENT_STATE_REPO}" >&2
    fi
    rm -rf "$_dev_tmp"
}

# ── Branch lifecycle functions ────────────────────────────────────────────────

readonly DEV_BACKUP_MAX_AGE_DAYS=20

# Value of a container label ("" when unset).
_dev_container_label() {
    local _dev_value
    _dev_value=$(podman inspect --format "{{index .Config.Labels \"${2}\"}}" "$1" 2>/dev/null) || _dev_value=""
    [[ "$_dev_value" == "<no value>" ]] && _dev_value=""
    echo "$_dev_value"
}

# The PR number a container was created for (dev-issue.sh's pull path sets
# DEV_PR_NUMBER), empty when it is not a PR container.
_dev_container_pr_number() {
    podman inspect --format '{{range .Config.Env}}{{.}}{{"\n"}}{{end}}' "$1" 2>/dev/null \
        | sed -n 's/^DEV_PR_NUMBER=//p' || true
}

# True when the container is a review of someone else's pull request, which holds no
# state worth keeping on delete. Only dev-issue.sh's pull path sets DEV_PR_NUMBER,
# and your own PR is checked out onto an in-review/* branch (see dev-issue.sh), so a
# PR container whose dev-original-branch is not in-review/* is a review of a PR you
# do not own. dev delete skips the workspace save and the backup for these. Their
# only unsaved state is the dev-auto/<name>/main snapshot, while your real work
# always lives on in-review/*, which dev delete never touches.
_dev_container_is_pr_review() {
    local _dev_name="$1"
    [[ -n "$(_dev_container_pr_number "$_dev_name")" ]] || return 1
    [[ "$(_dev_container_label "$_dev_name" "dev-original-branch")" == in-review/* ]] && return 1
    return 0
}

# Host branch `dev merge` / `dev squash` put the agent's work on:
#   - the branch the container was created from with `dev .` (main -> main,
#     feature-x -> feature-x);
#   - in-review/<feature> for containers created from an issue, a PR or by
#     `dev new` (a PR container of your own PR has the PR's in-review/* head
#     as its label and targets that).
_dev_container_target_branch() {
    local _dev_name="$1" _dev_repo="$2" _dev_label _dev_pr
    _dev_label=$(_dev_container_label "$_dev_name" "dev-original-branch")
    case "$_dev_label" in
        in-review/*) echo "$_dev_label"; return 0 ;;
    esac
    _dev_pr=$(_dev_container_pr_number "$_dev_name")
    if [[ -n "$_dev_label" && "$_dev_label" != dev-auto/* && -z "$_dev_pr" ]]; then
        echo "$_dev_label"
    else
        echo "in-review/$(_dev_container_name_to_feature "$_dev_name" "$_dev_repo")"
    fi
}

# Container creation (dev ., dev <url>, dev new, dev recreate) and the branch
# pruning of `dev sync` must not overlap: between pushing a container's branch
# and creating the container, the branch looks orphaned. Creation scripts hold
# the lock shared for their whole run (released before entering the container,
# see _dev_lock_release); `dev sync` takes it exclusively and skips pruning when
# it cannot. Background daemons must not inherit fd 8 (see _dev_ensure_proxy).
readonly DEV_CONTAINERS_LOCK="/run/user/$(id -u)/dev-containers.lock"
_dev_lock_shared() {
    exec 8>>"$DEV_CONTAINERS_LOCK"
    if ! flock -n -s 8; then
        echo "Waiting for 'dev sync' branch cleanup to finish..."
        flock -s 8
    fi
}
_dev_lock_release() {
    flock -u 8 2>/dev/null || true
    exec 8>&-
}

_dev_branch_to_container_name() {
    local _dev_branch="$1"
    local _dev_repo="$2"
    local _dev_name

    if [[ "$_dev_branch" =~ ^dev-auto/([^/]+) ]]; then
        _dev_name="${BASH_REMATCH[1]}"
    else
        local _dev_feature="$_dev_branch"
        if [[ "$_dev_branch" =~ ^in-review/(.*) ]]; then
            _dev_feature="${BASH_REMATCH[1]}"
        fi
        local _dev_sanitized="${_dev_feature//\//-}"
        _dev_sanitized="${_dev_sanitized#-}"
        if [[ "$_dev_sanitized" == "${_dev_repo}" || "$_dev_sanitized" == "${_dev_repo}-"* ]]; then
            _dev_name="$_dev_sanitized"
        else
            _dev_name="${_dev_repo}-${_dev_sanitized}"
        fi
    fi

    if (( ${#_dev_name} > 40 )); then
        _dev_name="${_dev_name:0:40}"
        _dev_name="${_dev_name%-}"
    fi

    echo "$_dev_name"
}

_dev_strip_lifecycle_prefix() {
    local _dev_branch="$1"
    if [[ "$_dev_branch" =~ ^in-review/(.*) ]]; then
        echo "${BASH_REMATCH[1]}"
    elif [[ "$_dev_branch" =~ ^dev-auto/([^/]+) ]]; then
        echo "${BASH_REMATCH[1]}"
    else
        echo "$_dev_branch"
    fi
}

_dev_container_name_to_feature() {
    local _dev_cname="$1"
    local _dev_repo="$2"
    if [[ "$_dev_cname" == "${_dev_repo}-"* ]]; then
        echo "${_dev_cname#${_dev_repo}-}"
    else
        echo "$_dev_cname"
    fi
}

# _dev_backup_and_delete_branch <src-dir> <branch> [skip-backup]
# Pushes the branch to backup/<feature>/<kind>/<timestamp> on the fork, then deletes
# it locally. With skip-backup "true" the branch is only deleted and nothing is
# pushed, used when deleting a disposable PR-review container.
_dev_backup_and_delete_branch() {
    local _dev_src_dir="$1" _dev_branch="$2" _dev_skip_backup="${3:-false}"

    if [[ "$_dev_skip_backup" != true ]]; then
        local _dev_feature _dev_ts _dev_backup_branch
        _dev_feature=$(_dev_strip_lifecycle_prefix "$_dev_branch")
        _dev_ts=$(date +%s)
        if [[ "$_dev_branch" == in-review/* ]]; then
            _dev_backup_branch="backup/${_dev_feature}/in-review/${_dev_ts}"
        elif [[ "$_dev_branch" == dev-auto/* ]]; then
            _dev_backup_branch="backup/${_dev_feature}/dev-auto/${_dev_ts}"
        else
            _dev_backup_branch="backup/${_dev_feature}/other/${_dev_ts}"
        fi
        echo "Backing up ${_dev_branch} to ${_dev_backup_branch}..."
        git -C "$_dev_src_dir" push "$DEV_GHCR_USER" \
            "refs/heads/${_dev_branch}:refs/heads/${_dev_backup_branch}" 2>/dev/null || \
            echo "WARNING: could not push backup to ${DEV_GHCR_USER} (remote may not exist)" >&2
    fi

    git -C "$_dev_src_dir" branch -D "$_dev_branch" 2>/dev/null || true
}

_dev_prune_backup_branches() {
    local _dev_src_dir="$1"
    local _dev_now
    _dev_now=$(date +%s)
    local _dev_max_age=$(( DEV_BACKUP_MAX_AGE_DAYS * 86400 ))

    local _dev_ref _dev_ts _dev_age
    while read -r _dev_ref; do
        [[ -z "$_dev_ref" ]] && continue
        _dev_ref="${_dev_ref#refs/heads/}"
        _dev_ts="${_dev_ref##*/}"
        [[ "$_dev_ts" =~ ^[0-9]+$ ]] || continue
        _dev_age=$(( _dev_now - _dev_ts ))
        if (( _dev_age > _dev_max_age )); then
            echo "  Pruning old backup: ${_dev_ref}"
            git -C "$_dev_src_dir" push "$DEV_GHCR_USER" --delete "refs/heads/${_dev_ref}" 2>/dev/null || true
            git -C "$_dev_src_dir" branch -D "$_dev_ref" 2>/dev/null || true
        fi
    done < <(git -C "$_dev_src_dir" ls-remote "$DEV_GHCR_USER" "refs/heads/backup/*" 2>/dev/null | awk '{print $2}')
}

# The template's git checkout on the host. Fails for study templates: their
# directory is never a git project for dev, even when it is a repository.
_dev_resolve_src_dir() {
    local _dev_tkey="$1"
    local _dev_tmpl
    _dev_tmpl=$(_dev_lookup_template "$_dev_tkey") || return 1
    _dev_has_profile "$(echo "$_dev_tmpl" | cut -d'|' -f5)" "study" && return 1
    local _dev_src_dir
    _dev_src_dir=$(_dev_template_dir "$(echo "$_dev_tmpl" | cut -d'|' -f1)" "")
    if [[ -z "$_dev_src_dir" || ! -d "$_dev_src_dir/.git" ]]; then
        return 1
    fi
    echo "$_dev_src_dir"
}

# Source directory a container is bound to: its project's checkout (a study
# container's: its study directory), or "" when the project has none (DEFAULT
# template, or the directory is not there).
_dev_container_src_dir() {
    local _dev_tkey
    if _dev_container_is_study "$1"; then
        _dev_container_label "$1" "dev-source-dir"
        return 0
    fi
    _dev_tkey=$(_dev_container_template_key "$1")
    [[ -n "$_dev_tkey" ]] || return 0
    _dev_resolve_src_dir "$_dev_tkey" 2>/dev/null || true
}

# Containers of project <org/repo>, one per line.
_dev_project_containers() {
    local _dev_tkey="$1" _dev_c
    while read -r _dev_c; do
        [[ -n "$_dev_c" && "$(_dev_container_template_key "$_dev_c")" == "$_dev_tkey" ]] && echo "$_dev_c"
    done < <(podman ps -a --filter="label=${DEV_LABEL}" --format '{{.Names}}' 2>/dev/null)
    return 0
}

# Succeeds when the current directory is inside the source directory container
# <name> is bound to (or it is bound to none); otherwise explains on stderr.
_dev_check_container_cwd() {
    local _dev_name="$1" _dev_src _dev_cwd
    _dev_src=$(_dev_container_src_dir "$_dev_name")
    [[ -n "$_dev_src" ]] || return 0
    _dev_src=$(cd "$_dev_src" 2>/dev/null && pwd -P) || return 0
    _dev_cwd="$(pwd -P)"
    [[ "$_dev_cwd" == "$_dev_src" || "$_dev_cwd" == "$_dev_src"/* ]] && return 0
    echo "Error: container '${_dev_name}' belongs to $(_dev_container_template_key "$_dev_name") — run this inside ${_dev_src}" >&2
    return 1
}

# Container for a command that works in the project's source directory (dev
# see, dev show, dev merge, dev squash). Those change the checkout there, so
# they run only inside that directory and only for containers of its project.
#   <name>      container named on the command line ("" if none)
#   <fallback>  optional, tried before the project's only container (dev show:
#               the container the current branch maps to)
# Without a name: the remembered container (DEV_LAST_CONTAINER) when it belongs
# to the current directory's project, else <fallback> when it does, else the
# project's only container. A container whose project has no source directory
# is bound to no directory and is accepted anywhere.
_dev_resolve_project_container() {
    local _dev_name="${1:-}" _dev_fallback="${2:-}" _dev_tkey _dev_last _dev_c _dev_all=()

    if [[ -n "$_dev_name" ]]; then
        if ! _dev_container_exists "$_dev_name"; then
            echo "Error: container '${_dev_name}' does not exist" >&2
            return 1
        fi
        _dev_check_container_cwd "$_dev_name" || return 1
        _dev_remember_container "$_dev_name"
        echo "$_dev_name"
        return 0
    fi

    # A shell without DEV_LAST_CONTAINER falls back to the cross-shell pointer. The
    # cwd check below still applies, but accepts a container bound to no directory.
    _dev_last="${DEV_LAST_CONTAINER:-$(_dev_last_container_global)}"
    [[ -n "$_dev_last" ]] && ! _dev_container_exists "$_dev_last" && _dev_last=""
    for _dev_c in "$_dev_last" "$_dev_fallback"; do
        if [[ -n "$_dev_c" ]] && _dev_container_exists "$_dev_c" && _dev_check_container_cwd "$_dev_c" 2>/dev/null; then
            _dev_remember_container "$_dev_c"
            echo "$_dev_c"
            return 0
        fi
    done

    _dev_tkey=$(_dev_detect_template_from_cwd) || _dev_tkey=""
    if [[ -z "$_dev_tkey" ]]; then
        echo "Error: not inside a project's source directory (see configs/project-templates.conf)" >&2
        if [[ -n "$_dev_last" ]]; then
            echo "The remembered container '${_dev_last}' belongs to $(_dev_container_template_key "$_dev_last"): run this inside $(_dev_container_src_dir "$_dev_last")" >&2
        fi
        return 1
    fi
    mapfile -t _dev_all < <(_dev_project_containers "$_dev_tkey")
    case ${#_dev_all[@]} in
        0)
            echo "Error: no container for ${_dev_tkey} (the current directory's project)" >&2
            return 1
            ;;
        1)
            _dev_name="${_dev_all[0]}"
            if [[ -n "$_dev_last" ]]; then
                echo "Note: using ${_dev_name}, the only ${_dev_tkey} container (the remembered ${_dev_last} belongs to $(_dev_container_template_key "$_dev_last"))" >&2
            fi
            ;;
        *)
            echo "Error: ${_dev_tkey} has several containers: ${_dev_all[*]} — name one, or 'dev use <name>'" >&2
            return 1
            ;;
    esac
    _dev_remember_container "$_dev_name"
    echo "$_dev_name"
}

#!/bin/bash
# `dev news` — the daily Keycloak/Quarkus digest, on the laptop.
#
#   dev news [open]  Open the latest rendered report in the browser.
#   dev news pull    Fetch new public snapshots from the digest-data branch,
#                    summarize any not-yet-summarized day in the --pi sandbox
#                    (Opus via the proxy's key route — the key never enters the
#                    VM), and render the HTML. Run in the background on login by
#                    dev-pull.sh; safe to run by hand.
#   dev news status  Freshness of the local report.
#   dev news setup   Create the summarization sandbox container (once).
#
# Fetching the public data happens in GitHub Actions (scripts/digest, no secret);
# only summarization + rendering run here, so nothing secret is ever in CI.
set -euo pipefail
source "$(dirname "$(readlink -f "$0")")/dev-common.sh"

readonly _DN_SCRIPTS="${DEV_SCRIPTS_DIR}/digest"
readonly _DN_RAW="${DEV_DIGEST_DIR}/raw"
readonly _DN_GIST="${DEV_DIGEST_DIR}/gist"
readonly _DN_HTML="${DEV_DIGEST_DIR}/html"
readonly _DN_CONFIG="${_DN_SCRIPTS}/sources.json"
readonly _DN_PROMPT="${_DN_SCRIPTS}/prompt.txt"
readonly _DN_CONTAINER="${DEV_DIGEST_CONTAINER:-digest}"
readonly _DN_BRANCH="${DEV_DIGEST_DATA_BRANCH:-digest-data}"
readonly _DN_MODEL="${DEV_DIGEST_MODEL:-claude-opus-5-5}"

_dn_usage() {
    echo "Usage: dev news {open|pull|status|setup}"
    echo "  open    Open the latest report (default)"
    echo "  pull    Fetch new snapshots, summarize in the sandbox, render"
    echo "  status  Show report freshness"
    echo "  setup   (optional) pre-create the sandbox; pull creates it on demand"
}

_dn_open() {
    local file="${_DN_HTML}/index.html"
    if [[ ! -f "$file" ]]; then
        echo "No digest yet. Run 'dev news pull' (after the Actions snapshot exists)." >&2
        return 1
    fi
    echo "Opening file://${file}"
    if command -v xdg-open >/dev/null 2>&1; then
        (xdg-open "$file" >/dev/null 2>&1 &)
    elif command -v firefox >/dev/null 2>&1; then
        (firefox "$file" >/dev/null 2>&1 &)
    else
        echo "Open it in your browser: file://${file}"
    fi
}

_dn_count() {
    [[ -d "$1" ]] || { echo 0; return 0; }
    find "$1" -maxdepth 1 -name "$2" 2>/dev/null | wc -l
}

_dn_latest_date() {
    [[ -d "$_DN_RAW" ]] || return 0
    find "$_DN_RAW" -maxdepth 1 -name 'raw-*.json' 2>/dev/null \
        | sed -E 's:.*/raw-(.*)\.json:\1:' | sort | tail -1
}

_dn_status() {
    local date today
    date="$(_dn_latest_date)"
    if [[ -z "$date" ]]; then
        echo "No snapshots pulled yet. Run 'dev news pull'."
        return 0
    fi
    today="$(date -u +%F)"
    if [[ "$date" < "$today" ]]; then
        echo "Newest snapshot:  ${date}  (STALE — older than today; fetch/workflow may be failing)"
    else
        echo "Newest snapshot:  ${date}"
    fi
    echo "Summarized days:  $(_dn_count "$_DN_GIST" 'gist-*.json')"
    echo "Rendered days:    $(_dn_count "$_DN_HTML" 'day-*.html')"

    # Days with a snapshot but no AI summary (rendered from titles; retried next pull).
    local raw d titleonly=()
    shopt -s nullglob
    for raw in "${_DN_RAW}"/raw-*.json; do
        d="$(basename "$raw" .json)"; d="${d#raw-}"
        [[ -f "${_DN_GIST}/gist-${d}.json" ]] || titleonly+=("$d")
    done
    shopt -u nullglob
    (( ${#titleonly[@]} )) && echo "Title-only days:  ${titleonly[*]} (retried on next pull)"

    local degraded
    degraded="$(jq -r '[.sources | to_entries[] | select(.value.ok | not) | .key] | join(", ")' \
        "${_DN_RAW}/raw-${date}.json" 2>/dev/null || true)"
    [[ -n "$degraded" ]] && echo "Degraded sources: ${degraded} (in newest snapshot)"

    _dev_container_exists "$_DN_CONTAINER" || echo "No sandbox — 'dev news setup' enables AI summaries."
}

# Run a git command with retries (GitHub can be flaky / rate-limited).
_dn_git_retry() {
    local i
    for i in 1 2 3; do
        "$@" >/dev/null 2>&1 && return 0
        (( i < 3 )) && sleep $(( i * 3 ))
    done
    return 1
}

# Mirror the public digest-data branch into _DN_RAW (no auth needed; it is
# public). On failure it keeps the snapshots already local, so the report still
# shows the last data you had.
_dn_sync_raw() {
    local url
    url="$(git -C "$DEV_BASE_DIR" remote get-url origin 2>/dev/null)" || {
        echo "warn: no origin remote to pull snapshots from" >&2
        return 0
    }
    if [[ -d "${_DN_RAW}/.git" ]]; then
        if _dn_git_retry git -C "$_DN_RAW" fetch --depth 1 origin "$_DN_BRANCH"; then
            git -C "$_DN_RAW" reset -q --hard FETCH_HEAD >/dev/null 2>&1 || true
        else
            echo "warn: could not fetch ${_DN_BRANCH} after retries (keeping local snapshots)" >&2
        fi
    else
        mkdir -p "$(dirname "$_DN_RAW")"
        if ! _dn_git_retry git clone --depth 1 --branch "$_DN_BRANCH" --single-branch "$url" "$_DN_RAW"; then
            echo "No ${_DN_BRANCH} branch yet, or fetch failed — has the digest workflow run?" >&2
            mkdir -p "$_DN_RAW"
        fi
    fi
}

_dn_proxy_port() {
    podman inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$_DN_CONTAINER" 2>/dev/null \
        | sed -n 's/^PROXY_PORT=//p'
}

# Summarize one day in the running sandbox. Returns 1 (caller renders from titles)
# on any failure. PROXY_PORT is passed explicitly: an ssh command does not inherit
# the container's podman env.
_dn_summarize_day() {
    local date="$1" raw="${_DN_RAW}/raw-${date}.json" port tmp="${_DN_GIST}/.gist-${date}.tmp"
    port="$(_dn_proxy_port)"
    [[ -n "$port" ]] || { echo "warn: no PROXY_PORT for ${_DN_CONTAINER}" >&2; return 1; }
    scp -q "$raw" "${_DN_CONTAINER}:/tmp/digest-raw.json" 2>/dev/null || return 1
    scp -q "$_DN_PROMPT" "${_DN_CONTAINER}:/tmp/digest-prompt.txt" 2>/dev/null || return 1
    if ssh -q "$_DN_CONTAINER" \
            "PROXY_PORT='${port}' DIGEST_MODEL='${_DN_MODEL}' bash -s -- /tmp/digest-raw.json /tmp/digest-prompt.txt" \
            < "${_DN_SCRIPTS}/summarize-in-sandbox.sh" > "$tmp" 2>/dev/null \
        && [[ -s "$tmp" ]] \
        && python3 -I -c 'import json,sys; json.load(open(sys.argv[1]))' "$tmp" 2>/dev/null; then
        mv "$tmp" "${_DN_GIST}/gist-${date}.json"
        return 0
    fi
    rm -f "$tmp"
    return 1
}

_dn_render() {
    python3 -I "${_DN_SCRIPTS}/render.py" --raw-dir "$_DN_RAW" --gist-dir "$_DN_GIST" \
        --out-dir "$_DN_HTML" --config "$_DN_CONFIG"
}

_dn_pull() {
    mkdir -p "$_DN_RAW" "$_DN_GIST" "$_DN_HTML"
    _dn_sync_raw

    local missing=() raw date
    shopt -s nullglob
    for raw in "${_DN_RAW}"/raw-*.json; do
        date="$(basename "$raw" .json)"; date="${date#raw-}"
        [[ -f "${_DN_GIST}/gist-${date}.json" ]] || missing+=("$date")
    done
    shopt -u nullglob

    if (( ${#missing[@]} > 0 )) && _dn_ensure_sandbox; then
        if _dev_ensure_running "$_DN_CONTAINER" && _dev_container_running "$_DN_CONTAINER"; then
            for date in "${missing[@]}"; do
                echo "Summarizing ${date}..."
                _dn_summarize_day "$date" \
                    || echo "warn: summarize failed for ${date} — rendering it from titles" >&2
            done
            _dev_stop_if_was_stopped "$_DN_CONTAINER" || true
        else
            echo "warn: could not start sandbox '${_DN_CONTAINER}' — rendering from titles" >&2
        fi
    fi

    if find "$_DN_RAW" -maxdepth 1 -name 'raw-*.json' 2>/dev/null | grep -q .; then
        _dn_render
    else
        echo "No snapshots to render yet."
    fi
}

# Ensure the summarization sandbox exists, creating it once when missing. Safe to
# call non-interactively from the login pull: it only needs keys/claude-api-key
# (the pi key) and creates a stopped container (podman create, no VM boot here).
# Returns 1 when the sandbox is absent and cannot be created, so the caller
# renders from titles instead of blocking.
_dn_ensure_sandbox() {
    _dev_container_exists "$_DN_CONTAINER" && return 0
    if [[ ! -s "$DEV_PI_API_KEY_FILE" ]]; then
        echo "note: AI summaries need the pi key at ${DEV_PI_API_KEY_FILE} — rendering from titles." >&2
        return 1
    fi
    local material="${DEV_EDUCATION_DIR}/digest"
    mkdir -p "$material"
    [[ -f "${material}/README.md" ]] \
        || printf '%s\n' "Digest summarization sandbox — intentionally empty material." \
            > "${material}/README.md"
    echo "Creating digest sandbox '${_DN_CONTAINER}' (one-time: study + --pi)..."
    local rc=0
    _dev_lock_shared
    DEV_PI_OVERRIDE=on _dev_create_container "$_DN_CONTAINER" "study/digest" || rc=$?
    _dev_lock_release
    if (( rc != 0 )); then
        echo "warn: could not create the digest sandbox — rendering from titles." >&2
        return 1
    fi
    return 0
}

# Optional: pre-create the sandbox so the first login does not pay for it. Not
# required — 'dev news pull' (and the login refresh) create it on demand.
_dn_setup() {
    if _dev_container_exists "$_DN_CONTAINER"; then
        echo "Sandbox '${_DN_CONTAINER}' already exists."
        return 0
    fi
    _dn_ensure_sandbox \
        && echo "Sandbox ready. It is used automatically on the next login / 'dev news pull'."
}

case "${1:-open}" in
    open|"") _dn_open ;;
    pull) _dn_pull ;;
    status) _dn_status ;;
    setup) _dn_setup ;;
    help|-h|--help) _dn_usage ;;
    *) echo "dev news: unknown subcommand '$1'" >&2; _dn_usage >&2; exit 1 ;;
esac

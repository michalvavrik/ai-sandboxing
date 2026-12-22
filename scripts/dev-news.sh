#!/bin/bash
# `dev news` — the daily Keycloak/Quarkus digest, on the laptop.
#
#   dev news [open]  Open the latest rendered report in the browser.
#   dev news pull    Fetch new public snapshots (the digest workflow's artifacts),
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
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/dev-common.sh"

readonly _DN_SCRIPTS="${DEV_SCRIPTS_DIR}/digest"
readonly _DN_RAW="${DEV_DIGEST_DIR}/raw"
readonly _DN_GIST="${DEV_DIGEST_DIR}/gist"
readonly _DN_HTML="${DEV_DIGEST_DIR}/html"
readonly _DN_LOG="${DEV_DIGEST_DIR}/log"
readonly _DN_CONFIG="${_DN_SCRIPTS}/sources.json"
readonly _DN_PROMPT="${_DN_SCRIPTS}/prompt.txt"
readonly _DN_CONTAINER="${DEV_DIGEST_CONTAINER:-digest}"
readonly _DN_ARTIFACT="${DEV_DIGEST_ARTIFACT:-digest-snapshot}"
readonly _DN_WORKFLOW="${DEV_DIGEST_WORKFLOW:-digest.yml}"
readonly _DN_RETENTION="$(jq -r '.retention // 15' "${_DN_SCRIPTS}/sources.json" 2>/dev/null || echo 15)"
readonly _DN_MODEL="${DEV_DIGEST_MODEL:-claude-opus-5-5}"

# Zulip channel digest (entirely local — token stays on the host, never in CI).
readonly _DN_ZULIPRC="${DEV_KEYS_DIR}/zuliprc"
readonly _DN_ZULIP_CONFIG="${XDG_CONFIG_HOME:-${HOME}/.config}/dev-sandbox/zulip-channels.json"
readonly _DN_ZULIP_PROMPT="${_DN_SCRIPTS}/zulip-prompt.txt"
readonly _DN_ZULIP_RAW="${DEV_DIGEST_DIR}/zulip/raw"
readonly _DN_ZULIP_GIST="${DEV_DIGEST_DIR}/zulip/gist"

_dn_usage() {
    echo "Usage: dev news {open|pull|status|setup|zulip}"
    echo "  open    Open the latest report (default)"
    echo "  pull    Fetch new snapshots, summarize in the sandbox, render"
    echo "  status  Show report freshness"
    echo "  setup   (optional) pre-create the sandbox; pull creates it on demand"
    echo "  zulip   Summarize unread Zulip channels and mark them read"
    echo "          (dev news zulip [open|--dry-run]; --dry-run marks nothing)"
}

_dn_browse() {
    local file="$1"
    echo "Opening file://${file}"
    if command -v xdg-open >/dev/null 2>&1; then
        (xdg-open "$file" >/dev/null 2>&1 &)
    elif command -v firefox >/dev/null 2>&1; then
        (firefox "$file" >/dev/null 2>&1 &)
    else
        echo "Open it in your browser: file://${file}"
    fi
}

_dn_open() {
    local file="${_DN_HTML}/index.html"
    if [[ ! -f "$file" ]]; then
        echo "No digest yet. Run 'dev news pull' (after the Actions snapshot exists)." >&2
        return 1
    fi
    _dn_browse "$file"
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
    local date cutoff
    date="$(_dn_latest_date)"
    if [[ -z "$date" ]]; then
        echo "No snapshots pulled yet. Run 'dev news pull'."
        return 0
    fi
    # Snapshots are dated in UTC. With the daily run at 01:17 UTC, today's snapshot
    # should exist before a CET morning, so flag as soon as the newest is not today.
    cutoff="$(date -u +%F)"
    if [[ "$date" < "$cutoff" ]]; then
        echo "Newest snapshot:  ${date}  (STALE — not today's; the daily workflow may have been dropped)"
        echo "  retry: dev news pull · check: gh run list --workflow ${_DN_WORKFLOW}"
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

    # Zulip freshness (fetched locally on login; mirrors the GitHub lines above).
    if [[ -d "$_DN_ZULIP_RAW" ]]; then
        local zdate
        zdate="$(find "$_DN_ZULIP_RAW" -maxdepth 1 -name 'zulip-*.json' 2>/dev/null \
            | sed -E 's:.*/zulip-(.*)\.json:\1:' | sort | tail -1)"
        if [[ -n "$zdate" ]]; then
            if [[ "$zdate" < "$cutoff" ]]; then
                echo "Newest Zulip:     ${zdate}  (STALE — not today's; the daily fetch may be failing)"
            else
                echo "Newest Zulip:     ${zdate}"
            fi
            local zpending
            zpending="$(_dn_zulip_pending_days | tr '\n' ' ')"
            [[ -n "${zpending// /}" ]] && echo "Zulip to summarize: ${zpending}(retried on next pull)"
        fi
    fi

    if [[ ! -s "$DEV_PI_API_KEY_FILE" ]]; then
        echo "AI summaries: off — no pi key at ${DEV_PI_API_KEY_FILE} (days render from titles)."
    fi
}

# Retry a (flaky) command up to 3 times with backoff; output suppressed.
_dn_retry() {
    local i
    for i in 1 2 3; do
        "$@" >/dev/null 2>&1 && return 0
        (( i < 3 )) && sleep $(( i * 3 ))
    done
    return 1
}

# Retry a command, capturing and echoing its stdout on success (for lists).
_dn_capture() {
    local i out
    for i in 1 2 3; do
        if out="$("$@" 2>/dev/null)"; then printf '%s' "$out"; return 0; fi
        (( i < 3 )) && sleep $(( i * 3 ))
    done
    return 1
}

# Repo slug (owner/name) from origin, for gh.
_dn_repo() {
    git -C "$DEV_BASE_DIR" remote get-url origin 2>/dev/null \
        | sed -E 's#^(git@github\.com:|https://github\.com/)##; s#\.git$##'
}

# Wait-budget tunables (seconds) for the auto-trigger below. Not readonly, so tests
# can override them; mirrors DEV_DIGEST_PROXY_WAIT_SECS.
#   DEV_DIGEST_DISPATCH_WAIT_SECS  wait for a dispatched run to finish (default 600)
#   DEV_DIGEST_RUN_APPEAR_SECS     wait for the dispatched run to appear (default 120)
#   DEV_DIGEST_RUN_POLL_SECS       poll interval while waiting (default 15)

# Echo recent digest runs as a JSON array (status, conclusion, createdAt, event,
# databaseId). Nonzero with no output when GitHub cannot be reached.
_dn_run_snapshot() {
    local repo="$1"
    _dn_capture gh run list --repo "$repo" --workflow "$_DN_WORKFLOW" --limit 30 \
        --json status,conclusion,createdAt,event,databaseId
}

# Wait (best-effort) for run <id> to finish, up to DEV_DIGEST_DISPATCH_WAIT_SECS.
# Always returns 0: on timeout or a non-success conclusion it warns and lets the
# caller render whatever snapshots exist. Transient `gh run view` errors are retried
# until the deadline.
_dn_wait_run() {
    local repo="$1" id="$2" view
    local deadline=$(( SECONDS + ${DEV_DIGEST_DISPATCH_WAIT_SECS:-600} ))
    while (( SECONDS < deadline )); do
        if view="$(_dn_capture gh run view "$id" --repo "$repo" \
                --json status,conclusion --jq '.status + " " + (.conclusion // "")')"; then
            if [[ "$view" == "completed "* ]]; then
                [[ "$view" == "completed success" ]] \
                    || echo "warn: digest run ${id} finished as '${view#completed }' — rendering what we have" >&2
                return 0
            fi
        fi
        sleep "${DEV_DIGEST_RUN_POLL_SECS:-15}"
    done
    echo "warn: digest run ${id} did not finish within ${DEV_DIGEST_DISPATCH_WAIT_SECS:-600}s — rendering what we have" >&2
    return 0
}

# Self-heal a dropped scheduled run: if today's snapshot is missing, trigger the
# workflow and wait for it, so the login pull recovers instead of leaving the GitHub
# half stale. Best-effort and idempotent — never dispatches when a run already
# succeeded today or one is in flight, never dispatches twice, and always returns 0
# so the pull still downloads and renders. Needs the local gh to hold the 'workflow'
# scope (Actions: write); without it the dispatch only warns.
_dn_ensure_today_run() {
    local repo="$1" today runs succeeded inflight before_max new_id deadline
    today="$(date -u +%F)"
    if ! runs="$(_dn_run_snapshot "$repo")"; then
        echo "warn: could not list digest runs — skipping auto-trigger (keeping local snapshots)" >&2
        return 0
    fi

    # Newest successful run is already today's (UTC) — nothing to trigger.
    succeeded="$(jq -r --arg d "$today" \
        'any(.[]?; .conclusion == "success" and .createdAt[0:10] == $d)' <<<"$runs")" || succeeded=""
    [[ "$succeeded" == "true" ]] && return 0

    # A run is already queued/running — wait for it instead of dispatching another.
    inflight="$(jq -r '[.[]? | select(.status != "completed")] | max_by(.databaseId) | .databaseId // empty' \
        <<<"$runs")" || inflight=""
    if [[ -n "$inflight" ]]; then
        echo "A digest run is already in progress (#${inflight}); waiting…"
        _dn_wait_run "$repo" "$inflight"
        return 0
    fi

    # No run today and none in flight → the scheduled run was dropped. Trigger once
    # (not retried: a retry could create duplicate runs).
    before_max="$(jq -r '[.[]?.databaseId] | max // 0' <<<"$runs")" || before_max=0
    if ! gh workflow run "$_DN_WORKFLOW" --repo "$repo" >/dev/null 2>&1; then
        echo "warn: could not dispatch the digest workflow (local gh may lack the 'workflow' scope / Actions: write) — rendering what we have" >&2
        return 0
    fi
    echo "Today's digest run is missing (scheduled run dropped?) — triggered it; waiting…"

    # gh does not return the new run id; find it by the id jump, scoped to dispatches.
    deadline=$(( SECONDS + ${DEV_DIGEST_RUN_APPEAR_SECS:-120} ))
    while (( SECONDS < deadline )); do
        new_id="$(_dn_capture gh run list --repo "$repo" --workflow "$_DN_WORKFLOW" \
            --event workflow_dispatch --limit 10 --json databaseId \
            --jq "[.[]? | select(.databaseId > ${before_max})] | max_by(.databaseId) | .databaseId // empty")" \
            || new_id=""
        [[ -n "$new_id" ]] && break
        sleep "${DEV_DIGEST_RUN_POLL_SECS:-15}"
    done
    if [[ -z "$new_id" ]]; then
        echo "warn: the dispatched digest run did not appear within ${DEV_DIGEST_RUN_APPEAR_SECS:-120}s — rendering what we have" >&2
        return 0
    fi
    _dn_wait_run "$repo" "$new_id"
    return 0
}

# Download the newest snapshots (one per successful run) from the digest workflow's
# Actions artifacts into _DN_RAW, then keep the newest _DN_RETENTION locally. No
# branch is involved (the repo ruleset forbids pushing one), and the snapshots are
# public data. Best-effort: the snapshots already local are kept on failure, so the
# report still shows the last data you had.
_dn_sync_raw() {
    local repo ids id tmp
    repo="$(_dn_repo)"
    [[ -n "$repo" ]] || { echo "warn: no origin remote to find snapshots" >&2; return 0; }
    # Trigger today's run if the scheduled one was dropped, so a fresh snapshot exists
    # to download below (best-effort; never blocks the download of what already ran).
    _dn_ensure_today_run "$repo"
    mkdir -p "$_DN_RAW"
    if ! ids="$(_dn_capture gh run list --repo "$repo" --workflow "$_DN_WORKFLOW" --status success \
            --limit "$_DN_RETENTION" --json databaseId --jq '.[].databaseId')"; then
        echo "warn: could not list digest runs (keeping local snapshots)" >&2
        return 0
    fi
    [[ -n "$ids" ]] || { echo "No digest snapshots yet — has the workflow run?" >&2; return 0; }
    tmp="$(mktemp -d)"
    while read -r id; do
        [[ -n "$id" ]] || continue
        _dn_retry gh run download "$id" --repo "$repo" -n "$_DN_ARTIFACT" -D "${tmp}/${id}" \
            || echo "warn: could not download snapshot from run ${id}" >&2
    done <<< "$ids"
    # Copy the raw-*.json files out (gh may nest them under the artifact name).
    find "$tmp" -name 'raw-*.json' -exec cp -f {} "$_DN_RAW/" \; 2>/dev/null || true
    rm -rf "$tmp"
    # Keep only the newest _DN_RETENTION snapshots locally. `find` (not `ls`) so an
    # empty dir is a clean no-op instead of a pipefail that aborts under `set -e`.
    find "$_DN_RAW" -maxdepth 1 -name 'raw-*.json' 2>/dev/null \
        | sort | head -n "-${_DN_RETENTION}" | xargs -r rm -f
}

_dn_proxy_port() {
    podman inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$_DN_CONTAINER" 2>/dev/null \
        | sed -n 's/^PROXY_PORT=//p'
}

# The guest->host passt path is flaky in the just-booted login window — the digest
# is the only container that boots right after login, before passt has settled, so
# an immediate summarize hits HTTP 000 even though the proxy is up on the host.
# Poll from inside the sandbox until it can actually reach the proxy, or give up
# after DEV_DIGEST_PROXY_WAIT_SECS. Returns 0 when reachable, 1 on timeout.
_dn_wait_proxy_reachable() {
    local container="$1" port="$2"
    local deadline=$(( SECONDS + ${DEV_DIGEST_PROXY_WAIT_SECS:-240} )) code
    while :; do
        code="$(ssh -q "$container" \
            "curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://host.internal:${port}/" \
            2>/dev/null)" || code="000"
        [[ -n "$code" && "$code" != "000" ]] && return 0
        (( SECONDS >= deadline )) && return 1
        sleep "${DEV_DIGEST_PROXY_POLL_SECS:-5}"
    done
}

# Record a connectivity skip in each day's .err so the rendered degraded banner's
# "what happened" pointer has content even though summarize was never attempted.
_dn_note_unreachable() {
    local date
    mkdir -p "$_DN_LOG"
    for date in "$@"; do
        printf 'summarize skipped %s: the sandbox could not reach the host proxy (passt not ready in the post-login window).\nsee: journalctl --user -u dev-digest\n' \
            "$(date -u +%FT%TZ)" > "${_DN_LOG}/gist-${date}.err"
    done
}

# Summarize one raw/model JSON in the running sandbox with the given prompt,
# writing validated gist JSON to <gist-out>. Returns 1 on any failure (callers
# then render without AI gists). PROXY_PORT is passed explicitly: an ssh command
# does not inherit the container's podman env.
_dn_summarize_in_sandbox() {
    local src="$1" prompt="$2" gist_out="$3"
    local tag port
    tag="$(basename "${gist_out%.json}")"
    # On failure keep the sandbox's stderr (.err) and the rejected reply (.bad.json)
    # under _DN_LOG, one pair per day overwritten each attempt, so a silent failure
    # can be diagnosed; both are removed once the day summarizes cleanly.
    local tmp="${_DN_LOG}/${tag}.tmp.json" err="${_DN_LOG}/${tag}.err" bad="${_DN_LOG}/${tag}.bad.json"
    mkdir -p "$_DN_LOG"
    : > "$err"
    port="$(_dn_proxy_port)"
    [[ -n "$port" ]] || { echo "warn: no PROXY_PORT for ${_DN_CONTAINER}" >&2; return 1; }
    if ! scp -q "$src" "${_DN_CONTAINER}:/tmp/digest-raw.json" 2>>"$err" \
        || ! scp -q "$prompt" "${_DN_CONTAINER}:/tmp/digest-prompt.txt" 2>>"$err"; then
        echo "warn: could not copy inputs to '${_DN_CONTAINER}' — see ${err}" >&2
        return 1
    fi
    if ssh -q "$_DN_CONTAINER" \
            "PROXY_PORT='${port}' DIGEST_MODEL='${_DN_MODEL}' bash -s -- /tmp/digest-raw.json /tmp/digest-prompt.txt" \
            < "${_DN_SCRIPTS}/summarize-in-sandbox.sh" > "$tmp" 2>>"$err" \
        && [[ -s "$tmp" ]] \
        && python3 -I -c 'import json,sys; json.load(open(sys.argv[1]))' "$tmp" 2>>"$err"; then
        mv -f "$tmp" "$gist_out"
        rm -f "$err" "$bad"
        return 0
    fi
    if [[ -s "$tmp" ]]; then
        mv -f "$tmp" "$bad"
        echo "warn: summarize failed for ${tag} — see ${err} and ${bad}" >&2
    else
        rm -f "$tmp"
        echo "warn: summarize failed for ${tag} (no output) — see ${err}" >&2
    fi
    return 1
}

# Summarize one GitHub-digest day (caller renders from titles on failure).
_dn_summarize_day() {
    local date="$1"
    _dn_summarize_in_sandbox "${_DN_RAW}/raw-${date}.json" "$_DN_PROMPT" \
        "${_DN_GIST}/gist-${date}.json"
}

_dn_render() {
    python3 -I "${_DN_SCRIPTS}/render.py" --raw-dir "$_DN_RAW" --gist-dir "$_DN_GIST" \
        --out-dir "$_DN_HTML" --config "$_DN_CONFIG" --log-dir "$_DN_LOG" \
        --zulip-raw-dir "$_DN_ZULIP_RAW" --zulip-gist-dir "$_DN_ZULIP_GIST"
}

_dn_pull() {
    mkdir -p "$_DN_RAW" "$_DN_GIST" "$_DN_HTML"
    _dn_sync_raw
    _dn_zulip_refresh   # fetch today's Zulip once (no-op if already done today / unconfigured)

    # GitHub days with a snapshot but no AI summary yet.
    local missing=() raw date
    shopt -s nullglob
    for raw in "${_DN_RAW}"/raw-*.json; do
        date="$(basename "$raw" .json)"; date="${date#raw-}"
        [[ -f "${_DN_GIST}/gist-${date}.json" ]] || missing+=("$date")
    done
    shopt -u nullglob
    # Zulip days with summary-mode content but no gist yet (new or a failed retry).
    local zmissing=()
    mapfile -t zmissing < <(_dn_zulip_pending_days)

    if (( ${#missing[@]} + ${#zmissing[@]} > 0 )) && _dn_ensure_sandbox; then
        if _dev_ensure_running "$_DN_CONTAINER" && _dev_container_running "$_DN_CONTAINER"; then
            if _dn_wait_proxy_reachable "$_DN_CONTAINER" "$(_dn_proxy_port)"; then
                for date in "${missing[@]}"; do
                    echo "Summarizing ${date}..."
                    _dn_summarize_day "$date" \
                        || echo "warn: summarize failed for ${date} — rendering it from titles" >&2
                done
                (( ${#zmissing[@]} )) && _dn_zulip_summarize_days "${zmissing[@]}"
            else
                echo "warn: sandbox '${_DN_CONTAINER}' cannot reach the proxy (passt not ready?) —" \
                     "skipping AI summaries; days render from titles and retry next run." >&2
                (( ${#missing[@]} )) && _dn_note_unreachable "${missing[@]}"
                (( ${#zmissing[@]} )) && _dn_zulip_note_reason \
                    "Sandbox could not reach the host proxy (passt not ready); will retry next login." \
                    "${zmissing[@]}"
            fi
        else
            echo "warn: could not start sandbox '${_DN_CONTAINER}' — rendering from titles" >&2
            (( ${#zmissing[@]} )) && _dn_zulip_note_reason \
                "Could not start the summary sandbox; will retry next login." "${zmissing[@]}"
        fi
        _dn_teardown_sandbox
    elif (( ${#zmissing[@]} > 0 )) && [[ ! -s "$DEV_PI_API_KEY_FILE" ]]; then
        _dn_zulip_note_reason "No pi API key configured; AI summary skipped until it is present." \
            "${zmissing[@]}"
    fi

    if find "$_DN_RAW" -maxdepth 1 -name 'raw-*.json' 2>/dev/null | grep -q . \
        || find "$_DN_ZULIP_RAW" -maxdepth 1 -name 'zulip-*.json' 2>/dev/null | grep -q .; then
        _dn_render
        _dn_zulip_trim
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
    echo "Creating digest sandbox '${_DN_CONTAINER}' (study + --pi)..."
    local rc=0
    _dev_lock_shared
    # No Bob key: the sandbox reads untrusted public text and never runs Bob.
    DEV_PI_OVERRIDE=on DEV_BOB_SECRET=off _dev_create_container "$_DN_CONTAINER" "study/digest" || rc=$?
    _dev_lock_release
    if (( rc != 0 )); then
        echo "warn: could not create the digest sandbox — rendering from titles." >&2
        return 1
    fi
    return 0
}

# Remove the digest sandbox after a run. It is a disposable summarizer (one proxy
# request), not a long-lived dev environment, so it should not linger between
# logins. Its disk images under dev-sandbox-disks are host files that persist, so
# the next run recreates the container from them; _dev_maybe_stop_proxy then drops
# the proxy once no other dev container needs it.
_dn_teardown_sandbox() {
    _dev_container_exists "$_DN_CONTAINER" || return 0
    podman rm -f "$_DN_CONTAINER" >/dev/null 2>&1 || true
    _dev_maybe_stop_proxy "$_DN_CONTAINER" || true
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

# The Zulip section lives at the end of each day's report, so open the combined index.
_dn_zulip_open() { _dn_open; }

# Fetch today's unread Zulip into a dated snapshot and mark it read — at most once
# per UTC day, so the report is one-per-day (like the GitHub daily snapshot) and
# safe to call on every login. Does not summarize, render, or open anything, and
# returns 0 even when Zulip is unconfigured or the fetch fails, so it never breaks
# the GitHub pull it runs beside. --dry-run previews without persisting or marking.
_dn_zulip_refresh() {
    local dry_run=""
    if [[ "${1:-}" == "--dry-run" ]]; then dry_run="--dry-run"; fi
    [[ -s "$_DN_ZULIPRC" && -f "$_DN_ZULIP_CONFIG" ]] || return 0

    mkdir -p "$_DN_ZULIP_RAW" "$_DN_ZULIP_GIST"
    local date raw model
    date="$(date -u +%F)"
    raw="${_DN_ZULIP_RAW}/zulip-${date}.json"

    if [[ -n "$dry_run" ]]; then
        # Preview only: fetch to throwaway files, mark nothing, leave today's real
        # snapshot and the once-per-day guard untouched.
        local tmp_raw tmp_model
        tmp_raw="$(mktemp)"; tmp_model="$(mktemp)"
        python3 -I "${_DN_SCRIPTS}/zulip_fetch.py" --zuliprc "$_DN_ZULIPRC" \
            --config "$_DN_ZULIP_CONFIG" --date "$date" --raw-out "$tmp_raw" \
            --model-out "$tmp_model" --dry-run \
            || echo "dev news zulip: dry-run fetch failed" >&2
        rm -f "$tmp_raw" "$tmp_model"
        return 0
    fi

    if [[ -f "$raw" ]]; then return 0; fi   # once-per-day guard: today already captured

    # zulip_fetch requires a model path; summarize re-derives from the raw, so the
    # fetch-time model is discarded and today + retried days use one derivation path.
    model="$(mktemp)"
    if python3 -I "${_DN_SCRIPTS}/zulip_fetch.py" --zuliprc "$_DN_ZULIPRC" \
            --config "$_DN_ZULIP_CONFIG" --date "$date" --raw-out "$raw" \
            --model-out "$model"; then
        rm -f "$model"
    else
        echo "warn: Zulip fetch failed — keeping the last snapshot" >&2
        rm -f "$model"
    fi
    return 0
}

# Echo the dates of Zulip snapshots that have summary-mode content but no AI gist
# yet — the (re)summarize set. Mirrors the GitHub missing-gist scan in _dn_pull; a
# snapshot with only topics-mode channels needs no gist and is never listed.
_dn_zulip_pending_days() {
    local raw date
    shopt -s nullglob
    for raw in "${_DN_ZULIP_RAW}"/zulip-*.json; do
        date="$(basename "$raw" .json)"; date="${date#zulip-}"
        [[ -f "${_DN_ZULIP_GIST}/zulip-gist-${date}.json" ]] && continue
        if [[ "$(python3 -I "${_DN_SCRIPTS}/zulip_model.py" --raw "$raw" 2>/dev/null)" == "1" ]]; then
            echo "$date"
        fi
    done
    shopt -u nullglob
}

# Record a one-line reason that a set of Zulip days could not be summarized, so the
# rendered degraded banner can name it. Mirrors _dn_note_unreachable for GitHub.
_dn_zulip_note_reason() {
    local reason="$1"; shift
    local date
    mkdir -p "$_DN_LOG"
    for date in "$@"; do
        printf '%s\n' "$reason" > "${_DN_LOG}/zulip-gist-${date}.reason"
    done
}

# Summarize one Zulip day from its stored raw (no re-fetch, no token): derive the
# model-input subset with zulip_model.py, then summarize in the sandbox. On success
# the day's .reason marker is cleared; on failure it is set so the page names why.
# The caller must have ensured the sandbox is running and reachable.
_dn_zulip_summarize_day() {
    local date="$1"
    local raw="${_DN_ZULIP_RAW}/zulip-${date}.json"
    local gist="${_DN_ZULIP_GIST}/zulip-gist-${date}.json"
    local reason="${_DN_LOG}/zulip-gist-${date}.reason"
    local model; model="$(mktemp)"
    if [[ "$(python3 -I "${_DN_SCRIPTS}/zulip_model.py" --raw "$raw" --out "$model" 2>/dev/null)" != "1" ]]; then
        rm -f "$model"; return 0   # nothing summarizable (caller already filtered)
    fi
    mkdir -p "$_DN_LOG"
    if _dn_summarize_in_sandbox "$model" "$_DN_ZULIP_PROMPT" "$gist"; then
        rm -f "$model" "$reason"
        return 0
    fi
    rm -f "$model"
    printf 'Summarization failed; it will be retried on the next login.\n' > "$reason"
    return 1
}

# Summarize each given Zulip day, warning (not failing) on a per-day error.
_dn_zulip_summarize_days() {
    local date
    for date in "$@"; do
        echo "Summarizing Zulip ${date}..."
        _dn_zulip_summarize_day "$date" \
            || echo "warn: Zulip summarize failed for ${date} — rendering topics only" >&2
    done
}

# Keep only the newest _DN_RETENTION Zulip snapshots and gists (dated files only).
# `find` (not `ls`) so an empty dir is a clean no-op instead of a pipefail that
# aborts the login pull under `set -e`.
_dn_zulip_trim() {
    find "$_DN_ZULIP_RAW" -maxdepth 1 -name 'zulip-*.json' 2>/dev/null \
        | sort | head -n "-${_DN_RETENTION}" | xargs -r rm -f
    find "$_DN_ZULIP_GIST" -maxdepth 1 -name 'zulip-gist-*.json' 2>/dev/null \
        | sort | head -n "-${_DN_RETENTION}" | xargs -r rm -f
}

# Summarize every Zulip day still missing its gist, booting the sandbox for the
# duration and recording the reason when it or the proxy is unavailable. Used by the
# manual command; the login pull folds the same days into its shared GitHub session.
_dn_zulip_catch_up() {
    local zmissing=()
    mapfile -t zmissing < <(_dn_zulip_pending_days)
    (( ${#zmissing[@]} > 0 )) || return 0
    if _dn_ensure_sandbox; then
        if _dev_ensure_running "$_DN_CONTAINER" && _dev_container_running "$_DN_CONTAINER" \
            && _dn_wait_proxy_reachable "$_DN_CONTAINER" "$(_dn_proxy_port)"; then
            _dn_zulip_summarize_days "${zmissing[@]}"
        else
            echo "warn: could not reach the proxy — rendering topics only" >&2
            _dn_zulip_note_reason \
                "Sandbox could not reach the host proxy (passt not ready); will retry next login." \
                "${zmissing[@]}"
        fi
        _dn_teardown_sandbox
    elif [[ ! -s "$DEV_PI_API_KEY_FILE" ]]; then
        _dn_zulip_note_reason "No pi API key configured; AI summary skipped until it is present." \
            "${zmissing[@]}"
    fi
}

# Manual Zulip refresh: fetch today's unread once (host-side, token in keys/zuliprc),
# summarize any day still missing its gist in the sandbox, render, and open. The auto
# login pull does the same fetch + summarize; this forces it by hand. The token never
# enters the sandbox: only the model-input subset (summary channels) is sent there,
# and topics-mode channels are excluded entirely. --dry-run marks and persists nothing.
_dn_zulip() {
    case "${1:-}" in
        open) _dn_zulip_open; return $? ;;
        --dry-run|"") : ;;
        *) echo "dev news zulip: unknown arg '$1' (use: open | --dry-run)" >&2; return 1 ;;
    esac

    if [[ ! -s "$_DN_ZULIPRC" ]]; then
        echo "dev news zulip: Zulip credentials not found at ${_DN_ZULIPRC}" >&2
        return 1
    fi
    if [[ ! -f "$_DN_ZULIP_CONFIG" ]]; then
        echo "dev news zulip: no channel config at ${_DN_ZULIP_CONFIG}" >&2
        echo "  create it from ${_DN_SCRIPTS}/zulip-channels.example.json" >&2
        return 1
    fi

    _dn_zulip_refresh "${1:-}"
    if [[ "${1:-}" == "--dry-run" ]]; then
        _dn_render
        _dn_zulip_open
        return 0
    fi

    _dn_zulip_catch_up
    _dn_render   # rebuild the combined report (GitHub digest + each day's Zulip section)
    _dn_zulip_trim
    _dn_zulip_open
}

# Dispatch only when executed directly; sourcing just defines the functions.
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    case "${1:-open}" in
        open|"") _dn_open ;;
        pull) _dn_pull ;;
        status) _dn_status ;;
        setup) _dn_setup ;;
        zulip) shift; _dn_zulip "$@" ;;
        help|-h|--help) _dn_usage ;;
        *) echo "dev news: unknown subcommand '$1'" >&2; _dn_usage >&2; exit 1 ;;
    esac
fi

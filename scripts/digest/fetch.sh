#!/bin/bash
# Fetch the public data for one daily digest snapshot and assemble raw-DATE.json.
#
# Read-only: it only queries GitHub (gh, authenticated by GH_TOKEN in Actions) and
# fetches public feeds (curl). It never writes to any upstream. Every fetch is
# best-effort — a failure removes that intermediate file so build_raw.py records
# the source as unavailable instead of failing the run.
#
# Usage: fetch.sh --since YYYY-MM-DD [--date YYYY-MM-DD] [--out FILE]
set -euo pipefail

DIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
CONFIG="${DIGEST_CONFIG:-${DIR}/sources.json}"

SINCE=""
DATE="$(date -u +%F)"
OUT=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --since) SINCE="$2"; shift 2 ;;
        --since=*) SINCE="${1#*=}"; shift ;;
        --date) DATE="$2"; shift 2 ;;
        --date=*) DATE="${1#*=}"; shift ;;
        --out) OUT="$2"; shift 2 ;;
        --out=*) OUT="${1#*=}"; shift ;;
        *) echo "fetch.sh: unknown arg '$1'" >&2; exit 2 ;;
    esac
done
[[ -n "$SINCE" ]] || { echo "fetch.sh: --since is required" >&2; exit 2; }
OUT="${OUT:-raw-${DATE}.json}"

for tool in gh jq python3; do
    command -v "$tool" >/dev/null || { echo "fetch.sh: $tool is required" >&2; exit 1; }
done

Q_REPO="$(jq -r '.repos.quarkus' "$CONFIG")"
K_REPO="$(jq -r '.repos.keycloak' "$CONFIG")"
CN_LABEL="$(jq -r '.keycloak_cloud_native_label' "$CONFIG")"
Q_BLOG="$(jq -r '.feeds.quarkus_blog // empty' "$CONFIG")"
K_BLOG="$(jq -r '.feeds.keycloak_blog // empty' "$CONFIG")"
mapfile -t SEC_LABELS < <(jq -r '.security_labels[]' "$CONFIG")
ME="$(jq -r '.me // empty' "$CONFIG")"

# Items you are already involved in carry no news for you — you are subscribed to
# them. involves: covers author, assignee, commenter and @-mention; reviewed-by:
# adds a reviewer (issues cannot be reviewed, so only PR searches use it). The merged
# PR query (gh pr list --search) takes these negated qualifiers inside the search
# string; the issue query (gh search issues) takes them as positional args after "--"
# (gh would otherwise read a leading "-" as a flag).
PR_EXCLUDE_SEARCH=""
ISSUE_EXCLUDE_SELF=()
if [[ -n "$ME" ]]; then
    PR_EXCLUDE_SEARCH=" -involves:${ME} -reviewed-by:${ME}"
    ISSUE_EXCLUDE_SELF=("-involves:${ME}")
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/digest-fetch.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

PR_FIELDS="number,title,labels,author,createdAt,baseRefName"

# GitHub is flaky (rate limits, 5xx, transient network), so every fetch retries
# with backoff. Seconds to wait before attempts 2 and 3 (3 attempts total).
_DIGEST_BACKOFF=(4 10)

# Fetch JSON from a gh/api command to <out>, retrying. Each attempt truncates
# <out>, so a partial write from a failed attempt is never kept. Returns 0 with a
# non-empty file on success, 1 on failure (file removed).
_fetch_json() {
    local out="$1" i; shift
    for i in 0 1 2; do
        if "$@" >"$out" 2>/dev/null && [[ -s "$out" ]]; then
            return 0
        fi
        (( i < 2 )) && {
            echo "fetch.sh: ${out##*/}: attempt $((i + 1)) failed, retry in ${_DIGEST_BACKOFF[i]}s" >&2
            sleep "${_DIGEST_BACKOFF[i]}"
        }
    done
    rm -f "$out"
    return 1
}

# Download a URL to <out> with retries (feeds).
_fetch_file() {
    local out="$1" url="$2" i
    for i in 0 1 2; do
        if curl -fsSL --max-time 25 "$url" >"$out" 2>/dev/null && [[ -s "$out" ]]; then
            return 0
        fi
        (( i < 2 )) && sleep "${_DIGEST_BACKOFF[i]}"
    done
    rm -f "$out"
    return 1
}

# Run a read command with retries, passing its stdout through (for captures).
_retry() {
    local i
    for i in 0 1 2; do
        "$@" && return 0
        (( i < 2 )) && sleep "${_DIGEST_BACKOFF[i]}"
    done
    return 1
}

# Best-effort fetch to <out>: retries, and only notes unavailability — a dropped
# non-core source must not fail the whole run (build_raw marks it in "sources").
_try() {
    local out="$1"; shift
    _fetch_json "$out" "$@" \
        || echo "fetch.sh: source unavailable after retries: ${out##*/}" >&2
    return 0
}

echo "fetch.sh: window ${SINCE} → ${DATE}"

# ── Merged PRs (both projects) ────────────────────────────────────────────────
# gh pr list (not gh search prs) so the base branch comes back in --json: the digest
# shows the target branch on every non-default-branch PR. --state merged keeps the
# query from defaulting to open; the date window and self-exclusion go in --search.
_try "$WORK/quarkus.merged.json" \
    gh pr list --repo "$Q_REPO" --state merged --limit 200 --json "$PR_FIELDS" \
    --search "merged:>=${SINCE}${PR_EXCLUDE_SEARCH}"
_try "$WORK/keycloak.merged.json" \
    gh pr list --repo "$K_REPO" --state merged --limit 200 --json "$PR_FIELDS" \
    --search "merged:>=${SINCE}${PR_EXCLUDE_SEARCH}"

# ── Open issues: OR over labels, deduped by number ────────────────────────────
_issues_or() {
    local out="$1" repo="$2"; shift 2
    local acc="$WORK/.issues.acc" tmp="$WORK/.issues.lbl" lbl
    : >"$acc"
    for lbl in "$@"; do
        if _fetch_json "$tmp" gh search issues --repo "$repo" --state open --label "$lbl" \
                --limit 60 --json "number,title,labels,url,author,createdAt" \
                -- "updated:>=${SINCE}" "${ISSUE_EXCLUDE_SELF[@]}"; then
            cat "$tmp" >>"$acc"; printf '\n' >>"$acc"
        else
            echo "fetch.sh: issues label unavailable: ${lbl}" >&2
        fi
    done
    rm -f "$tmp"
    if [[ -s "$acc" ]]; then
        jq -s 'add | unique_by(.number)' "$acc" >"$out" 2>/dev/null || rm -f "$out"
    fi
    rm -f "$acc"
}
_issues_or "$WORK/quarkus.issues.json" "$Q_REPO" "${SEC_LABELS[@]}"
_issues_or "$WORK/keycloak.issues.json" "$K_REPO" "$CN_LABEL"

# ── Keycloak cloud-native open PRs, with reviews/comments (for "awaiting you") ─
_cn_open() {
    local out="$1" nums n acc="$WORK/.cn.acc" tmp="$WORK/.cn.pr"
    nums="$(_retry gh pr list --repo "$K_REPO" --label "$CN_LABEL" --state open \
        --limit 100 --json number --jq '.[].number' 2>/dev/null)" || {
        echo "fetch.sh: could not list cloud-native PRs after retries" >&2
        return 0
    }
    : >"$acc"
    for n in $nums; do
        if _fetch_json "$tmp" gh pr view "$n" --repo "$K_REPO" \
                --json "number,title,labels,author,createdAt,reviews,comments,baseRefName,isDraft"; then
            cat "$tmp" >>"$acc"; printf '\n' >>"$acc"
        else
            echo "fetch.sh: PR ${n} view unavailable" >&2
        fi
    done
    rm -f "$tmp"
    [[ -s "$acc" ]] && jq -s '.' "$acc" >"$out" 2>/dev/null || true
    rm -f "$acc"
}
_cn_open "$WORK/keycloak.cloudnative_open.json"

# ── Heads-up: blogs, releases, milestones (all best-effort) ───────────────────
if [[ -n "$Q_BLOG" ]]; then _fetch_file "$WORK/quarkus.blog.xml" "$Q_BLOG" || echo "fetch.sh: quarkus blog unavailable" >&2; fi
if [[ -n "$K_BLOG" ]]; then _fetch_file "$WORK/keycloak.blog.xml" "$K_BLOG" || echo "fetch.sh: keycloak blog unavailable" >&2; fi
_try "$WORK/quarkus.releases.json"  gh api "repos/${Q_REPO}/releases?per_page=5"
_try "$WORK/keycloak.releases.json" gh api "repos/${K_REPO}/releases?per_page=5"
# Quarkus migration guides: scrape the wiki index page (build_raw parses the newest
# guides out of it). The wiki runs ahead of releases, so it also carries the guide
# for the next, not-yet-released version.
_fetch_file "$WORK/quarkus.migration.html" "https://github.com/${Q_REPO}/wiki/Migration-Guides" \
    || echo "fetch.sh: quarkus migration guides unavailable" >&2
_try "$WORK/keycloak.milestones.json" gh api "repos/${K_REPO}/milestones?state=open&sort=due_on&direction=asc&per_page=8"

# ── Assemble ──────────────────────────────────────────────────────────────────
python3 -I "$DIR/build_raw.py" --work "$WORK" --date "$DATE" --since "$SINCE" \
    --config "$CONFIG" --out "$OUT"

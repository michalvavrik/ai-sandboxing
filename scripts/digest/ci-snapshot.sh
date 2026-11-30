#!/bin/bash
# GitHub Actions entrypoint: fetch today's PUBLIC snapshot and leave it in OUT_DIR
# for the workflow to upload as an artifact. No git push — the repo's branch
# ruleset forbids the Actions bot from writing a branch, and the snapshot is just
# public data, so it travels as an Actions artifact that the laptop downloads with
# gh. Uses only the ephemeral GH_TOKEN (auto-masked, scoped to this repo).
#
# The window spans the last successful run's day to today, so a missed day is
# covered. An all-core-failed snapshot fails the run (so it is not the "last
# success") rather than being published, so the next run still covers today.
#
# Usage: ci-snapshot.sh <out-dir>
set -euo pipefail

DIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
CONFIG="${DIGEST_CONFIG:-${DIR}/sources.json}"
OUT_DIR="${1:?output dir required}"
TODAY="$(date -u +%F)"

: "${GITHUB_REPOSITORY:?set by Actions}"
: "${GH_TOKEN:?set by Actions (GITHUB_TOKEN)}"

mkdir -p "$OUT_DIR"

# Day of the previous successful run (this run is not success yet, so --status
# success returns the prior one). First ever run falls back to yesterday.
prev="$(gh run list --repo "$GITHUB_REPOSITORY" --workflow digest.yml --status success \
    --limit 1 --json createdAt --jq '.[0].createdAt // empty' 2>/dev/null | cut -dT -f1)" || prev=""
SINCE="${prev:-$(date -u -d 'yesterday' +%F)}"

SNAP="${OUT_DIR}/raw-${TODAY}.json"
"${DIR}/fetch.sh" --since "$SINCE" --date "$TODAY" --out "$SNAP"

# Refuse to publish when every core source failed (likely a GitHub outage): fail
# the run so it is not counted as the last success, and the next run's window
# still covers today instead of locking in an empty day.
core_ok="$(jq '[.sources["quarkus.merged", "keycloak.merged", "keycloak.cloud_native_open"].ok]
    | map(select(. == true)) | length' "$SNAP" 2>/dev/null || echo 0)"
if [[ "${core_ok:-0}" -eq 0 ]]; then
    echo "ci-snapshot: all core sources failed (GitHub outage?) — failing so the next run retries." >&2
    rm -f "$SNAP"
    exit 1
fi

echo "ci-snapshot: wrote ${SNAP} (window ${SINCE} → ${TODAY})"

#!/bin/bash
# GitHub Actions entrypoint: fetch today's public snapshot and publish it to the
# orphan `digest-data` branch (raw snapshots only — the curated report is rendered
# later on the laptop). No secrets are used beyond GITHUB_TOKEN, which is
# ephemeral, auto-masked in logs, and scoped to this repository.
#
# The window spans from the newest snapshot already on the branch to today, so a
# missed day is covered automatically.
set -euo pipefail

DIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
CONFIG="${DIGEST_CONFIG:-${DIR}/sources.json}"
BRANCH="${DIGEST_DATA_BRANCH:-digest-data}"
RETENTION="$(jq -r '.retention // 15' "$CONFIG")"
TODAY="$(date -u +%F)"

: "${GITHUB_REPOSITORY:?set by Actions}"
: "${GITHUB_TOKEN:?set by Actions}"
REMOTE="https://x-access-token:${GITHUB_TOKEN}@github.com/${GITHUB_REPOSITORY}.git"

DATADIR="$(mktemp -d "${TMPDIR:-/tmp}/digest-data.XXXXXX")"
trap 'rm -rf "$DATADIR"' EXIT

# Fresh checkout of just the data branch, or a new orphan when it does not exist.
if git clone --quiet --depth 1 --branch "$BRANCH" "$REMOTE" "$DATADIR" 2>/dev/null; then
    echo "publish: existing ${BRANCH} checked out"
else
    echo "publish: ${BRANCH} does not exist yet — creating orphan"
    git init --quiet "$DATADIR"
    git -C "$DATADIR" checkout --quiet --orphan "$BRANCH"
    git -C "$DATADIR" remote add origin "$REMOTE"
fi
git -C "$DATADIR" config user.name "github-actions[bot]"
git -C "$DATADIR" config user.email "41898282+github-actions[bot]@users.noreply.github.com"

# Window: from the newest snapshot already present to today (covers missed days).
NEWEST="$(ls "$DATADIR"/raw-*.json 2>/dev/null | sed -E 's:.*/raw-(.*)\.json:\1:' | sort | tail -1 || true)"
SINCE="${NEWEST:-$(date -u -d 'yesterday' +%F)}"
echo "publish: window ${SINCE} → ${TODAY}"

SNAP="$DATADIR/raw-${TODAY}.json"
GH_TOKEN="$GITHUB_TOKEN" "${DIR}/fetch.sh" --since "$SINCE" --date "$TODAY" --out "$SNAP"

# Refuse to publish when every core source failed (likely a GitHub outage). The
# newest date then stays unchanged, so the next run's window still covers today
# and retries, instead of locking in an empty day. Exit 0: it is handled, not a
# crash, and the report's staleness banner makes the gap visible to the reader.
core_ok="$(jq '[.sources["quarkus.merged", "keycloak.merged", "keycloak.cloud_native_open"].ok]
    | map(select(. == true)) | length' "$SNAP" 2>/dev/null || echo 0)"
if [[ "${core_ok:-0}" -eq 0 ]]; then
    echo "publish: all core sources failed (GitHub outage?) — not publishing; next run retries." >&2
    rm -f "$SNAP"
    exit 0
fi

# Keep only the newest RETENTION snapshots.
ls "$DATADIR"/raw-*.json 2>/dev/null | sort | head -n "-${RETENTION}" | xargs -r rm -f

git -C "$DATADIR" add -A
if git -C "$DATADIR" diff --cached --quiet; then
    echo "publish: no change"
    exit 0
fi
git -C "$DATADIR" commit --quiet -m "digest data ${TODAY}"
for _attempt in 1 2 3; do
    if git -C "$DATADIR" push --quiet origin "HEAD:${BRANCH}"; then
        echo "publish: pushed raw-${TODAY}.json to ${BRANCH}"
        exit 0
    fi
    echo "publish: push attempt ${_attempt} failed, retrying in $((_attempt * 5))s" >&2
    sleep $((_attempt * 5))
done
echo "publish: push failed after retries" >&2
exit 1

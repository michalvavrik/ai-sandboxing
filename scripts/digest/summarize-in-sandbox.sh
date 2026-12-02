#!/bin/bash
# Runs INSIDE the --pi digest sandbox. Summarizes one raw snapshot into gist JSON
# with a single Anthropic Messages request sent through the host proxy's
# /pi-anthropic route: the proxy injects the real API key (keys/claude-api-key),
# which never enters this VM. The snapshot is untrusted public data; the model has
# no tools and no secrets, so the worst an injected instruction can do is produce
# odd prose (which the host renderer escapes and length-caps).
#
# Prints the gist JSON to stdout. Usage: summarize-in-sandbox.sh RAW.json PROMPT.txt
set -euo pipefail

RAW="${1:?raw snapshot path required}"
PROMPT="${2:?prompt path required}"
MODEL="${DIGEST_MODEL:-claude-opus-5-5}"
MAXTOK="${DIGEST_MAX_TOKENS:-8000}"
PORT="${PROXY_PORT:?PROXY_PORT not set — not a --pi container?}"

for tool in jq curl; do
    command -v "$tool" >/dev/null || { echo "summarize: $tool missing" >&2; exit 1; }
done

req="$(mktemp)"
trap 'rm -f "$req"' EXIT

jq -n --arg model "$MODEL" --argjson max "$MAXTOK" \
    --rawfile sys "$PROMPT" --rawfile data "$RAW" \
    '{model: $model, max_tokens: $max, system: $sys,
      messages: [{role: "user", content: $data}]}' > "$req"

# POST with retries. Anthropic 429 (rate limit) and 529 (overloaded) are common,
# and the proxy or network can blip. Retry those and 5xx; fail fast on other 4xx.
_post() {
    local attempt out http body
    for attempt in 1 2 3 4; do
        out="$(curl -sS --max-time 180 -w $'\n%{http_code}' -X POST \
            "http://host.internal:${PORT}/pi-anthropic/v1/messages" \
            -H "content-type: application/json" \
            -H "anthropic-version: 2023-06-01" \
            --data @"$req" 2>/dev/null)" || out=$'\n000'
        http="${out##*$'\n'}"
        body="${out%$'\n'*}"
        case "$http" in
            200) printf '%s' "$body"; return 0 ;;
            408|409|425|429|500|502|503|504|529|000)
                echo "summarize: HTTP ${http}, retry ${attempt}/4 in $((attempt * 5))s" >&2
                sleep $((attempt * 5)) ;;
            *)
                echo "summarize: HTTP ${http} (not retryable): $(printf '%s' "$body" | head -c 200)" >&2
                return 1 ;;
        esac
    done
    echo "summarize: gave up after retries" >&2
    return 1
}

resp="$(_post)" || exit 1

# A truncated reply (hit max_tokens) is incomplete JSON and would fail the parse
# below as a misleading "invalid JSON"; name the real cause instead.
if [[ "$(printf '%s' "$resp" | jq -r '.stop_reason // empty')" == "max_tokens" ]]; then
    echo "summarize: reply truncated at the ${MAXTOK}-token cap (stop_reason=max_tokens); raise DIGEST_MAX_TOKENS" >&2
    exit 1
fi

text="$(printf '%s' "$resp" | jq -r '[.content[]? | select(.type == "text") | .text] | join("")')"
if [[ -z "$text" ]]; then
    echo "summarize: empty model response: $(printf '%s' "$resp" | jq -c '{type, error, stop_reason}' 2>/dev/null)" >&2
    exit 1
fi

# Extract the JSON object from the reply (tolerating stray prose or code fences)
# and validate it. The model is asked for JSON in the prompt; newer models reject
# assistant prefill, so we parse the object out here instead of forcing it.
gist="$(printf '%s' "$text" | python3 -c 'import sys, json
t = sys.stdin.read()
a, b = t.find("{"), t.rfind("}")
if a < 0 or b <= a:
    sys.exit("no JSON object in response")
s = t[a:b + 1]
json.loads(s)
sys.stdout.write(s)')" || { echo "summarize: model did not return valid JSON" >&2; exit 1; }
printf '%s\n' "$gist"

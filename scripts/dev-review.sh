#!/bin/bash
set -euo pipefail
source "$(dirname "$(readlink -f "$0")")/dev-common.sh"

_devreview_usage() {
    echo "Usage: dev review [options] [url|.|container-name|follow-up-text]"
    echo "       dev <github-url>|. --loop[=profile|list] [options]"
    echo ""
    echo "Run a headless AI review in a dev container (multi-model loop by default)."
    echo ""
    echo "Modes:"
    echo "  dev review <url>                Set up container from GitHub URL and review"
    echo "  dev review .                    Push the current project's branch into its container (like dev .) and review"
    echo "  dev review [container-name]     Run first review in named/current container"
    echo '  dev review "follow-up text"     Resume session with follow-up question'
    echo ""
    echo "Options:"
    echo "  With no --loop=off and no --agent/--model, dev review runs the multi-model loop below."
    echo "  --loop[=normal|best|all|list]   Multi-model loop (THE DEFAULT): several reviewers in"
    echo "                                  sequence, each does its own review then fact-checks the"
    echo "                                  previous ones. Name a profile or list to vary it."
    echo "                                    normal  ${DEV_LOOP_NORMAL:-bob,pro,opus}   (used when you pass nothing)"
    echo "                                    best    ${DEV_LOOP_BEST:-opus,pro,fable}"
    echo "                                    all     ${DEV_LOOP_ALL:-bob,pro,opus,flash,carbon,fable}"
    echo "                                  list: comma-separated bob|flash|pro|carbon|opus|fable"
    echo "                                  (gemini = flash, claude = opus, profiles may be"
    echo "                                  mixed in, e.g. --loop=normal,fable)"
    echo "  --loop=off                      Old single-agent review: one agent, no cross-checking"
    echo "  --agent=claude|bob|agy          Single-agent review with this agent (implies --loop=off;"
    echo "                                  default claude; flash/pro/carbon imply agy)"
    echo "  --model=opus|fable|flash|pro|carbon"
    echo "                                  Single-agent review with this model (implies --loop=off);"
    echo "                                  opus/fable for claude, flash/pro/carbon for agy (newest"
    echo "                                  Gemini Hydrogen/Neon/Carbon, highest effort)"
    echo '  --prompt "text"                 Replace agent-specific prompt (base kept); also --prompt="text"'
    echo '  --append-to-prompt "text"       Append to the prompt (reviews and follow-ups); also --append-to-prompt="text"'
    echo "  -h, --help                      Show this help"
}

_devreview_agent="claude"
_devreview_agent_set=false
_devreview_model=""
_devreview_loop=""
_devreview_custom_prompt=""
_devreview_append=""
_devreview_positional=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --agent=*) _devreview_agent="${1#--agent=}"; _devreview_agent_set=true; shift ;;
        --agent)   _devreview_agent="${2:?'--agent requires a value (claude|bob|agy)'}"; _devreview_agent_set=true; shift 2 ;;
        --model=*) _devreview_model="${1#--model=}"; shift ;;
        --model)   _devreview_model="${2:?'--model requires a value'}"; shift 2 ;;
        --loop)    _devreview_loop="normal"; shift ;;
        --loop=*)  _devreview_loop="${1#--loop=}"; [[ -n "$_devreview_loop" ]] || _devreview_loop="normal"; shift ;;
        --prompt=*) _devreview_custom_prompt="${1#--prompt=}"; shift ;;
        --prompt)  _devreview_custom_prompt="${2:?'--prompt requires a value'}"; shift 2 ;;
        --append-to-prompt=*) _devreview_append="${1#--append-to-prompt=}"; shift ;;
        --append-to-prompt) _devreview_append="${2:?'--append-to-prompt requires a value'}"; shift 2 ;;
        --help|-h) _devreview_usage; exit 0 ;;
        # An unknown option must not become the follow-up question (the agent
        # then gets "--foo=..." as its prompt — or nothing at all, since the
        # CLIs read a leading "--" as an option).
        -*) echo "dev review: unknown option '$1'" >&2; _devreview_usage >&2; exit 1 ;;
        *) _devreview_positional="$1"; shift ;;
    esac
done
for _devreview_v in "$_devreview_custom_prompt" "$_devreview_append"; do
    [[ -n "${_devreview_v//[[:space:]]/}" || -z "$_devreview_v" ]] \
        || { echo "dev review: --prompt / --append-to-prompt need a non-empty text" >&2; exit 1; }
done

# --model=flash|pro|carbon without --agent means the agy agent.
if [[ "$_devreview_agent_set" == false ]]; then
    case "$_devreview_model" in
        flash|pro|carbon) _devreview_agent="agy" ;;
    esac
fi

case "$_devreview_agent" in
    claude|bob|agy) ;;
    *) echo "Error: unknown agent '${_devreview_agent}'. Use claude, bob, or agy." >&2; exit 1 ;;
esac

# Model shortcut validation per agent (opus/claude with agy is the legacy
# "Claude through Antigravity" option).
_devreview_check_model() {
    local _agent="$1" _model="$2"
    case "$_agent" in
        claude)
            case "$_model" in
                ""|opus|fable) ;;
                *) echo "Error: --model for claude must be opus or fable (got '${_model}')" >&2; return 1 ;;
            esac
            ;;
        agy)
            case "$_model" in
                ""|flash|pro|carbon|opus|claude) ;;
                *) echo "Error: --model for agy must be flash, pro or carbon (got '${_model}')" >&2; return 1 ;;
            esac
            ;;
        bob)
            if [[ -n "$_model" ]]; then
                echo "Error: bob does not support --model (got '${_model}')" >&2
                return 1
            fi
            ;;
    esac
}

_devreview_profile() {
    case "$1" in
        normal) echo "${DEV_LOOP_NORMAL:-bob,pro,opus}" ;;
        best)   echo "${DEV_LOOP_BEST:-opus,pro,fable}" ;;
        all)    echo "${DEV_LOOP_ALL:-bob,pro,opus,flash,carbon,fable}" ;;
        *) return 1 ;;
    esac
}

# Expand a --loop spec into "agent<TAB>model" lines, in order.
_devreview_expand_loop() {
    local _spec="$1" _tok _agent _model _profile
    local IFS=','
    for _tok in $_spec; do
        [[ -z "$_tok" ]] && continue
        if _profile=$(_devreview_profile "$_tok"); then
            _devreview_expand_loop "$_profile" || return 1
            continue
        fi
        _agent="${_tok%%:*}"
        _model=""
        [[ "$_tok" == *:* ]] && _model="${_tok#*:}"
        case "$_agent" in
            bob) ;;
            agy|gemini)       _agent="agy"; _model="${_model:-flash}" ;;
            flash|pro|carbon) _model="$_agent"; _agent="agy" ;;
            claude)           _model="${_model:-opus}" ;;
            opus|fable)       _model="$_agent"; _agent="claude" ;;
            *)
                echo "Error: unknown loop entry '${_tok}' (use bob, flash, pro, carbon, opus, fable or a profile: normal, best, all)" >&2
                return 1
                ;;
        esac
        _devreview_check_model "$_agent" "$_model" || return 1
        printf '%s\t%s\n' "$_agent" "$_model"
    done
}

# Resolve the effective --loop spec. The multi-model loop is the default: nothing given
# runs the "normal" profile, --loop=off (and naming a single --agent/--model) opts into a
# one-agent review, and a follow-up question never loops. An explicit --loop value passes
# through unchanged, so the --loop-with-"--agent/--model" conflict is still caught below
# instead of being silently resolved away here.
# Usage: _devreview_resolve_loop <loop-flag> <agent-set:true|false> <model> <is-followup:true|false>
_devreview_resolve_loop() {
    local _loop="$1" _agent_set="$2" _model="$3" _followup="$4"
    if [[ "$_loop" == "off" ]]; then
        echo ""
    elif [[ -z "$_loop" && "$_followup" != "true" && "$_agent_set" != "true" && -z "$_model" ]]; then
        echo "normal"
    else
        echo "$_loop"
    fi
}

# Resolve the effective --loop before expanding it (see _devreview_resolve_loop). A
# follow-up — anything that is not empty, a URL, "." or an existing container — must not
# loop, so detect it here too (cheap and read-only) to keep failing fast on a bad --loop
# spec before any container is set up. The mode block below re-derives the follow-up case.
_devreview_is_followup=false
if [[ -n "$_devreview_positional" && ! "$_devreview_positional" =~ ^https?:// \
      && "$_devreview_positional" != "." ]] \
   && ! _dev_container_exists "$_devreview_positional"; then
    _devreview_is_followup=true
fi
_devreview_loop=$(_devreview_resolve_loop "$_devreview_loop" "$_devreview_agent_set" \
    "$_devreview_model" "$_devreview_is_followup")

_devreview_steps=()
if [[ -n "$_devreview_loop" ]]; then
    mapfile -t _devreview_steps < <(_devreview_expand_loop "$_devreview_loop") || exit 1
    if [[ ${#_devreview_steps[@]} -eq 0 ]]; then
        echo "Error: --loop='${_devreview_loop}' expands to no reviewers" >&2
        exit 1
    fi
    if [[ "$_devreview_agent_set" == true || -n "$_devreview_model" ]]; then
        echo "Error: --loop cannot be combined with --agent/--model (put the models in the loop list)" >&2
        exit 1
    fi
else
    _devreview_check_model "$_devreview_agent" "$_devreview_model" || exit 1
    _devreview_steps=("${_devreview_agent}	${_devreview_model}")
fi

_devreview_mode="review"
_devreview_name=""

# The container a setup script reports through the per-shell file (see
# _dev_remember_container): dev-issue.sh for a URL, dev-local.sh for ".".
_devreview_setup_container() {
    local _n
    _n=$(cat "/run/user/$(id -u)/dev-last-container.${_DEV_SHELL_PID:-}" 2>/dev/null) || true
    [[ -z "$_n" ]] && _n=$(cat "/run/user/$(id -u)/dev-last-container" 2>/dev/null) || true
    if [[ -z "$_n" ]]; then
        echo "Error: container setup did not produce a container name" >&2
        return 1
    fi
    echo "$_n"
}

if [[ -z "$_devreview_positional" ]]; then
    _devreview_name=$(_dev_resolve_name "")

elif [[ "$_devreview_positional" =~ ^https?:// ]]; then
    DEV_SKIP_ENTER=1 _DEV_SHELL_PID="${_DEV_SHELL_PID:-}" "${DEV_SCRIPTS_DIR}/dev-issue.sh" "$_devreview_positional"
    _devreview_name=$(_devreview_setup_container) || exit 1

elif [[ "$_devreview_positional" == "." ]]; then
    # Like `dev .`: push the current project's branch (uncommitted changes
    # included) to its container, creating it if needed, then review there.
    _devreview_tkey=$(_dev_detect_template_from_cwd 2>/dev/null) || _devreview_tkey=""
    if [[ -n "$_devreview_tkey" ]] && _dev_template_is_study "$_devreview_tkey"; then
        echo "Error: ${_devreview_tkey} is a study project — there is no code to review" >&2
        exit 1
    fi
    DEV_SKIP_ENTER=1 _DEV_SHELL_PID="${_DEV_SHELL_PID:-}" "${DEV_SCRIPTS_DIR}/dev-local.sh"
    _devreview_name=$(_devreview_setup_container) || exit 1

elif _dev_container_exists "$_devreview_positional"; then
    _devreview_name="$_devreview_positional"

else
    # Anything else is a question for the last review session in the current
    # container.
    _devreview_mode="followup"
    _devreview_name=$(_dev_resolve_name "")
fi

if ! _dev_container_exists "$_devreview_name"; then
    echo "Error: container '${_devreview_name}' does not exist" >&2
    exit 1
fi
if _dev_container_is_study "$_devreview_name"; then
    echo "Error: '${_devreview_name}' is a study container — there is no code to review" >&2
    exit 1
fi
_dev_remember_container "$_devreview_name"

if [[ "$_devreview_mode" == "followup" && -n "$_devreview_loop" ]]; then
    echo "Error: --loop cannot be used with a follow-up question (use --agent to pick whose session to continue)" >&2
    exit 1
fi
if [[ "$_devreview_mode" == "followup" && -n "$_devreview_custom_prompt" ]]; then
    echo "Error: --prompt replaces the review prompt; a follow-up has none — put everything in the question" >&2
    exit 1
fi

_dev_ensure_running "$_devreview_name"

# For `dev review <pr-url>` on a review of someone else's PR, carry that PR's
# previous review (saved when an earlier push's container was deleted) into
# .prev-reviews/ so the reviewers can build on it instead of starting from
# scratch. Only on the URL path — a plain `dev review <container>` or a follow-up
# in an existing container does not re-inject. No-op for non-PR-review containers.
if [[ "$_devreview_positional" =~ ^https?:// ]]; then
    _dev_review_inject "$_devreview_name" || true
fi

# Title the terminal tab with the PR under review for the duration of the run.
trap '_dev_reset_terminal_title' EXIT
_dev_set_terminal_title "$_devreview_name"

_devreview_auth=$(podman inspect --format '{{index .Config.Labels "dev-auth-method"}}' "$_devreview_name" 2>/dev/null) || true
[[ "$_devreview_auth" == "api-key" ]] || _devreview_auth="vertex"

# ── Model resolution ──────────────────────────────────────────────────────────

# Claude: the opus/fable aliases resolve to the latest model of the family via
# the subscription. On Vertex the alias may point at a model the project cannot
# use, so the configured Vertex model is passed explicitly instead.
_devreview_claude_model_arg() {
    local _want="$1" _m
    [[ -z "$_want" ]] && return 0
    if [[ "$_devreview_auth" == "vertex" ]]; then
        if ! _m=$(_dev_vertex_model "$_want"); then
            echo "Error: no Vertex model configured for '${_want}' (set DEV_VERTEX_$(tr '[:lower:]' '[:upper:]' <<< "$_want")_MODEL in config.local)" >&2
            return 1
        fi
    else
        _m="$_want"
    fi
    printf -- "--model '%s'" "$_m"
}

# Antigravity: flash/pro/carbon mean the newest Gemini of that tier at the
# highest effort listed. Gemini 4 dropped the Flash/Pro names: Hydrogen is the
# fast tier (flash) and Neon the flagship (pro). Neon replaced Argon, which agy
# stopped listing by December 2026 and rejects as an unknown model; pro still
# matches argon for a listing that has it. Carbon (carbon) is the slower
# deep-reasoning tier, which Google AI Pro gets in agy too, not only Ultra.
# opus/claude (legacy "Claude through Antigravity") is the newest Claude Opus.
# DEV_AGY_FLASH_MODEL / DEV_AGY_PRO_MODEL / DEV_AGY_CARBON_MODEL /
# DEV_AGY_CLAUDE_MODEL in config.local pin a model id; otherwise the newest
# matching id of `agy models` in the container is used, falling back to a
# built-in default.
_devreview_agy_models=""
_devreview_agy_model() {
    local _kind="$1" _default="" _pinned="" _re="" _found=""
    case "$_kind" in
        flash)       _pinned="${DEV_AGY_FLASH_MODEL:-}";  _re='gemini-[0-9]+(\.[0-9]+)?-(flash|hydrogen)-x?high'; _default="gemini-4-hydrogen-xhigh" ;;
        pro)         _pinned="${DEV_AGY_PRO_MODEL:-}";    _re='gemini-[0-9]+(\.[0-9]+)?-(pro|argon|neon)-x?high'; _default="gemini-4-neon-xhigh" ;;
        carbon)      _pinned="${DEV_AGY_CARBON_MODEL:-}"; _re='gemini-[0-9]+(\.[0-9]+)?-carbon-x?high';            _default="gemini-4-carbon-high" ;;
        opus|claude) _pinned="${DEV_AGY_CLAUDE_MODEL:-}"; _re='claude-opus-[0-9]+(-[0-9]+)?-x?high';              _default="claude-opus-5-5-high" ;;
        *) echo "$_kind"; return 0 ;;
    esac
    if [[ -n "$_pinned" ]]; then
        echo "$_pinned"
        return 0
    fi
    if [[ -z "$_devreview_agy_models" ]]; then
        _devreview_agy_models=$(ssh -q "$_devreview_name" "agy models 2>/dev/null" </dev/null 2>/dev/null | tr -d '\r') || true
        [[ -n "$_devreview_agy_models" ]] || _devreview_agy_models="(unavailable)"
    fi
    # First column of `agy models` is the id. Newest version wins, then the
    # highest effort (sort -V orders xhigh after high).
    _found=$(printf '%s\n' "$_devreview_agy_models" | awk '{print tolower($1)}' \
        | grep -xE "$_re" | sort -uV | tail -n1) || true
    echo "${_found:-$_default}"
}

# Antigravity signs in interactively on first use (prints a Google URL, waits
# for the code). Do that before the loop starts so nobody has to wait for an
# earlier reviewer to finish just to paste a code; later runs reuse the token.
_devreview_agy_signed_in() {
    ssh -q "$_devreview_name" \
        'ls /home/dev/.gemini/antigravity-cli/*oauth*token* >/dev/null 2>&1 || agy models >/dev/null 2>&1' </dev/null
}

_devreview_agy_ensure_auth() {
    if _devreview_agy_signed_in; then
        return 0
    fi
    echo "Antigravity CLI is not signed in yet in '${_devreview_name}' — sign in now, the review continues unattended afterwards."
    ssh -qt "$_devreview_name" "cd /workspace && agy -p 'Reply with exactly: OK'" || true
    if ! _devreview_agy_signed_in; then
        echo "Error: Antigravity CLI sign-in did not complete" >&2
        return 1
    fi
}

_devreview_needs_agy=false
for _devreview_step in "${_devreview_steps[@]}"; do
    [[ "${_devreview_step%%	*}" == "agy" ]] && _devreview_needs_agy=true
done
if [[ "$_devreview_needs_agy" == true ]]; then
    _devreview_agy_ensure_auth || exit 1
fi

# ── Prompt ────────────────────────────────────────────────────────────────────
_devreview_base=""
_devreview_base_file="${DEV_CONFIGS_DIR}/review-prompts/base.txt"
if [[ -f "$_devreview_base_file" ]]; then
    _devreview_base=$(cat "$_devreview_base_file")
fi
_devreview_loop_tpl=""
_devreview_loop_file="${DEV_CONFIGS_DIR}/review-prompts/loop.txt"
if [[ -f "$_devreview_loop_file" ]]; then
    _devreview_loop_tpl=$(cat "$_devreview_loop_file")
fi

# Human-readable label for a step, e.g. "claude (opus)" or "bob".
_devreview_step_label() {
    local _agent="$1" _model="$2"
    if [[ -n "$_model" ]]; then
        echo "${_agent} (${_model})"
    else
        echo "$_agent"
    fi
}

# Prompt for one step. Loop steps get the loop section with the list of
# reviews written so far; every step is told the exact file to write.
_devreview_build_prompt() {
    local _agent="$1" _model="$2" _step="$3" _total="$4" _review_file="$5"
    local _previous="${6:-}"
    local _agent_prompt _prompt _loop_text _loop_desc="" _self

    if [[ "$_devreview_mode" == "followup" ]]; then
        printf '%s\n' "${_devreview_positional}${_devreview_append:+

${_devreview_append}}"
        return 0
    fi

    if [[ -n "$_devreview_custom_prompt" ]]; then
        _agent_prompt="$_devreview_custom_prompt"
    elif [[ -f "${DEV_CONFIGS_DIR}/review-prompts/${_agent}.txt" ]]; then
        _agent_prompt=$(cat "${DEV_CONFIGS_DIR}/review-prompts/${_agent}.txt")
    else
        _agent_prompt="Review the code changes thoroughly."
    fi

    _prompt="${_devreview_base}

${_agent_prompt}"

    if [[ -n "$_devreview_loop" ]]; then
        local _s
        for _s in "${_devreview_steps[@]}"; do
            _loop_desc="${_loop_desc:+${_loop_desc} → }$(_devreview_step_label "${_s%%	*}" "${_s#*	}")"
        done
        _self=$(_devreview_step_label "$_agent" "$_model")
        [[ -n "$_previous" ]] || _previous="(none — you are the first reviewer in this loop, so there is nothing to verify in step 2 and no verification section is needed)"
        _loop_text="$_devreview_loop_tpl"
        _loop_text="${_loop_text//\{\{STEP\}\}/"$_step"}"
        _loop_text="${_loop_text//\{\{TOTAL\}\}/"$_total"}"
        _loop_text="${_loop_text//\{\{LOOP\}\}/"$_loop_desc"}"
        _loop_text="${_loop_text//\{\{SELF\}\}/"$_self"}"
        _loop_text="${_loop_text//\{\{PREVIOUS\}\}/"$_previous"}"
        _loop_text="${_loop_text//\{\{REVIEW_FILE\}\}/"$_review_file"}"
        _prompt="${_prompt}

${_loop_text}"
    else
        _prompt="${_prompt}

Write the complete review to ${_review_file} (this exact path replaces the path from the output-format section)."
    fi

    if [[ -n "$_devreview_append" ]]; then
        _prompt="${_prompt}

${_devreview_append}"
    fi
    printf '%s\n' "$_prompt"
}

# ── Running an agent ──────────────────────────────────────────────────────────
# _devreview_run_agent <agent> <model-shortcut> <review-file> <prompt-text>
# Runs one review, streams progress, stores the session id for follow-ups and
# makes sure the review file exists in the container (the agent is asked to
# write it; the captured output is saved there when it did not).
_devreview_run_agent() {
    local agent="$1"
    local model="$2"
    local review_file="$3"
    local prompt="$4"
    local session_file="/run/user/$(id -u)/dev-review-session-${_devreview_name}-${agent}"
    local agent_continue=""
    local model_arg=""
    local model_id=""

    if [[ "$_devreview_mode" == "followup" && -f "$session_file" ]]; then
        local session_id
        session_id=$(cat "$session_file")
        case "$agent" in
            claude) agent_continue="-r ${session_id}" ;;
            agy)    agent_continue="--conversation ${session_id}" ;;
            bob)    agent_continue="-r ${session_id}" ;;
        esac
    fi

    case "$agent" in
        claude)
            model_arg=$(_devreview_claude_model_arg "$model") || return 1
            ;;
        agy)
            if [[ -n "$model" ]]; then
                model_id=$(_devreview_agy_model "$model")
                model_arg="--model ${model_id}"
            fi
            ;;
    esac

    if [[ -n "$model" ]]; then
        echo "Running ${agent} review (model: ${model}${model_id:+ = ${model_id}}) in '${_devreview_name}'..."
    else
        echo "Running ${agent} review in '${_devreview_name}'..."
    fi

    _dev_run_agent "$_devreview_name" "$agent" "$model_arg" "$agent_continue" "$review_file" "$session_file" "$prompt" "review"
}

# ── Run ───────────────────────────────────────────────────────────────────────
_devreview_total=${#_devreview_steps[@]}
_devreview_previous=""
_devreview_results=()
_devreview_failed=0
_devreview_i=0

for _devreview_step in "${_devreview_steps[@]}"; do
    _devreview_i=$(( _devreview_i + 1 ))
    _devreview_s_agent="${_devreview_step%%	*}"
    _devreview_s_model="${_devreview_step#*	}"
    _devreview_s_label=$(_devreview_step_label "$_devreview_s_agent" "$_devreview_s_model")
    _devreview_s_file="/workspace/.reviews/${_devreview_s_agent}/$(date +%Y%m%d-%H%M%S)${_devreview_s_model:+-${_devreview_s_model}}.md"

    if [[ "$_devreview_s_agent" == "claude" && "$_devreview_auth" == "vertex" && -n "$_devreview_s_model" ]] \
        && ! _dev_vertex_model "$_devreview_s_model" >/dev/null; then
        echo "Skipping ${_devreview_s_label}: no Vertex model configured for '${_devreview_s_model}' (set DEV_VERTEX_$(tr '[:lower:]' '[:upper:]' <<< "$_devreview_s_model")_MODEL in config.local, or use --auth-method=api-key)" >&2
        _devreview_results+=("${_devreview_s_label}	skipped	")
        continue
    fi

    if (( _devreview_total > 1 )); then
        echo ""
        echo "═══ Loop step ${_devreview_i}/${_devreview_total}: ${_devreview_s_label} ═══"
    fi

    _devreview_prompt=$(_devreview_build_prompt "$_devreview_s_agent" "$_devreview_s_model" \
        "$_devreview_i" "$_devreview_total" "$_devreview_s_file" "$_devreview_previous")

    if _devreview_run_agent "$_devreview_s_agent" "$_devreview_s_model" "$_devreview_s_file" "$_devreview_prompt"; then
        _devreview_results+=("${_devreview_s_label}	ok	${_devreview_s_file}")
        _devreview_previous="${_devreview_previous:+${_devreview_previous}
}- ${_devreview_s_label}: ${_devreview_s_file}"
    else
        echo "WARNING: ${_devreview_s_label} review failed" >&2
        _devreview_failed=$(( _devreview_failed + 1 ))
        _devreview_results+=("${_devreview_s_label}	FAILED	")
    fi
done

if (( _devreview_total > 1 )); then
    echo ""
    echo "════════════════════ LOOP SUMMARY ════════════════════"
    _devreview_i=0
    for _devreview_r in "${_devreview_results[@]}"; do
        _devreview_i=$(( _devreview_i + 1 ))
        IFS='	' read -r _devreview_r_label _devreview_r_status _devreview_r_file <<< "$_devreview_r"
        printf '  %d. %-16s %-8s %s\n' "$_devreview_i" "$_devreview_r_label" "$_devreview_r_status" "$_devreview_r_file"
    done
fi

# Copy the review out to the host while the container is still up, so a later
# `dev delete` can save it to the review store without restarting the (by then
# exited) container. No-op for non-PR-review containers.
_dev_review_stash_capture "$_devreview_name" || true
_dev_stop_if_was_stopped "$_devreview_name"

(( _devreview_failed == 0 ))

#!/bin/bash
# Runs INSIDE a dev container (scp'd in by _dev_agentstate_view_capture). Prints a
# short, deterministic "what was left to do" to stdout: the agents whose state is
# kept and the newest Claude to-do list. No agent and no network — just the
# container reading its own files.
set -u

printf '# What was left to do\n\n'
printf 'Container: %s\n' "$(hostname)"
printf 'Captured: %s UTC\n\n' "$(date -u '+%Y-%m-%d %H:%M')"

printf '## Saved agent state\n'
for _d in .claude .pi/agent .gemini .bob; do
    [ -d "${HOME}/${_d}" ] && printf -- '- %s (%s)\n' "$_d" "$(du -sh "${HOME}/${_d}" 2>/dev/null | cut -f1)"
done

# The newest Claude to-do list, if any, as a checklist.
_todo="$(ls -t "${HOME}"/.claude/todos/*.json 2>/dev/null | head -1)"
if [ -n "$_todo" ] && command -v jq >/dev/null 2>&1; then
    _n="$(jq 'length' "$_todo" 2>/dev/null || echo 0)"
    if [ "${_n:-0}" -gt 0 ] 2>/dev/null; then
        printf '\n## Claude to-dos (newest session)\n'
        jq -r '.[] | "- [" + (if .status == "completed" then "x" elif .status == "in_progress" then "~" else " " end) + "] " + (.content // .task // "")' \
            "$_todo" 2>/dev/null
    fi
fi

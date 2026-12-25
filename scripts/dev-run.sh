#!/bin/bash
set -euo pipefail
source "$(dirname "$(readlink -f "$0")")/dev-common.sh"

# What a --then step may run: the subcommands that work on one container.
readonly -a _DEVRUN_THEN=(enter cp cpout see show merge squash review follow recreate delete)

_devrun_usage() {
    echo "Usage: dev run [--name <container>] <script> [script-args...] [--then <subcommand> [args...]]..."
    echo ""
    echo "Runs a script of yours in a dev container, then dev subcommands for that container."
    echo "The script is copied to /tmp/workspace/ there (like dev cp) and runs as the dev user"
    echo "in /workspace, from a login shell: by its #! line, or by bash when it has none."
    echo ""
    echo "  --name <container>   The container to run in. Default: the script's file name without"
    echo "                       its extension. It is created when it does not exist (like dev new)"
    echo "                       and started when it is stopped."
    echo "  --then <subcommand> [args...]"
    echo "                       Once the script succeeded, run this dev subcommand for the container."
    echo "                       Repeat it for more steps: they run in order, until one fails."
    echo "                       Subcommands: ${_DEVRUN_THEN[*]}"
    echo ""
    echo "Arguments up to the first --then go to the script. In a terminal the script gets one too,"
    echo "otherwise it gets no input. A container this command started is stopped again at the end."
    echo "The exit status is that of the script or of the step that failed."
    echo ""
    echo "  dev run ~/bin/experimental-tools.sh --then enter"
    echo "  dev run test.sh 'arg-1' --then cpout /tmp/example --then delete"
}

_devrun_name=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --name=*) _devrun_name="${1#--name=}"; shift ;;
        --name)   _devrun_name="${2:?'--name requires a container name'}"; shift 2 ;;
        --help|-h) _devrun_usage; exit 0 ;;
        --then)   break ;;
        -*) echo "dev run: unknown option '$1'" >&2; _devrun_usage >&2; exit 1 ;;
        *) break ;;
    esac
done

if [[ $# -eq 0 || "$1" == "--then" ]]; then
    echo "dev run: no script given" >&2
    _devrun_usage >&2
    exit 1
fi
_devrun_script="$1"
shift
_devrun_args=()
while [[ $# -gt 0 && "$1" != "--then" ]]; do
    _devrun_args+=("$1")
    shift
done
# The rest: "--then <subcommand> [args...]", repeated.
_devrun_steps=("$@")

# Call <function> <subcommand> [args...] for each --then step in order, until
# one fails.
_devrun_each_step() {
    local _fn="$1" _step
    shift
    while [[ $# -gt 0 ]]; do
        shift
        _step=()
        while [[ $# -gt 0 && "$1" != "--then" ]]; do
            _step+=("$1")
            shift
        done
        "$_fn" "${_step[@]+"${_step[@]}"}" || return $?
    done
}

_devrun_check_step() {
    local _s
    for _s in "${_DEVRUN_THEN[@]}"; do
        [[ "${1:-}" == "$_s" ]] && return 0
    done
    if [[ $# -eq 0 ]]; then
        echo "dev run: --then needs a dev subcommand (one of: ${_DEVRUN_THEN[*]})" >&2
    else
        echo "dev run: '$1' cannot follow --then (allowed: ${_DEVRUN_THEN[*]})" >&2
    fi
    return 1
}

# Everything is checked before a container is created or started.
_devrun_each_step _devrun_check_step "${_devrun_steps[@]+"${_devrun_steps[@]}"}" || exit 1

if [[ ! -f "$_devrun_script" || ! -r "$_devrun_script" ]]; then
    echo "dev run: '${_devrun_script}' is not a readable file" >&2
    exit 1
fi
# Absolute: scp reads a relative path with a colon in it as host:path.
_devrun_script="$(cd "$(dirname -- "$_devrun_script")" && pwd)/$(basename -- "$_devrun_script")"
readonly _devrun_script
readonly _devrun_base="${_devrun_script##*/}"

if [[ -z "$_devrun_name" ]]; then
    # The file name without its extension; what a container name cannot hold
    # becomes "-" ("my job.sh" -> my-job).
    _devrun_name=$(printf '%s' "${_devrun_base%.*}" | LC_ALL=C tr -cs 'a-zA-Z0-9._-' '-')
    while [[ "$_devrun_name" == [._-]* ]]; do _devrun_name="${_devrun_name:1}"; done
    while [[ "$_devrun_name" == *[._-] ]]; do _devrun_name="${_devrun_name%?}"; done
    if [[ -z "$_devrun_name" ]]; then
        echo "dev run: cannot name a container after '${_devrun_base}' — pass --name <container>" >&2
        exit 1
    fi
fi
readonly _devrun_name

if _dev_container_exists "$_devrun_name"; then
    _dev_remember_container "$_devrun_name"
else
    _dev_lock_shared
    _dev_create_container "$_devrun_name" ""
    _dev_lock_release
fi

if ! _dev_container_running "$_devrun_name"; then
    echo "Starting container '${_devrun_name}'..."
fi
_dev_ensure_running "$_devrun_name"

# However this ends, the container is left as it was found: stopped again when
# this command started it, unless a step deleted it.
_devrun_cleanup() {
    _dev_reset_terminal_title
    _dev_container_exists "$_devrun_name" || return 0
    _dev_stop_if_was_stopped "$_devrun_name" || true
}
trap _devrun_cleanup EXIT
_dev_set_terminal_title "$_devrun_name"

_dev_ssh_cmd "$_devrun_name" "mkdir -p /tmp/workspace" </dev/null
scp -q "$_devrun_script" "${_devrun_name}:/tmp/workspace/"

# From a login shell, for the environment an interactive session has (PATH with
# ~/.local/bin, SDKMAN, the proxy settings). $0 and $@ are for that shell.
# shellcheck disable=SC2016
if [[ "$(head -c 2 -- "$_devrun_script" | tr -d '\0')" == '#!' ]]; then
    _devrun_exec='chmod u+x "$0" && exec "$0" "$@"'
else
    _devrun_exec='exec bash "$0" "$@"'
fi

_devrun_cmd="cd /workspace 2>/dev/null; exec bash -lc '${_devrun_exec}' $(printf '%q ' "/tmp/workspace/${_devrun_base}" "${_devrun_args[@]+"${_devrun_args[@]}"}")"

# With a terminal on both sides the script gets one too (progress bars, and
# ctrl-c reaches the script). Otherwise it gets no input.
echo "Running ${_devrun_base} in '${_devrun_name}'..."
_devrun_rc=0
if [[ -t 0 && -t 1 ]]; then
    ssh -qt "$_devrun_name" "$_devrun_cmd" || _devrun_rc=$?
else
    ssh -q "$_devrun_name" "$_devrun_cmd" </dev/null || _devrun_rc=$?
fi
if (( _devrun_rc != 0 )); then
    echo "dev run: ${_devrun_base} failed in '${_devrun_name}' (exit status ${_devrun_rc})" >&2
    (( ${#_devrun_steps[@]} == 0 )) || echo "dev run: the --then steps were not run" >&2
    exit "$_devrun_rc"
fi

# A step works on this command's container unless it names another one.
_devrun_run_step() {
    local _cmd="$1"
    shift
    echo "Running dev ${_cmd}${*:+ $*}..."
    case "$_cmd" in
        squash) DEV_LAST_CONTAINER="$_devrun_name" "${DEV_SCRIPTS_DIR}/dev-merge.sh" --squash "$@" ;;
        *)      DEV_LAST_CONTAINER="$_devrun_name" "${DEV_SCRIPTS_DIR}/dev-${_cmd}.sh" "$@" ;;
    esac
}
_devrun_each_step _devrun_run_step "${_devrun_steps[@]+"${_devrun_steps[@]}"}" || exit $?

# The `dev` command. Sourced by the dev() function from dev-shell-init.sh so
# that DEV_LAST_CONTAINER (the remembered current container) lives in the
# calling shell. Not meant to be executed directly.
#
# Global options (anywhere on the command line, never seen by subcommands):
#   --auth-method=vertex|api-key   Claude Code auth for containers created by
#                                  this command (default: DEV_AUTH_METHOD from
#                                  config.local, else api-key)
#   --pi, --pi=on|off              Whether containers created by this command
#                                  may use pi with the Anthropic API key
#                                  (default: DEV_PI from config.local, else off)

_dev_usage() {
    echo "Usage: dev {new|enter|recreate|delete|see|show|merge|squash|cp|cpout|run|use|list|pull|sync|install|review|follow|news|state|.|<url>}"
    echo ""
    echo "  new <name>     Create and enter a new dev container"
    echo "  enter [name]   Enter an existing container (starts it if stopped)"
    echo "  recreate [name] Fresh container, preserves workspace and Claude session"
    echo "  delete [name]  Remove container (saves workspace to dev-auto/<name>/main first; --dont-sync to skip)"
    echo "  see [-r [N]] [--no-integrity] [name]  Fetch the container's workspace to the host and check out"
    echo "                 dev-auto/<name>/main; -r: then git reset --soft HEAD~N (default 1). Refuses a branch"
    echo "                 that lost commits dev show gave it, unless --no-integrity"
    echo "                 (study container: fetch the files the agents made for review)"
    echo "  show [name]    Push the host's current branch into the container (dev-auto/*, in-review/*),"
    echo "                 consecutive commits of yours titled ok squashed into one first"
    echo "  merge [-m msg] [-p] [name]  New commit by you on in-review/<feature> from the last dev see"
    echo "                 (study container: merge [path...] copies its files into your directory)"
    echo "  squash [-p] [name]  Fold the last dev see into the HEAD commit of in-review/<feature>"
    echo "                 (merge/squash -p: then force-push in-review/<feature> to your fork)"
    echo "  backport <pr-url> [-b <X.Y>]  Backport a merged PR to a maintenance branch"
    echo "  pr resolve <pr-url|number|.> [--context ...]  Resolve a PR's merge conflicts with an agent"
    echo "  pr push [--keep] [name]  Rebuild the resolved branch as you, force-push to your PR, delete the container"
    echo "  pr open [name]  Open the backport PR from a backport container"
    echo "  pr list        List the open PRs you authored for the current project"
    echo "  cp [--to <dir>] <path>  Copy files/dirs into container (default: /tmp/workspace)"
    echo "  cpout [--to <dir>] <path> Copy files/dirs from container (default: cwd)"
    echo "  run [--name <name>] <script> [args] [--then <subcommand> [args]]...  Run a script of yours in a"
    echo "                 container (named after the script, created if missing), then dev subcommands"
    echo "                 for it, e.g. --then cpout <path> --then delete (see dev run --help)"
    echo "  use <name>     Set current container without entering"
    echo "  list           List all dev containers"
    echo "  pull           Pull newer images and fetch project sources"
    echo "  sync           Pull images/sources + prune dead branches (host and automation fork)"
    echo "  install        Install prerequisites and configure"
    echo "  news [sub]     Daily Keycloak/Quarkus digest (open|pull|status|setup; default open)"
    echo "  state [sub]    Stored agent sessions (list|show|restore) — recover what was left to do"
    echo "  .              Create/enter container from current git project or study directory"
    echo "  . --loop[=profile]  Push the project into its container and run a review loop there"
    echo "  review [opts] [url|.|container-name|\"follow-up\"]  Headless agent review (multi-model loop by default)"
    echo "                 (--loop=off for a single agent; --loop[=normal|best|all|list], --agent=claude|bob|agy, --model=opus|fable|flash|pro|carbon)"
    echo "  follow [name]  Live-view the container's review document in this terminal"
    echo "                 (--mirror-only: keep a host .md fresh for your IDE instead)"
    echo "  <number>       Create/enter container for an issue of the current project"
    echo "  <github-url>   Create/enter container for a GitHub issue/PR"
    echo "  <github-url> --loop[=profile]  Set up the container and run a multi-model review loop"
    echo ""
    echo "  --auth-method=vertex|api-key  Claude Code auth for newly created containers"
    echo "                 (default: DEV_AUTH_METHOD from config.local, else api-key)"
    echo "  --pi, --pi=on|off  Newly created containers may use pi with the Anthropic API key"
    echo "                 kept on the host (default: DEV_PI from config.local, else off)"
    echo ""
    echo "The container a command works with is remembered. After 'dev new foo' or 'dev enter foo',"
    echo "'dev see', 'dev review', 'dev cp' ... apply to foo in that terminal and in every Ghostty split,"
    echo "tab or window you then open from it. Any other new terminal falls back to the container used"
    echo "last in any terminal. 'dev use bar' switches; 'dev delete foo' clears it."
}

# Run a subcommand script. _DEV_SHELL_PID lets the script report the container
# it worked with (see _dev_remember_container in dev-common.sh); the remembered
# container is passed through the environment so scripts can resolve "no name".
_dev_sub() {
    local _dev_script="$1"
    shift
    _DEV_SHELL_PID=$$ DEV_LAST_CONTAINER="${DEV_LAST_CONTAINER:-}" "${_dev_dir}/${_dev_script}" "$@"
}

# Succeeds when the arguments contain a dev review option: `dev <url>` and
# `dev .` then run a headless review instead of entering the container.
_dev_has_review_opts() {
    local _dev_a
    for _dev_a in "$@"; do
        case "$_dev_a" in
            --loop|--loop=*|--agent|--agent=*|--model|--model=*|--prompt|--prompt=*|--append-to-prompt|--append-to-prompt=*)
                return 0 ;;
        esac
    done
    return 1
}

_dev_dispatch() {
    local _dev_cmd="$1"
    shift
    case "$_dev_cmd" in
        new|enter|recreate|delete|see|show|merge|cp|cpout|run|review|follow|backport|pr)
            _dev_sub "dev-${_dev_cmd}.sh" "$@"
            ;;
        squash)
            _dev_sub dev-merge.sh --squash "$@"
            ;;
        use)
            if [[ -z "${1:-}" ]]; then
                echo "Usage: dev use <name>" >&2
                return 1
            fi
            if ! podman container exists "$1" 2>/dev/null; then
                echo "dev: container '$1' does not exist" >&2
                return 1
            fi
            DEV_LAST_CONTAINER="$1"
            echo "Using: ${DEV_LAST_CONTAINER}"
            ;;
        list|pull|sync|install)
            "${_dev_dir}/dev-${_dev_cmd}.sh"
            ;;
        news)
            "${_dev_dir}/dev-news.sh" "$@"
            ;;
        state)
            "${_dev_dir}/dev-state.sh" "$@"
            ;;
        .)
            # `dev .` creates/enters the project's container. With review
            # options it runs a headless review there instead (same as
            # `dev review . ...`).
            if _dev_has_review_opts "$@"; then
                _dev_sub dev-review.sh "$@" "."
            elif (( $# > 0 )); then
                echo "dev: unexpected arguments after '.': $* (use --loop to run a review)" >&2
                return 1
            else
                _dev_sub dev-local.sh
            fi
            ;;
        http://*|https://*)
            # `dev <url>` creates/enters the container. With review options it
            # runs a headless review there instead (same as `dev review <url> ...`).
            if _dev_has_review_opts "$@"; then
                _dev_sub dev-review.sh "$@" "$_dev_cmd"
            elif (( $# > 0 )); then
                echo "dev: unexpected arguments after <url>: $* (use --loop to run a review)" >&2
                return 1
            else
                _dev_sub dev-issue.sh "$_dev_cmd"
            fi
            ;;
        help|--help|-h)
            _dev_usage
            ;;
        [0-9]*)
            if [[ "$_dev_cmd" =~ ^[0-9]+$ ]]; then
                _dev_sub dev-issue.sh "$_dev_cmd"
            else
                echo "dev: unknown command '${_dev_cmd}'" >&2
                _dev_usage >&2
                return 1
            fi
            ;;
        *)
            echo "dev: unknown command '${_dev_cmd}'" >&2
            _dev_usage >&2
            return 1
            ;;
    esac
}

_dev_main() {
    local _dev_dir _dev_cmd _dev_rest=() _dev_a _dev_state _dev_rc _dev_new _dev_auth_actual _dev_pi_actual
    _dev_dir="$(dirname "${BASH_SOURCE[0]}")"

    # The overrides live in the calling shell (this file is sourced): every
    # return path unsets them.
    unset DEV_AUTH_METHOD_OVERRIDE DEV_PI_OVERRIDE
    for _dev_a in "$@"; do
        case "$_dev_a" in
            --auth-method=*) DEV_AUTH_METHOD_OVERRIDE="${_dev_a#--auth-method=}" ;;
            --pi) DEV_PI_OVERRIDE=on ;;
            --pi=*) DEV_PI_OVERRIDE="${_dev_a#--pi=}" ;;
            *) _dev_rest+=("$_dev_a") ;;
        esac
    done
    _dev_cmd="${_dev_rest[0]:-help}"
    _dev_rest=("${_dev_rest[@]:1}")
    if [[ -n "${DEV_AUTH_METHOD_OVERRIDE:-}" ]]; then
        case "$DEV_AUTH_METHOD_OVERRIDE" in
            vertex|api-key) export DEV_AUTH_METHOD_OVERRIDE ;;
            *)
                echo "dev: unknown --auth-method '${DEV_AUTH_METHOD_OVERRIDE}' (use: vertex, api-key)" >&2
                unset DEV_AUTH_METHOD_OVERRIDE DEV_PI_OVERRIDE
                return 1
                ;;
        esac
    fi
    if [[ -n "${DEV_PI_OVERRIDE:-}" ]]; then
        case "$DEV_PI_OVERRIDE" in
            on|off) export DEV_PI_OVERRIDE ;;
            *)
                echo "dev: unknown --pi value '${DEV_PI_OVERRIDE}' (use: --pi, --pi=on, --pi=off)" >&2
                unset DEV_AUTH_METHOD_OVERRIDE DEV_PI_OVERRIDE
                return 1
                ;;
        esac
    fi

    # Forget a remembered container that no longer exists (deleted elsewhere).
    if [[ -n "${DEV_LAST_CONTAINER:-}" ]] && ! podman container exists "$DEV_LAST_CONTAINER" 2>/dev/null; then
        unset DEV_LAST_CONTAINER
    fi

    # Subcommands report the container they actually worked with through this
    # per-shell file (names resolved from cwd, created from a URL, ...). Only a
    # successful report changes the remembered container, so a failed or
    # aborted command never clears it.
    _dev_state="/run/user/$(id -u)/dev-last-container.$$"
    rm -f "$_dev_state"

    _dev_dispatch "$_dev_cmd" "${_dev_rest[@]+"${_dev_rest[@]}"}"
    _dev_rc=$?

    if [[ -s "$_dev_state" ]]; then
        _dev_new=$(<"$_dev_state")
        if [[ -n "$_dev_new" ]] && podman container exists "$_dev_new" 2>/dev/null; then
            DEV_LAST_CONTAINER="$_dev_new"
        fi
    fi
    rm -f "$_dev_state"
    if [[ -n "${DEV_LAST_CONTAINER:-}" ]] && ! podman container exists "$DEV_LAST_CONTAINER" 2>/dev/null; then
        unset DEV_LAST_CONTAINER
    fi

    # --auth-method only takes effect when a container is created; warn if an
    # existing container was reused with a different method.
    if [[ -n "${DEV_AUTH_METHOD_OVERRIDE:-}" && -n "${DEV_LAST_CONTAINER:-}" ]] \
        && podman container exists "$DEV_LAST_CONTAINER" 2>/dev/null; then
        _dev_auth_actual=$(podman inspect --format '{{index .Config.Labels "dev-auth-method"}}' "$DEV_LAST_CONTAINER" 2>/dev/null) || true
        [[ -z "$_dev_auth_actual" || "$_dev_auth_actual" == "<no value>" ]] && _dev_auth_actual="vertex"
        if [[ "$_dev_auth_actual" != "$DEV_AUTH_METHOD_OVERRIDE" ]]; then
            echo "WARNING: '${DEV_LAST_CONTAINER}' uses --auth-method=${_dev_auth_actual} (set when it was created)." >&2
            echo "         To switch: dev recreate --auth-method=${DEV_AUTH_METHOD_OVERRIDE} ${DEV_LAST_CONTAINER}" >&2
        fi
    fi
    # Same for --pi.
    if [[ -n "${DEV_PI_OVERRIDE:-}" && -n "${DEV_LAST_CONTAINER:-}" ]] \
        && podman container exists "$DEV_LAST_CONTAINER" 2>/dev/null; then
        _dev_pi_actual=$(podman inspect --format '{{index .Config.Labels "dev-pi"}}' "$DEV_LAST_CONTAINER" 2>/dev/null) || true
        [[ "$_dev_pi_actual" == "on" ]] || _dev_pi_actual="off"
        if [[ "$_dev_pi_actual" != "$DEV_PI_OVERRIDE" ]]; then
            echo "WARNING: '${DEV_LAST_CONTAINER}' uses --pi=${_dev_pi_actual} (set when it was created)." >&2
            echo "         To switch: dev recreate --pi=${DEV_PI_OVERRIDE} ${DEV_LAST_CONTAINER}" >&2
        fi
    fi
    unset DEV_AUTH_METHOD_OVERRIDE DEV_PI_OVERRIDE
    return "$_dev_rc"
}

_dev_main "$@"
_dev_main_rc=$?
unset -f _dev_main _dev_dispatch _dev_sub _dev_usage _dev_has_review_opts
eval "unset _dev_main_rc; return ${_dev_main_rc} 2>/dev/null || exit ${_dev_main_rc}"

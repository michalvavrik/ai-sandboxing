#!/bin/bash
# dev follow [--mirror-only] [name] — live-view a container's review document.
#
# The review file lives inside the krun micro-VM (/workspace/.reviews/<agent>/*.md),
# where podman cp/exec are unreliable, so the content is streamed over SSH: a tiny
# in-container loop emits the newest review file — length-framed, only when it changes
# — and the host writes it atomically to a mirror file under the cache dir. By default
# a curses viewer renders that mirror and re-reads it on change, keeping you on the
# finding you are reading; --mirror-only just keeps the file fresh (open it in an IDE
# on another screen). The functions are defined before the run section, which is
# guarded by BASH_SOURCE==$0 so tests can source this file without running it.
set -euo pipefail

# Turn the length-framed stdin stream ("FILE <bytecount> <path>\n" + <bytecount> bytes)
# into an atomically-updated mirror file: a reader never sees a half-written review.
_devfollow_consume_stream() {
    local _mirror="$1"
    local _tag _n _path _tmp
    while read -r _tag _n _path; do
        [[ "$_tag" == "FILE" && "$_n" =~ ^[0-9]+$ ]] || continue
        _tmp="${_mirror}.tmp.$$"
        if head -c "$_n" > "$_tmp"; then
            mv -f "$_tmp" "$_mirror"
            [[ -n "$_path" ]] && printf '%s\n' "$_path" > "${_mirror}.src"
        else
            rm -f "$_tmp"
        fi
    done
}

# The loop that runs inside the container. It snapshots the newest review file with
# cp before measuring and sending it, so a concurrent agent write can never desync
# the byte count from the bytes. Framing is by byte length (wc -c) to survive the
# multibyte box-drawing characters the review cards use.
_devfollow_remote_script() {
    cat <<'REMOTE'
prev=""
tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT
while :; do
  f=$(find /workspace/.reviews -name '*.md' -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -1)
  if [ "$f" != "$prev" ]; then
    prev="$f"
    p=${f#* }
    if [ -n "$p" ] && [ -f "$p" ]; then
      if cp -f "$p" "$tmp" 2>/dev/null; then
        n=$(wc -c < "$tmp")
        printf 'FILE %s %s\n' "$n" "$p"
        cat "$tmp"
      fi
    fi
  fi
  sleep 1
done
REMOTE
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/dev-common.sh"

    _devfollow_mirror_only=false
    _devfollow_name=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --mirror-only) _devfollow_mirror_only=true; shift ;;
            -h|--help)
                echo "Usage: dev follow [--mirror-only] [container-name]"
                echo ""
                echo "Live-view the container's review document; it updates as agents rewrite it."
                echo "Run it in a second terminal split while you discuss a review in the first."
                echo ""
                echo "  --mirror-only  Keep the host mirror file fresh and print its path (open it"
                echo "                 in your IDE, whose preview auto-reloads); no terminal viewer."
                echo ""
                echo "Long lines wrap to the window; each link shows as a short label with a"
                echo "handle like [3] — press o then the number to open it in your browser."
                echo ""
                echo "Viewer keys: j/k or ↑/↓ scroll, space/b page, n/p jump between findings,"
                echo "             o open a link, g/G top/bottom, / search, q quit."
                exit 0 ;;
            -*) echo "dev follow: unknown option '$1'" >&2; exit 1 ;;
            *) _devfollow_name="$1"; shift ;;
        esac
    done

    _devfollow_name=$(_dev_resolve_name "$_devfollow_name")
    if ! _dev_container_exists "$_devfollow_name"; then
        echo "Error: container '${_devfollow_name}' does not exist" >&2
        exit 1
    fi
    _dev_remember_container "$_devfollow_name"
    _dev_ensure_running "$_devfollow_name"

    _devfollow_dir="${XDG_CACHE_HOME:-${HOME}/.cache}/dev-sandbox-review"
    mkdir -p "$_devfollow_dir"
    _devfollow_mirror="${_devfollow_dir}/${_devfollow_name}.md"
    printf '%s\n' "(waiting for a review in '${_devfollow_name}' — run 'dev review' in another pane)" \
        > "$_devfollow_mirror"

    _devfollow_remote=$(_devfollow_remote_script)

    # Background: keep the mirror in sync, reconnecting if the container restarts.
    (
        while :; do
            ssh -q "$_devfollow_name" "$_devfollow_remote" </dev/null 2>/dev/null \
                | _devfollow_consume_stream "$_devfollow_mirror" || true
            sleep 2
        done
    ) &
    _devfollow_loop_pid=$!

    _devfollow_cleanup() {
        _dev_reset_terminal_title
        kill "$_devfollow_loop_pid" 2>/dev/null || true
        pkill -P "$_devfollow_loop_pid" 2>/dev/null || true
        _dev_stop_if_was_stopped "$_devfollow_name" 2>/dev/null || true
    }
    trap _devfollow_cleanup EXIT INT TERM

    # Title the tab, and label the viewer's status bar, with the PR being followed.
    _dev_set_terminal_title "$_devfollow_name"
    _devfollow_label=$(_dev_build_title "$_devfollow_name" "$(_dev_container_subject "$_devfollow_name")")

    if [[ "$_devfollow_mirror_only" == true ]]; then
        echo "Mirroring '${_devfollow_name}' review → ${_devfollow_mirror}"
        echo "Open that file in your IDE (its Markdown preview auto-reloads). Ctrl-C to stop."
        wait "$_devfollow_loop_pid"
    else
        python3 "${DEV_SCRIPTS_DIR}/dev_review_view.py" "$_devfollow_mirror" "$_devfollow_label" || true
    fi
fi

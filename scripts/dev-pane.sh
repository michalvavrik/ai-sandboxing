# Passes a terminal's current container on to the panes opened from it. Sourced by
# dev-shell-init.sh and dev-common.sh.
#
# All a new Ghostty split, tab or window learns about the terminal it was opened from is
# the directory that terminal last reported (OSC 7). A terminal with a current container
# therefore reports a symlink to its directory, named <shell pid>.<container>. The shell
# of the new pane takes the container from that name and goes to the real directory (see
# dev-shell-init.sh). The pid keeps terminals in the same directory apart.
_DEV_PANES_DIR="${DEV_RUN_DIR:-/run/user/${UID}}/dev-panes"

# Report the current directory and <container> for the terminal of shell <pid>. Fails
# when it reported nothing.
_dev_pane_report() {
    local _dev_link="${_DEV_PANES_DIR}/$1.$2" _dev_old _dev_pid
    [[ "${TERM_PROGRAM:-}" == "ghostty" && "$2" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]] || return 1
    if [[ ! "$_dev_link" -ef . ]]; then
        { mkdir -p "$_DEV_PANES_DIR" && ln -sfn "$PWD" "$_dev_link"; } 2>/dev/null || return 1
        # Only links of closed terminals go. Ghostty opens a pane in its default
        # directory when the reported one is missing.
        for _dev_old in "$_DEV_PANES_DIR"/*; do
            _dev_pid="${_dev_old##*/}"
            [[ -d "/proc/${_dev_pid%%.*}" ]] || rm -f "$_dev_old"
        done
    fi
    printf '\033]7;file://localhost%s\a' "$_dev_link"
}

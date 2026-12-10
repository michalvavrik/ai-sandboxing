#!/bin/bash
# Helpers sourced by entrypoint.sh (baked to /opt/dev/entrypoint-lib.sh). A pure
# library: it only defines defaults and functions, so it is always safe to source
# — including from the test suite, which drives _dev_net_try directly.

# How long a first-run network call (gh metadata, an incremental git fetch) may
# run before it is given up on. Generous for a healthy call, bounded enough to
# fail fast on a dead network so a stalled call can never wedge the boot before
# sshd starts. A fresh clone over a slow link needs much longer, hence its own
# larger cap.
: "${DEV_FIRST_RUN_NET_TIMEOUT:=30}"
: "${DEV_FIRST_RUN_CLONE_TIMEOUT:=600}"

# Run a best-effort network command under a timeout and never fail the caller.
# A failure or timeout is swallowed (return 0) so that under `set -e` a stalled
# step can neither abort first-run setup nor keep sshd from starting; a timeout
# is reported so it is visible when the caller does not discard stderr. The
# command's stdout is passed through for use in a command substitution.
# Calls whose success the caller must act on (an `if`/`||` checkout, a bare
# `git clone`) use a plain `timeout` instead, so the real exit status survives.
_dev_net_try() {
    local _rc=0
    timeout -k 1 "${DEV_FIRST_RUN_NET_TIMEOUT}" "$@" || _rc=$?
    if (( _rc == 124 || _rc == 137 )); then
        echo "WARNING: network step timed out after ${DEV_FIRST_RUN_NET_TIMEOUT}s: $*" >&2
    fi
    return 0
}

#!/bin/bash
set -euo pipefail

ulimit -Hn 393216 2>/dev/null || ulimit -Hn "$(ulimit -HH)" 2>/dev/null || true
ulimit -Sn 196608 2>/dev/null || ulimit -Sn "$(ulimit -Hn)" 2>/dev/null || true

MAX_HARD=$(ulimit -Hn)
MAX_SOFT=$(ulimit -Sn)

# If ulimit returns 'unlimited', fall back to a safe integer cap (e.g. 1048576)
[[ "$MAX_HARD" == "unlimited" ]] && MAX_HARD=1048576
[[ "$MAX_SOFT" == "unlimited" ]] && MAX_SOFT=524288

echo "* soft nofile ${MAX_SOFT}" > /etc/security/limits.d/90-nofile.conf
echo "* hard nofile ${MAX_HARD}" >> /etc/security/limits.d/90-nofile.conf

# ── Git identity (from host config.local, passed as env vars) ──────────────
printf '[user]\n\temail = %s\n\tname = %s\n[gc]\n\tauto = 0\n' \
    "${DEV_AUTOMATION_EMAIL:-dev@sandbox.local}" \
    "${DEV_AUTOMATION_NAME:-Dev Automation}" \
    > /etc/gitconfig

# ── Guest egress firewall (nft — kernel has NF_TABLES but not XTABLES) ───────
# FAIL CLOSED. The firewall only actually filters when passt gives the guest a
# real interface with a default route; under TSI (no passt) egress bypasses
# netfilter, so a "successful" ruleset would be false confidence. We therefore
# refuse to start unless passt networking is up AND the ruleset applies — never
# run the agent believing it is confined when it is not.
HOST_IP=$(getent hosts host.internal | awk '{print $1}')
HOST_IP="${HOST_IP:-$(getent hosts host.containers.internal | awk '{print $1}')}"
PROXY_PORT="${PROXY_PORT:-9222}"

# Wait briefly for passt's DHCP-provided default route, so a healthy container is
# not refused for a transient "not up yet" (TSI never gets one; it waits out).
for _ in $(seq 1 20); do
    [[ -n "$(ip route show default 2>/dev/null)" ]] && break
    sleep 0.5
done

if [[ -z "$HOST_IP" ]] || [[ -z "$(ip route show default 2>/dev/null)" ]] || ! nft list ruleset &>/dev/null; then
    echo "FATAL: guest egress firewall cannot be established — no passt default route, nft, or host IP." >&2
    echo "       Refusing to start an unconfined container (needs krun.use_passt=1 + working passt)." >&2
    exit 1
fi

# Apply the whole ruleset atomically (default-drop + allows in one transaction,
# so there is never an open window), and refuse to start if it does not apply.
if ! nft -f - <<NFT
table inet filter {
	chain output {
		type filter hook output priority 0; policy drop;
		oifname "lo" accept
		ip daddr ${HOST_IP} tcp dport ${PROXY_PORT} accept
		udp dport 53 accept
		tcp dport 443 accept
		ct state established,related accept
	}
}
NFT
then
    echo "FATAL: failed to apply the guest egress firewall ruleset. Refusing to start." >&2
    exit 1
fi

# ── Persist container env vars for all sessions (main + SSH) ─────────────────
cat > /etc/profile.d/dev-sandbox.sh <<DEVENV
export CLAUDE_CODE_USE_VERTEX="${CLAUDE_CODE_USE_VERTEX:-}"
export CLAUDE_CODE_SKIP_VERTEX_AUTH="${CLAUDE_CODE_SKIP_VERTEX_AUTH:-}"
export ANTHROPIC_VERTEX_BASE_URL="${ANTHROPIC_VERTEX_BASE_URL:-}"
export ANTHROPIC_VERTEX_PROJECT_ID="${ANTHROPIC_VERTEX_PROJECT_ID:-}"
export CLOUD_ML_REGION="${CLOUD_ML_REGION:-}"
${ANTHROPIC_DEFAULT_OPUS_MODEL:+export ANTHROPIC_DEFAULT_OPUS_MODEL=\"${ANTHROPIC_DEFAULT_OPUS_MODEL}\"}
${ANTHROPIC_DEFAULT_FABLE_MODEL:+export ANTHROPIC_DEFAULT_FABLE_MODEL=\"${ANTHROPIC_DEFAULT_FABLE_MODEL}\"}
export CLAUDE_CODE_EFFORT_LEVEL="${CLAUDE_CODE_EFFORT_LEVEL:-max}"
export XDG_RUNTIME_DIR=/run/user/1000
export DOCKER_HOST=unix:///run/user/1000/podman/podman.sock
export TESTCONTAINERS_RYUK_DISABLED=true
export HISTFILE=/dev/null
export CLAUDE_DANGEROUSLY_SKIP_PERMISSIONS=true
# Claude Code's critical-path removal check prompts even in bypass mode and
# denies after a timeout. Nothing in this VM can hurt the host, so relax the
# two sub-checks that have a switch: rm inside sh/bash -c scripts and rm of a
# command-substitution target. Removals of /, ~, top-level directories or
# variable targets are still checked — there is no switch for those.
export CLAUDE_CODE_DISABLE_INLINE_SHELL_RM_PROMPT=1
export CLAUDE_CODE_DISABLE_SUBSTITUTION_RM_PROMPT=1
# Force the classic (scrolling) renderer so the terminal keeps its native
# scrollback. Fullscreen/alt-screen rendering is on by default for these sessions
# and leaves shift+PageUp with nothing to scroll. This env var overrides even a
# saved tui setting (see Claude Code's renderer-decision table).
export CLAUDE_CODE_DISABLE_ALTERNATE_SCREEN=1
if ! infocmp "\${TERM:-dumb}" &>/dev/null 2>&1; then export TERM=xterm-256color; fi
DEVENV

# ── Claude Code via host proxy with Claude subscription (--auth-method=api-key) ─
# The subscription token stays on the host; dev-proxy.py injects it. The VM only
# gets the proxy URL and a placeholder token, persisted here for SSH sessions.
if [[ -n "${ANTHROPIC_BASE_URL:-}" ]]; then
    cat >> /etc/profile.d/dev-sandbox.sh <<CLAUDEPROXY
unset CLAUDE_CODE_USE_VERTEX CLAUDE_CODE_SKIP_VERTEX_AUTH ANTHROPIC_VERTEX_BASE_URL \\
      ANTHROPIC_VERTEX_PROJECT_ID CLOUD_ML_REGION ANTHROPIC_API_KEY
export ANTHROPIC_BASE_URL="${ANTHROPIC_BASE_URL}"
export ANTHROPIC_AUTH_TOKEN="${ANTHROPIC_AUTH_TOKEN:-sandbox-proxy}"
export ANTHROPIC_MODEL="${ANTHROPIC_MODEL:-opus}"
export DEV_CLAUDE_DEFAULT_MODEL="${ANTHROPIC_MODEL:-opus}"
CLAUDEPROXY
    echo "Claude Code auth: Claude subscription via host proxy"
fi

# ── Claude Code model shortcuts (all sessions, both auth methods) ────────────
# `opus` / `fable` start Claude Code with the latest model of that family (they
# are aliases, so nothing to update on new releases). `claude-model` switches the
# default used by plain `claude` and by `dev review`; the choice is persisted on
# the bounded disk so it survives restarts. Precedence in Claude Code:
# --model > ANTHROPIC_MODEL > ~/.claude/settings.json.
cat >> /etc/profile.d/dev-sandbox.sh <<'MODELS'
if [[ -s /home/dev/.config/dev-sandbox/claude-model ]]; then
    export ANTHROPIC_MODEL="$(< /home/dev/.config/dev-sandbox/claude-model)"
fi
fable() { claude --model fable "$@"; }
opus()  { claude --model opus "$@"; }
# Resume the Claude session of the last `dev review` in this container (the
# review records its session id); without one, the most recent Claude session
# in /workspace. Extra arguments go to claude (e.g. claude-resume --model fable).
claude-resume() {
    local _f=/home/dev/.config/dev-sandbox/last-review-session _id="" _what="last dev review"
    [[ -s "$_f" ]] && _id="$(< "$_f")"
    if [[ -z "$_id" ]]; then
        _id=$(ls -t /home/dev/.claude/projects/-workspace/*.jsonl 2>/dev/null | head -n1)
        _id="${_id##*/}"
        _id="${_id%.jsonl}"
        _what="most recent Claude session"
    fi
    if [[ -z "$_id" ]]; then
        echo "claude-resume: no dev review session recorded and no Claude session found in /workspace" >&2
        return 1
    fi
    echo "Resuming ${_what}: ${_id}"
    (cd /workspace && exec claude -r "$_id" "$@")
}
claude-model() {
    local _f=/home/dev/.config/dev-sandbox/claude-model
    case "${1:-}" in
        "")
            echo "Claude Code default model: ${ANTHROPIC_MODEL:-$(jq -r '.model // "(unset)"' /home/dev/.claude/settings.json 2>/dev/null)}"
            echo "Usage: claude-model opus|fable|<model>|reset   (opus/fable = latest of that family)"
            ;;
        reset)
            rm -f "$_f"
            if [[ -n "${DEV_CLAUDE_DEFAULT_MODEL:-}" ]]; then
                export ANTHROPIC_MODEL="$DEV_CLAUDE_DEFAULT_MODEL"
            else
                unset ANTHROPIC_MODEL
            fi
            echo "Claude Code default model reset to ${ANTHROPIC_MODEL:-the ~/.claude/settings.json model}"
            ;;
        *)
            mkdir -p "${_f%/*}" && printf '%s\n' "$1" > "$_f"
            export ANTHROPIC_MODEL="$1"
            echo "Claude Code default model: $1 (this shell, new shells and dev review; 'claude-model reset' to undo)"
            ;;
    esac
}
MODELS

# ── pi (all sessions) ────────────────────────────────────────────────────────
# PI_OFFLINE: pi contacts nothing but the host proxy. Without it, interactive pi
# fetches its model catalog from pi.dev (every 4 hours), checks pi.dev for a
# new version and for package updates, and downloads rg and fd from GitHub when
# they are missing. The image brings all of that instead: pi, its catalog of
# models and rg and fd are updated with it (`pi update` cannot change the
# root-owned install anyway). In a container created without --pi the host
# proxy refuses pi's requests; say so up front instead of at the first prompt.
echo 'export PI_OFFLINE=1' >> /etc/profile.d/dev-sandbox.sh
if [[ "${DEV_PI:-off}" != "on" ]]; then
    cat >> /etc/profile.d/dev-sandbox.sh <<'PIOFF'
pi() {
    echo "pi is not enabled in this container: the host proxy refuses its API requests." >&2
    echo "To enable it, run on the host: dev recreate --pi $(hostname)" >&2
    return 1
}
PIOFF
fi

_has_profile() { [[ ",${DEV_PROFILES:-}," == *",$1,"* ]]; }

if _has_profile go; then
    cat >> /etc/profile.d/dev-sandbox.sh <<'GOENV'
export GOPATH=/home/dev/go
export GOBIN=/home/dev/go/bin
export PATH=/home/dev/go/bin:$PATH
GOENV
fi

if _has_profile kind; then
    echo "export KIND_EXPERIMENTAL_PROVIDER=podman" >> /etc/profile.d/dev-sandbox.sh
fi

cat >> /etc/profile.d/dev-sandbox.sh <<'EXITSAVE'
if [[ "${DEV_MAIN_SHELL:-}" == "1" ]]; then
    _dev_exit_flushed=false
    _dev_exit_flush() {
        [[ "$_dev_exit_flushed" == true ]] && return
        _dev_exit_flushed=true
        sync
    }
    trap '_dev_exit_flush; exit' TERM
    trap '_dev_exit_flush' EXIT
fi
EXITSAVE

# ── Allow dev user to use FUSE ───────────────────────────────────────────────
chmod 666 /dev/fuse 2>/dev/null || true

# ── Bounded disk (caps host disk usage per container) ───────────────────────
if [[ ! -f /opt/bounded-disk.img ]]; then
    echo "FATAL: /opt/bounded-disk.img not found — refusing to start without disk caps" >&2
    exit 1
fi
if ! blkid /opt/bounded-disk.img 2>/dev/null | grep -q ext4; then
    mkfs.ext4 -m 0 -q /opt/bounded-disk.img
fi
mkdir -p /mnt/bounded
mount -o loop /opt/bounded-disk.img /mnt/bounded

chown root:root /opt/bounded-disk.img
chmod 600 /opt/bounded-disk.img

mkdir -p /mnt/bounded/home-upper /mnt/bounded/home-work /mnt/bounded/tmp-data /mnt/bounded/backup
chown dev:dev /mnt/bounded/home-upper /mnt/bounded/home-work /mnt/bounded/tmp-data /mnt/bounded/backup

fuse-overlayfs \
    -o "lowerdir=/home/dev,upperdir=/mnt/bounded/home-upper,workdir=/mnt/bounded/home-work,squash_to_uid=1000,squash_to_gid=1000" \
    /home/dev

mount --bind /mnt/bounded/tmp-data /tmp
chmod 1777 /tmp

# ── Inner podman storage (separate loopback, independent of bounded disk) ───
if [[ ! -f /opt/podman-disk.img ]]; then
    echo "FATAL: /opt/podman-disk.img not found — refusing to start without disk caps" >&2
    exit 1
fi
if ! blkid /opt/podman-disk.img 2>/dev/null | grep -q ext4; then
    mkfs.ext4 -m 0 -q /opt/podman-disk.img
fi
mkdir -p /mnt/podman
mount -o loop /opt/podman-disk.img /mnt/podman
chown root:root /opt/podman-disk.img
chmod 600 /opt/podman-disk.img
mkdir -p /mnt/podman/storage /mnt/podman/run
chown dev:dev /mnt/podman/storage /mnt/podman/run

# ── Rootless podman (for Testcontainers) ────────────────────────────────────
chmod u+s /usr/bin/newuidmap /usr/bin/newgidmap 2>/dev/null || true

mkdir -p /dev/net
mknod /dev/net/tun c 10 200 2>/dev/null || true
chmod 666 /dev/net/tun

mkdir -p /run/user/1000
chown dev:dev /run/user/1000

if [[ -d /mnt/podman ]]; then
    rm -rf /mnt/podman/run/* /run/user/1000/libpod 2>/dev/null || true

    runuser -u dev -- mkdir -p /home/dev/.config/containers
    _additional_stores=""
    _mount_program=""
    if [ -d /opt/host-podman-storage ]; then
        mkdir -p /tmp/podman-store-upper /tmp/podman-store-work /opt/host-podman-overlay
        chown dev:dev /tmp/podman-store-upper /tmp/podman-store-work /opt/host-podman-overlay
        fuse-overlayfs \
            -o "lowerdir=/opt/host-podman-storage,upperdir=/tmp/podman-store-upper,workdir=/tmp/podman-store-work,squash_to_uid=1000,squash_to_gid=1000" \
            /opt/host-podman-overlay
        _additional_stores='additionalimagestores = ["/opt/host-podman-overlay"]'
        _mount_program='mount_program = "/usr/bin/fuse-overlayfs"'
    fi
    cat > /home/dev/.config/containers/storage.conf <<STCONF
[storage]
driver = "overlay"
graphroot = "/mnt/podman/storage"
runroot = "/mnt/podman/run"
[storage.options]
${_mount_program}
${_additional_stores}
STCONF
    chown dev:dev /home/dev/.config/containers/storage.conf

    runuser -u dev -- bash -c 'cd /run/user/1000 && XDG_RUNTIME_DIR=/run/user/1000 podman system service --time=0 &'
fi

# ── Kind cluster (ROOTFUL — auto-create on first start when 'kind' profile set) ──
# Runs as VM-root: root's CAP_DAC_OVERRIDE gets past the root-owned 555 /sys/fs/cgroup
# so the kindest/node systemd can create its cgroups. The unprivileged dev user cannot
# (this microVM has no systemd/cgroup delegation, so rootless Kind is impossible here).
# Root podman storage is pinned to the bounded podman disk (loop-backed ext4): this caps
# Kind/registry image growth AND gives kubelet/cAdvisor a real block device for the node
# rootfs — a virtiofs root fails with "no partition info for device /dev/root".
# SECURITY: kind-profile containers therefore run Kubernetes as VM-root, and the agent
# can reach VM-root via the cluster (cluster-admin -> privileged pod -> node). See the
# "kind profile" security note in README. The KVM boundary still contains everything.
if _has_profile kind && command -v kind &>/dev/null; then
    # Kubernetes needs higher limits than the krun defaults (real guest kernel — settable).
    sysctl -w fs.inotify.max_user_instances=512 fs.inotify.max_user_watches=1048576 \
        kernel.pid_max=32768 >/dev/null 2>&1 || true

    mkdir -p /mnt/podman/root-storage /mnt/podman/root-run
    cat > /etc/containers/kind-root-storage.conf <<'ROOTSTORE'
[storage]
driver = "overlay"
graphroot = "/mnt/podman/root-storage"
runroot = "/mnt/podman/root-run"
ROOTSTORE
    export CONTAINERS_STORAGE_CONF=/etc/containers/kind-root-storage.conf
    export KIND_EXPERIMENTAL_PROVIDER=podman

    # Returns kind's exit code, so success/failure is detected correctly.
    _dev_kind_create() {
        podman run -d --restart=always -p 127.0.0.1:5001:5000 \
            --name kind-registry docker.io/library/registry:2 2>/dev/null || true
        kind create cluster --name dev-k8s --wait 120s --config=- <<KINDCFG
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
networking:
  # iptables mode is fully broken on the libkrun kernel (missing xt_comment/xt_conntrack);
  # nftables mode gives working cluster DNS + basic Service routing. Multi-endpoint Service
  # load-balancing stays limited (kernel lacks numgen) — not a full-fidelity e2e cluster.
  kubeProxyMode: nftables
containerdConfigPatches:
- |-
  [plugins."io.containerd.grpc.v1.cri".registry.mirrors."localhost:5001"]
    endpoint = ["http://kind-registry:5001"]
KINDCFG
    }

    if ! kind get clusters 2>/dev/null | grep -q "dev-k8s"; then
        echo "Creating rootful Kind cluster with local registry..."
        if _dev_kind_create; then
            podman network connect kind kind-registry 2>/dev/null || true
            install -o dev -g dev -d /home/dev/.kube
            kind get kubeconfig --name dev-k8s > /home/dev/.kube/config
            chown dev:dev /home/dev/.kube/config
            echo "Kind cluster ready. Registry at localhost:5001"
        else
            echo "WARNING: Kind cluster creation failed — create manually (as root): KIND_EXPERIMENTAL_PROVIDER=podman kind create cluster --name dev-k8s" >&2
        fi
    else
        podman start dev-k8s-control-plane kind-registry 2>/dev/null || true
        echo "Kind cluster already exists."
    fi
    unset CONTAINERS_STORAGE_CONF
fi

# ── Maven cache (fuse-overlayfs as dev user) ────────────────────────────────
if [ -d /opt/m2-base ] && [ "$(ls -A /opt/m2-base 2>/dev/null)" ]; then
    M2_UPPER="/tmp/m2-upper"
    M2_WORK="/tmp/m2-work"
    M2_MERGED="/home/dev/.m2/repository"
    mkdir -p "$M2_UPPER" "$M2_WORK" "$M2_MERGED"
    chown dev:dev /home/dev/.m2 "$M2_UPPER" "$M2_WORK" "$M2_MERGED"
    if ! mountpoint -q "$M2_MERGED" 2>/dev/null; then
        runuser -u dev -- fuse-overlayfs \
            -o "lowerdir=/opt/m2-base,upperdir=${M2_UPPER},workdir=${M2_WORK},squash_to_uid=1000,squash_to_gid=1000" \
            "$M2_MERGED"
    fi
fi

# ── Credentials (from mounted /opt/dev-keys) ────────────────────────────────
if [ -d /opt/dev-keys ]; then
    # Container SSH key (sshd access only — NOT the GitHub key)
    if [ -f /opt/dev-keys/id_ed25519_container.pub ]; then
        cp -f /opt/dev-keys/id_ed25519_container.pub /home/dev/.ssh/authorized_keys
        chown dev:dev /home/dev/.ssh/authorized_keys
        chmod 600 /home/dev/.ssh/authorized_keys
    fi

    _gh_auth_pid=""
    if [ -f /opt/dev-keys/gh-pat-container ]; then
        (cat /opt/dev-keys/gh-pat-container | runuser -u dev -- gh auth login --with-token || \
            echo "ERROR: gh auth login failed — check gh-pat-container token" >&2) &
        _gh_auth_pid=$!
    fi

    # Bob Shell API key (injected via podman secret, readable only by bobrunner)
    if [ -f /run/secrets/bob-api-key ]; then
        mkdir -p /run/bob-secrets
        cp -f /run/secrets/bob-api-key /run/bob-secrets/api.key
        chown bobrunner:bobrunner /run/bob-secrets/api.key
        chmod 400 /run/bob-secrets/api.key
    fi
fi

# ── pi via host proxy with the Anthropic API key (containers created with --pi)
# The key stays on the host: dev-proxy.py replaces pi's placeholder with it.
# pi ignores ANTHROPIC_BASE_URL, so it never reaches Claude Code's subscription
# route; its own base URL and key come from ~/.pi/agent/models.json, merged so
# that the rest of the file survives restarts. Message threads (only new
# messages are sent each turn) are on by default only for api.anthropic.com,
# because a proxy that drops the request's `thread` field would lose the
# conversation; dev-proxy.py relays the body unchanged. Written as dev: /home/dev
# is the agent's, and root must not follow a symlink planted there.
if [[ "${DEV_PI:-off}" == "on" ]]; then
    if runuser -u dev -- bash -s -- "http://host.internal:${PROXY_PORT}/pi-anthropic" <<'PIMODELS'
set -eu
_f=/home/dev/.pi/agent/models.json
mkdir -p "${_f%/*}"
_cur='{}'
if [ -s "$_f" ]; then
    if jq -e 'type == "object"' "$_f" >/dev/null 2>&1; then
        _cur=$(cat "$_f")
    else
        mv -f "$_f" "$_f.invalid"
        echo "WARNING: ~/.pi/agent/models.json was not a JSON object, moved to models.json.invalid" >&2
    fi
fi
if ! printf '%s' "$_cur" | jq --arg url "$1" '.providers = ((.providers | objects) // {})
    | .providers.anthropic = (((.providers.anthropic | objects) // {})
        + {baseUrl: $url, apiKey: "sandbox-proxy"}
        | .compat = (((.compat | objects) // {}) + {supportsMessageThreads: true}))' > "$_f.tmp"; then
    rm -f "$_f.tmp"
    exit 1
fi
mv -f "$_f.tmp" "$_f"
PIMODELS
    then
        echo "pi auth: Anthropic API key via host proxy"
    else
        echo "WARNING: could not configure pi (~/.pi/agent/models.json)" >&2
    fi
fi

# ── Study workspace (profile study: no git, no GitHub) ───────────────────────
# /workspace is a plain directory on the bounded disk that holds only what the
# agents make. The study material — the host directory, mounted read-only at
# /opt/project-src — is bind-mounted read-only at /workspace/<subject>: a live
# view, files the user adds there show up, nothing in it can be changed. Not an
# overlay like the git workspaces: fuse-overlayfs never shows files added to its
# lower layer once it has listed their directory, and reads lower files changed
# since then at their old size.
if _has_profile study; then
    _subject="${DEV_TEMPLATE_KEY#*/}"
    mkdir -p /mnt/bounded/ws-study
    chown dev:dev /mnt/bounded/ws-study
    if ! mountpoint -q /workspace; then
        cd /
        rm -rf /workspace
        mkdir -p /workspace
        mount --bind /mnt/bounded/ws-study /workspace
    fi
    if [ -d /opt/project-src ]; then
        mkdir -p "/workspace/${_subject}"
        if ! { mount --bind /opt/project-src "/workspace/${_subject}" \
                && mount -o remount,bind,ro "/workspace/${_subject}"; }; then
            echo "FATAL: could not mount the study material read-only at /workspace/${_subject}" >&2
            exit 1
        fi
    else
        echo "WARNING: no study material mounted (the host directory is missing)" >&2
    fi

    # The user's own instructions for the project, if the study directory has
    # an AGENTS.md. Claude Code loads instruction files at startup only from
    # the directory it starts in (/workspace) and that directory's parents; a
    # subdirectory's load only once Claude reads a file there. The @ line is
    # Claude Code's import syntax — in this user-level file it is expanded at
    # every session start with no approval — so the file is in context from the
    # first prompt. For Bob, Gemini and pi the sentence says to read it first.
    # Checked at every start: an AGENTS.md added later counts after a restart.
    _project_md=""
    if [ -f "/workspace/${_subject}/AGENTS.md" ]; then
        _project_md="
- /workspace/${_subject}/AGENTS.md holds this project's own instructions: read it first.

@/workspace/${_subject}/AGENTS.md"
    fi

    runuser -u dev -- bash -c 'mkdir -p /home/dev/.claude /home/dev/.bob /home/dev/.gemini /home/dev/.pi/agent && tee /home/dev/.claude/CLAUDE.md /home/dev/.bob/AGENTS.md /home/dev/.gemini/GEMINI.md /home/dev/.pi/agent/AGENTS.md >/dev/null' <<AGENTSMD
# Study environment: ${_subject}

This is a sandbox VM for studying ${_subject} with the user. Nothing you do here changes files on their machine: they decide what to copy out of it.

- /workspace/${_subject} is the user's study material — books, notes, slides and the like. It is a live, read-only view of their directory: files they add there show up here, and nothing in it can be changed.
- The rest of /workspace is yours, and it is what the user takes home: keep in it only what you make for them — flashcards, Anki decks, printable sheets, summaries, practice questions. Lay it out like their directory: a corrected or reworked version of one of their files goes to the same relative path (/workspace/notes/lecture-03.md for /workspace/${_subject}/notes/lecture-03.md), a new file where it would belong in their directory. Scratch files, caches and virtual environments go to /tmp or your home directory.
- The user fetches the files in /workspace with \`dev see\`, which marks the ones that replace a file of theirs, and takes those they want into their directory with \`dev merge\`. When you finish a task, tell them which files you created or changed.
- There is no git repository and no GitHub project: do not create a repository in /workspace.
- /tmp/workspace — additional documents copied in by the user (if any)${_project_md}

## Tools
Python 3 is installed, pip is not: install packages (genanki for Anki decks, pypdf, reportlab, ...) into a virtual environment outside /workspace, e.g. \`python3 -m venv ~/venv && ~/venv/bin/pip install genanki\`. There is no pdftotext, LaTeX or pandoc.

## Writing
Write for information density. Every sentence carries something the reader needs. Cut filler, not substance. Length is fine when the content earns it, so do not pad and do not trim real information just to look short. Use the plain voice of a technical writer in full English sentences. Write short separate sentences instead of joining clauses with dashes, colons, or semicolons. Leave out only what every reader already knows. When unsure whether a detail matters, keep it. The user can delete a line in a second but cannot notice a line you never wrote.
AGENTSMD

# ── Project workspace ────────────────────────────────────────────────────────
elif [ -n "${DEV_TEMPLATE_KEY:-}" ]; then
    _repo="${DEV_TEMPLATE_KEY#*/}"
    _org="${DEV_TEMPLATE_KEY%%/*}"
    chown dev:dev /workspace

    # Set up workspace from the baked-in repo (pre-baked in the image)
    if [ ! -d /workspace/.git ] && [ -d "/opt/workspace/${_repo}" ]; then
        cd /
        rm -rf /workspace
        mkdir -p /workspace
        chown dev:dev /workspace
        if [[ -d /mnt/bounded ]]; then
            mkdir -p /mnt/bounded/ws-upper /mnt/bounded/ws-work
            chown dev:dev /mnt/bounded/ws-upper /mnt/bounded/ws-work
            # allow_other (only here, on /workspace): without it FUSE admits only the
            # mounting uid, so Testcontainers' rootless inner containers — whose
            # processes are dev's subordinate uids — get "Permission denied" on
            # anything bind-mounted from the workspace. Mode bits still apply
            # (default_permissions); nothing outside /workspace is affected.
            runuser -u dev -- fuse-overlayfs \
                -o "lowerdir=/opt/workspace/${_repo},upperdir=/mnt/bounded/ws-upper,workdir=/mnt/bounded/ws-work,squash_to_uid=1000,squash_to_gid=1000,allow_other" \
                /workspace
        else
            ln -s "/opt/workspace/${_repo}" /workspace
        fi

    # Set up workspace from host source or GitHub (no pre-baked repo available)
    elif [ ! -d /workspace/.git ]; then
        cd /
        rm -rf /workspace
        mkdir -p /workspace
        chown dev:dev /workspace

        _clone_base="/mnt/bounded/repo-base"
        if [[ -d /mnt/bounded ]]; then
            if [ -d "${_clone_base}/.git" ]; then
                echo "Reusing existing workspace clone..."
            else
                mkdir -p "$_clone_base"
                chown dev:dev "$_clone_base"
                if [ -d /opt/project-src/.git ]; then
                    echo "Cloning workspace from host source (shallow)..."
                    runuser -u dev -- git clone --depth 1 file:///opt/project-src "$_clone_base"
                else
                    echo "No host source mounted, cloning from GitHub (shallow)..."
                    runuser -u dev -- git clone --depth 1 \
                        "https://github.com/${_org}/${_repo}.git" "$_clone_base"
                fi
            fi
            mkdir -p /mnt/bounded/ws-upper /mnt/bounded/ws-work
            chown dev:dev /mnt/bounded/ws-upper /mnt/bounded/ws-work
            # allow_other: see the pre-baked case above.
            runuser -u dev -- fuse-overlayfs \
                -o "lowerdir=${_clone_base},upperdir=/mnt/bounded/ws-upper,workdir=/mnt/bounded/ws-work,squash_to_uid=1000,squash_to_gid=1000,allow_other" \
                /workspace
        else
            if [ -d /opt/project-src/.git ]; then
                runuser -u dev -- git clone --depth 1 file:///opt/project-src /workspace
            else
                runuser -u dev -- git clone --depth 1 \
                    "https://github.com/${_org}/${_repo}.git" /workspace
            fi
        fi
    fi

    # Git setup of the workspace — never fatal. An unclean stop (podman stop
    # ends in a SIGKILL of the microVM) can zero git files just written; the
    # same repairs dev see runs fix what they can, and a workspace that is
    # still unusable must not keep the container — and sshd — from starting.
    _target_branch="dev-auto/$(hostname)/main"
    _ws_first_run=false
    runuser -u dev -- /opt/dev/dev-workspace-sync.sh --repair "$_target_branch" || true
    if runuser -u dev -- git -C /workspace rev-parse --git-dir >/dev/null 2>&1; then
        # No working branch yet means this is the container's very first start;
        # later starts restore it from the bounded disk.
        runuser -u dev -- git -C /workspace rev-parse --verify "$_target_branch" >/dev/null 2>&1 \
            || _ws_first_run=true
        _origin_url="http://host.internal:${PROXY_PORT}/git/${DEV_AUTOMATION_USER:-dev-automation}/${_repo}.git"
        runuser -u dev -- git -C /workspace remote set-url origin "$_origin_url" 2>/dev/null \
            || runuser -u dev -- git -C /workspace remote add origin "$_origin_url" 2>/dev/null || true
        runuser -u dev -- git -C /workspace remote add upstream \
            "https://github.com/${_org}/${_repo}.git" 2>/dev/null || true
    else
        echo "WARNING: /workspace is not a usable git repository (damaged by an unclean stop?)." >&2
        echo "         The container starts anyway; recover it from the host with 'dev show' or 'dev recreate'." >&2
    fi

    # Link host's full history as git alternates (avoids re-downloading objects)
    # Overlay the objects dir so JGit/Nisse can write probe files without hitting the read-only mount
    if [ -d /opt/project-src/.git ]; then
        runuser -u dev -- git config --global --add safe.directory /opt/project-src
        mkdir -p /tmp/git-obj-upper /tmp/git-obj-work /opt/project-src-objects
        chown dev:dev /tmp/git-obj-upper /tmp/git-obj-work /opt/project-src-objects
        runuser -u dev -- fuse-overlayfs \
            -o "lowerdir=/opt/project-src/.git/objects,upperdir=/tmp/git-obj-upper,workdir=/tmp/git-obj-work,squash_to_uid=1000,squash_to_gid=1000" \
            /opt/project-src-objects 2>/dev/null || true
        if mountpoint -q /opt/project-src-objects 2>/dev/null; then
            _alternates_path=/opt/project-src-objects
        else
            _alternates_path=/opt/project-src/.git/objects
        fi
        runuser -u dev -- bash -c \
            "mkdir -p /workspace/.git/objects/info && echo ${_alternates_path} >> /workspace/.git/objects/info/alternates" \
            2>/dev/null || true
        _ref_repos=""
        for _ref_dir in /opt/workspace/*/; do
            [ -d "$_ref_dir" ] || continue
            _ref_name=$(basename "$_ref_dir")
            [[ "$_ref_name" == "$_repo" ]] && continue
            _ref_id="$_ref_name"
            _ref_url=$(git -C "$_ref_dir" remote get-url origin 2>/dev/null) || true
            if [[ "$_ref_url" =~ github\.com[:/]([^/]+/[^/.]+) ]]; then
                _ref_id="${BASH_REMATCH[1]}"
            fi
            _ref_repos="${_ref_repos}
- /opt/workspace/${_ref_name} — ${_ref_id} latest main (shallow, for browsing source)"
        done

        # Per-template agent instructions: optional static Markdown appended to the
        # generated instructions, one file per template keyed by its org/repo at
        # configs/template-instructions/<org>/<repo>.md (baked into the image under
        # /opt/dev/template-instructions). The file supplies its own ## headings and
        # may contain literal $ and backticks: a parameter expansion is not rescanned
        # for substitutions, and heredoc expansions are not word-split.
        _tpl_instructions=''
        _tpl_file="/opt/dev/template-instructions/${DEV_TEMPLATE_KEY}.md"
        if [ -f "$_tpl_file" ]; then
            _tpl_instructions="
$(cat "$_tpl_file")"
        fi

        _m2_note=''
        if mountpoint -q /home/dev/.m2/repository 2>/dev/null; then
            _m2_note=' ~/.m2/repository is a private writable layer over the host'"'"'s read-only Maven cache: use it freely, nothing reaches the host.'
        fi

        runuser -u dev -- bash -c 'mkdir -p /home/dev/.claude /home/dev/.bob /home/dev/.gemini /home/dev/.pi/agent && tee /home/dev/.claude/CLAUDE.md /home/dev/.bob/AGENTS.md /home/dev/.gemini/GEMINI.md /home/dev/.pi/agent/AGENTS.md >/dev/null' <<AGENTSMD
# Sandbox environment for ${_org}/${_repo}

This is a disposable VM. Nothing you do here changes files on the host: everything mounted from it (/opt/project-src, ...) is read-only.${_m2_note} There is nothing on the host to protect, restore or report about.

- /workspace is a shallow clone (1 commit). Work here.
- /opt/project-src has the full git history of ${_org}/${_repo} (read-only). Use it for \`git log\`, \`git blame\`, \`git show\`:
  \`\`\`
  git -C /opt/project-src log --oneline -20
  git -C /opt/project-src blame path/to/file
  git -C /opt/project-src show <commit>:path/to/file
  \`\`\`
- Push to origin (${DEV_AUTOMATION_USER:-dev-automation}/${_repo}), fetch from upstream (${_org}/${_repo}).

## Reference codebases (read-only)
- /opt/project-src — ${_org}/${_repo} with full commit history (host mount). Use for \`git log\`, \`git blame\`, \`git show\`.${_ref_repos}
- /tmp/workspace — additional documents copied in by the user (if any)

## Git
- \`dev-auto/$(hostname)/main\` is the working branch. The user looks at it from the host: their \`dev see\` takes whatever is checked out here, committed or not. Do not commit on it unless the user asks you to — leave your changes uncommitted in the working tree. Never rewrite or remove the commits already on it (no amend, rebase, squash or reset to an older commit): the user's \`dev see\` refuses a branch whose existing commits changed. Never reference a GitHub PR or issue in a commit message.
- The user syncs this branch with the host through \`dev\` commands (dev see, dev show). Those add commits such as "WIP sync", "sync from host" or "backup", push them to origin, reset the branch, and can change \`git status\`, \`git log\` and even your uncommitted edits between your turns (replaced edits are backed up on the fork). All of that is the user's doing and intended — not yours, not a subagent's, not a bug. Do not investigate, explain, apologize for, undo or repair it, and do not mention it unless the user asks: just continue from the current state of the working tree.
- You may create branches for experiments, PoCs, backports and the like and commit on them; name them \`dev-auto/$(hostname)/<name>\` (only branches under \`dev-auto/$(hostname)/\` can be pushed to origin). When you are done with such a branch, check out \`dev-auto/$(hostname)/main\` again unless told otherwise.

## GitHub links
Whenever you mention a GitHub comment, review, issue, pull request, commit or CI run, give its direct URL so it can be opened with one click. For comments use the \`html_url\` from the API (e.g. \`https://github.com/org/repo/pull/123#discussion_r456789\` for a review comment, \`...#issuecomment-456789\` for a conversation comment, \`...#pullrequestreview-456789\` for a review). Never refer to a comment only by its number, its author, or a paraphrase of it. When fetching comments with \`gh api\`, select \`html_url\` along with the body so you have the link at hand, e.g. \`gh api repos/{owner}/{repo}/pulls/{number}/comments --jq '.[] | {html_url, user: .user.login, path, line, body}'\`.

## Testing
Docker is NOT installed. Podman is the container runtime. Testcontainers works with Podman out of the box (already configured via DOCKER_HOST). Always try running tests before claiming they can't run.

## Comments and documentation
Write for information density. Every sentence carries something the reader needs. Cut filler, not substance. Length is fine when the content earns it, so do not pad and do not trim real information just to look short. Use the plain voice of a technical writer in full English sentences. In documentation, especially .adoc files, write short separate sentences instead of joining clauses with dashes, colons, or semicolons. Leave out only what every reader already knows, like what a loop does. Never leave something out because it looks obvious to you after reading the code. Your familiarity is not the test. When unsure whether a detail matters, keep it. The user can delete a line in a second but cannot notice a line you never wrote. Prefer clear names over comments, and let a comment explain why rather than what the code already shows. Keep comments and javadoc minimal. Add javadoc only for a public API, a public class meant for users, a point the code does not make clear, or when asked. When you move or port existing code, keep its original comments. Write a configuration property name in full every time, never only its trailing segment.

## Task context
- .pr — PR details (\`gh pr view\` output), present when working on a pull request
- .issue — issue details (\`gh issue view\` output), present when working on an issue
- .base — the upstream commit the working branch is based on, present for a branch pushed from the host or fetched from a fork; the branch's changes are \`git diff \$(cat .base)\`
- .backport — in a backport container, the original PR, its merged commit (also at refs/backport/source) and the target branch; port that commit onto this branch
- .resolve — in a merge-conflict-resolution container, the PR, the base branch and the base_commit to rebase onto; resolve the conflicts as the resolve instructions describe
${_tpl_instructions}
AGENTSMD
        runuser -u dev -- bash -c 'printf ".pr\n.issue\n.base\n.pnpm-store\n" >> /workspace/.git/info/exclude'
        runuser -u dev -- git -C /workspace config core.untrackedCache true 2>/dev/null || true
        # Warm virtio-fs dentry cache for workspace + Claude Code binary (async)
        (runuser -u dev -- git -C /workspace status; cat /usr/local/lib/node_modules/@anthropic-ai/claude-code/bin/claude.exe) &>/dev/null &
    fi

    # Commits fetched from GitHub are rewritten so that no commit message
    # references a GitHub issue or PR (see /opt/dev/dev-git-sanitize.sh): every
    # push from here goes to the automation fork, and GitHub would otherwise
    # list that fork in the issue's timeline. $1: the commits to rewrite.
    _sanitize_workspace() {
        local _commits="$1" _new
        if [ -z "${_commits// /}" ]; then
            echo "WARNING: could not list the branch's commits — commit messages were not sanitized" >&2
            return 0
        fi
        if _new=$(runuser -u dev -- bash -c "cd /workspace && /opt/dev/dev-git-sanitize.sh HEAD ${_commits}"); then
            runuser -u dev -- git -C /workspace reset -q --soft "$_new"
        else
            echo "WARNING: sanitizing commit messages failed — do not push this branch before fixing it" >&2
        fi
    }

    # Backport (first run only): check out the project's maintenance branch from
    # upstream as the working branch and prepare the original merged change for the
    # agent to port. No sanitizing here — this is upstream's own history.
    # DEV_BACKPORT_* is set by dev-backport.sh.
    if [ -n "${DEV_BACKPORT_PR:-}" ] && [ "$_ws_first_run" = true ]; then
        if [ -n "${_gh_auth_pid:-}" ]; then wait "$_gh_auth_pid" 2>/dev/null || true; fi
        echo "Backport: checking out ${DEV_BACKPORT_BRANCH} for PR #${DEV_BACKPORT_PR}..."
        if runuser -u dev -- bash -c \
            "cd /workspace && git fetch --quiet upstream '${DEV_BACKPORT_BRANCH}' && git checkout -q -B '${_target_branch}' FETCH_HEAD"; then
            # Reviews and dev pr diff the backport against the maintenance branch tip.
            runuser -u dev -- bash -c "cd /workspace && git rev-parse HEAD > .base" 2>/dev/null || true
            # The original merged commit, for the agent to inspect and cherry-pick.
            if runuser -u dev -- git -C /workspace fetch --quiet upstream "$DEV_BACKPORT_MERGE_COMMIT" 2>/dev/null; then
                runuser -u dev -- git -C /workspace update-ref refs/backport/source "$DEV_BACKPORT_MERGE_COMMIT" 2>/dev/null || true
            else
                echo "WARNING: could not fetch the original commit ${DEV_BACKPORT_MERGE_COMMIT}; the agent must fetch it" >&2
            fi
            runuser -u dev -- bash -c "gh pr view ${DEV_BACKPORT_PR} --repo ${DEV_TEMPLATE_KEY} 2>/dev/null | tr -d '\r' > /workspace/.pr" || true
            runuser -u dev -- bash -c "cd /workspace && printf 'source_pr=%s\nmerge_commit=%s\ntarget_branch=%s\ntarget_version=%s\ncloses_issue=%s\n' '${DEV_BACKPORT_SOURCE_URL}' '${DEV_BACKPORT_MERGE_COMMIT}' '${DEV_BACKPORT_BRANCH}' '${DEV_BACKPORT_TARGET}' '${DEV_BACKPORT_ISSUE}' > .backport" || true
            runuser -u dev -- bash -c "grep -qxF '.backport' /workspace/.git/info/exclude 2>/dev/null || echo '.backport' >> /workspace/.git/info/exclude" || true
        else
            echo "WARNING: could not check out ${DEV_BACKPORT_BRANCH} for the backport" >&2
        fi
    fi

    # PR checkout and details (first run only — subsequent starts reuse the working branch)
    if [ -n "${DEV_PR_NUMBER:-}" ]; then
        if ! runuser -u dev -- git -C /workspace rev-parse --verify "$_target_branch" &>/dev/null 2>&1; then
            [ -n "$_gh_auth_pid" ] && wait "$_gh_auth_pid" 2>/dev/null
            if [ -f /opt/project-src/.git/packed-refs ]; then
                cp /opt/project-src/.git/packed-refs /workspace/.git/packed-refs 2>/dev/null || true
            fi
            echo "Checking out PR #${DEV_PR_NUMBER}..."
            if runuser -u dev -- bash -c \
                "cd /workspace && gh pr checkout -f ${DEV_PR_NUMBER} --repo ${DEV_TEMPLATE_KEY}"; then
                _sanitize_workspace "$(runuser -u dev -- gh pr view "${DEV_PR_NUMBER}" --repo "${DEV_TEMPLATE_KEY}" \
                    --json commits --jq '.commits[].oid' 2>/dev/null | tr '\n' ' ')"
            fi
            runuser -u dev -- bash -c \
                "gh pr view ${DEV_PR_NUMBER} --repo ${DEV_TEMPLATE_KEY} 2>/dev/null | tr -d '\r' > /workspace/.pr" || true
        fi
    fi

    # Branch checkout from fork (first run only)
    if [ -n "${DEV_BRANCH_NAME:-}" ]; then
        if ! runuser -u dev -- git -C /workspace rev-parse --verify "$_target_branch" &>/dev/null 2>&1; then
            if [ -f /opt/project-src/.git/packed-refs ]; then
                cp /opt/project-src/.git/packed-refs /workspace/.git/packed-refs 2>/dev/null || true
            fi
            echo "Checking out branch ${DEV_BRANCH_NAME} from ${DEV_FORK_ORG}/${_repo}..."
            if runuser -u dev -- bash -c \
                "cd /workspace && git fetch https://github.com/${DEV_FORK_ORG}/${_repo}.git ${DEV_BRANCH_NAME} && git checkout -B '${DEV_BRANCH_NAME}' FETCH_HEAD" \
                && [ "${DEV_FORK_ORG}" != "${DEV_AUTOMATION_USER:-dev-automation}" ]; then
                # Branches pushed by `dev .` / `dev show` are already sanitized; others are not.
                [ -n "$_gh_auth_pid" ] && wait "$_gh_auth_pid" 2>/dev/null
                _default=$(runuser -u dev -- gh repo view "${DEV_TEMPLATE_KEY}" --json defaultBranchRef --jq '.defaultBranchRef.name' 2>/dev/null) || _default=""
                _sanitize_workspace "$(runuser -u dev -- gh api --paginate \
                    "repos/${DEV_TEMPLATE_KEY}/compare/${_default:-main}...${DEV_FORK_ORG}:${DEV_BRANCH_NAME}" \
                    --jq '.commits[].sha' 2>/dev/null | tr '\n' ' ')"
            fi
        fi
    fi

    # Resolve (first run only): check out the PR head as the working branch so the
    # agent can rebase it onto upstream. DEV_RESOLVE_* is set by dev-pr.sh. Local
    # mode has no PR here — its branch came in through the branch-checkout block
    # above (DEV_BRANCH_NAME); only the base fetch and .resolve below still apply.
    if [ -n "${DEV_RESOLVE_PR:-}" ] && [ "$_ws_first_run" = true ]; then
        [ -n "${_gh_auth_pid:-}" ] && wait "$_gh_auth_pid" 2>/dev/null || true
        if [ -f /opt/project-src/.git/packed-refs ]; then
            cp /opt/project-src/.git/packed-refs /workspace/.git/packed-refs 2>/dev/null || true
        fi
        echo "Resolve: checking out PR #${DEV_RESOLVE_PR}..."
        if runuser -u dev -- bash -c \
            "cd /workspace && gh pr checkout -f ${DEV_RESOLVE_PR} --repo ${DEV_TEMPLATE_KEY} && git checkout -q -B '${_target_branch}'"; then
            _sanitize_workspace "$(runuser -u dev -- gh pr view "${DEV_RESOLVE_PR}" --repo "${DEV_TEMPLATE_KEY}" \
                --json commits --jq '.commits[].oid' 2>/dev/null | tr '\n' ' ')"
            runuser -u dev -- bash -c \
                "gh pr view ${DEV_RESOLVE_PR} --repo ${DEV_TEMPLATE_KEY} 2>/dev/null | tr -d '\r' > /workspace/.pr" || true
        else
            echo "WARNING: could not check out PR #${DEV_RESOLVE_PR} for resolve" >&2
        fi
    fi

    # Resolve setup (both modes, first run only): fetch the base branch the agent
    # rebases onto, record base_commit, and write the .resolve context. Values are
    # printed from the root shell (where DEV_RESOLVE_* live) and teed as dev, so
    # free-text context cannot break the quoting.
    if [ -n "${DEV_RESOLVE_MODE:-}" ] && [ "$_ws_first_run" = true ]; then
        [ -n "${_gh_auth_pid:-}" ] && wait "$_gh_auth_pid" 2>/dev/null || true
        _resolve_base_ref="${DEV_RESOLVE_BASE_REF:-}"
        if [ -z "$_resolve_base_ref" ]; then
            _resolve_base_ref=$(runuser -u dev -- gh repo view "${DEV_TEMPLATE_KEY}" \
                --json defaultBranchRef --jq '.defaultBranchRef.name' 2>/dev/null) || _resolve_base_ref="main"
        fi
        echo "Resolve: fetching upstream ${_resolve_base_ref}..."
        _resolve_base_commit=""
        if runuser -u dev -- git -C /workspace fetch --quiet upstream "$_resolve_base_ref" 2>/dev/null; then
            _resolve_base_commit=$(runuser -u dev -- git -C /workspace rev-parse FETCH_HEAD 2>/dev/null) || _resolve_base_commit=""
        fi
        [ -n "$_resolve_base_commit" ] \
            || echo "WARNING: could not fetch upstream ${_resolve_base_ref}; the agent must fetch the base itself" >&2
        if [ -n "$_resolve_base_commit" ]; then
            printf '%s\n' "$_resolve_base_commit" | runuser -u dev -- tee /workspace/.base >/dev/null || true
        fi
        if [ -n "${DEV_RESOLVE_ISSUE_URL:-}" ] && ! [ -f /workspace/.issue ]; then
            runuser -u dev -- bash -c \
                "gh issue view '${DEV_RESOLVE_ISSUE_URL##*/}' --repo ${DEV_TEMPLATE_KEY} 2>/dev/null | tr -d '\r' > /workspace/.issue" || true
        fi
        printf 'mode=%s\npr=%s\nhead_ref=%s\nhead_repo=%s\nbase_ref=%s\nbase_commit=%s\nissue=%s\ncontext=%s\n' \
            "${DEV_RESOLVE_MODE}" "${DEV_RESOLVE_PR_URL:-}" "${DEV_RESOLVE_HEAD_REF:-}" "${DEV_RESOLVE_HEAD_REPO:-}" \
            "${_resolve_base_ref}" "${_resolve_base_commit}" "${DEV_RESOLVE_ISSUE_URL:-}" "${DEV_RESOLVE_CONTEXT:-}" \
            | runuser -u dev -- tee /workspace/.resolve >/dev/null || true
        runuser -u dev -- bash -c \
            "grep -qxF '.resolve' /workspace/.git/info/exclude 2>/dev/null || echo '.resolve' >> /workspace/.git/info/exclude" || true
    fi

    # Issue details (first run only)
    if [ -n "${DEV_ISSUE_NUMBER:-}" ]; then
        if ! [ -f /workspace/.issue ]; then
            runuser -u dev -- bash -c \
                "gh issue view ${DEV_ISSUE_NUMBER} --repo ${DEV_TEMPLATE_KEY} 2>/dev/null | tr -d '\r' > /workspace/.issue" || true
        fi
    fi

    # Base commit of the working branch (first run only): what reviews diff
    # against. A branch pushed from the host comes with it (dev . / dev show /
    # dev recreate, which also keep it current later); for a branch fetched
    # from a GitHub fork, GitHub knows the merge base. PRs have .pr instead.
    if ! [ -f /workspace/.base ]; then
        if [ -n "${DEV_BASE_COMMIT:-}" ]; then
            runuser -u dev -- bash -c "printf '%s\n' '${DEV_BASE_COMMIT}' > /workspace/.base" || true
        elif [ -n "${DEV_BRANCH_NAME:-}" ] && [ -z "${DEV_PR_NUMBER:-}" ]; then
            [ -n "$_gh_auth_pid" ] && wait "$_gh_auth_pid" 2>/dev/null
            _default=$(runuser -u dev -- gh repo view "${DEV_TEMPLATE_KEY}" --json defaultBranchRef --jq '.defaultBranchRef.name' 2>/dev/null) || _default=""
            _base=$(runuser -u dev -- gh api "repos/${DEV_TEMPLATE_KEY}/compare/${_default:-main}...${DEV_FORK_ORG}:${DEV_BRANCH_NAME}" \
                --jq '.merge_base_commit.sha' 2>/dev/null) || _base=""
            if echo "$_base" | grep -qE '^[0-9a-f]{40}$'; then
                runuser -u dev -- bash -c "printf '%s\n' '${_base}' > /workspace/.base" || true
            else
                echo "WARNING: could not determine the branch's base commit (no .base); reviews fall back to guessing it" >&2
            fi
        fi
    fi

    # Set up working branch (first run only — rename whatever PR/main branch to dev-auto/...)
    if ! runuser -u dev -- git -C /workspace rev-parse --verify "$_target_branch" &>/dev/null 2>&1; then
        runuser -u dev -- git -C /workspace branch -m "$_target_branch" 2>/dev/null || true
    fi
    # Track the branch's own copy on origin — the one dev see / dev show sync.
    # Renamed from main or a PR head it would keep tracking that instead:
    # `git status` then counts the whole history as "ahead of origin/main"
    # (slowly) and a plain `git pull` would merge the fork's main. The pre-baked
    # repos are --single-branch clones, so the branch also needs its own fetch
    # refspec for pushes and fetches to update refs/remotes/origin/<branch>.
    if runuser -u dev -- git -C /workspace rev-parse --verify "$_target_branch" &>/dev/null 2>&1; then
        _fetch_spec="+refs/heads/${_target_branch}:refs/remotes/origin/${_target_branch}"
        runuser -u dev -- git -C /workspace config "branch.${_target_branch}.remote" origin
        runuser -u dev -- git -C /workspace config "branch.${_target_branch}.merge" "refs/heads/${_target_branch}"
        runuser -u dev -- git -C /workspace config --get-all remote.origin.fetch 2>/dev/null | grep -qxF -- "$_fetch_spec" \
            || runuser -u dev -- git -C /workspace config --add remote.origin.fetch "$_fetch_spec"
        # Until the first sync pushes the branch, let it count as up to date.
        runuser -u dev -- git -C /workspace rev-parse -q --verify "refs/remotes/origin/${_target_branch}" &>/dev/null \
            || runuser -u dev -- git -C /workspace update-ref "refs/remotes/origin/${_target_branch}" "$_target_branch" 2>/dev/null || true
    fi

    # Fast-forward a brand-new workspace to the current upstream default branch.
    # The baked-in image repo rebuilds only every 3 days, so a fresh container
    # would otherwise start on a main that is up to 3 days stale. Done only when
    # nothing has been written yet (HEAD still at the branch's base): a plain
    # fast-forward, no commits to replay and no conflicts. A workspace that
    # already carries work is left alone. Never fatal — like the rest of
    # first-run setup, any failure is skipped and the container still starts.
    _auto_freshen_main() {
        local _def _tip _head _base _recorded
        _def=$(runuser -u dev -- bash -c "cd /workspace && git ls-remote --symref upstream HEAD 2>/dev/null | sed -n 's|^ref: refs/heads/\(.*\)[[:space:]]HEAD\$|\1|p'") || _def=""
        _def="${_def:-main}"
        echo "Freshening workspace on upstream/${_def}..."
        if ! runuser -u dev -- git -C /workspace fetch --quiet upstream "$_def" 2>/dev/null; then
            echo "  skipped: could not fetch upstream/${_def} (offline?)"
            return 0
        fi
        _tip=$(runuser -u dev -- git -C /workspace rev-parse --verify -q "refs/remotes/upstream/${_def}" 2>/dev/null) || return 0
        _head=$(runuser -u dev -- git -C /workspace rev-parse --verify -q HEAD 2>/dev/null) || return 0
        # What reviews diff against: .base if recorded, else HEAD (e.g. dev new).
        _base="$_head"
        _recorded=$(runuser -u dev -- cat /workspace/.base 2>/dev/null) || _recorded=""
        if [[ "$_recorded" =~ ^[0-9a-f]{40}$ ]]; then _base="$_recorded"; fi
        if [ "$_head" != "$_base" ]; then
            echo "  skipped: the workspace already has work"
            return 0
        fi
        if [ "$_base" = "$_tip" ]; then return 0; fi
        if ! runuser -u dev -- git -C /workspace merge-base --is-ancestor "$_base" "$_tip" 2>/dev/null; then
            echo "  skipped: work is not based on upstream/${_def}"
            return 0
        fi
        if ! runuser -u dev -- git -C /workspace merge --ff-only "$_tip" >/dev/null 2>&1; then
            echo "  skipped: could not fast-forward to upstream/${_def}"
            return 0
        fi
        # Record the new base for reviews and keep the branch counting as up to
        # date until the first sync pushes it.
        runuser -u dev -- bash -c "cd /workspace && printf '%s\n' '${_tip}' > .base && { grep -qxF '.base' .git/info/exclude 2>/dev/null || echo '.base' >> .git/info/exclude; }" 2>/dev/null || true
        runuser -u dev -- git -C /workspace update-ref "refs/remotes/origin/${_target_branch}" "$_target_branch" 2>/dev/null || true
        echo "Freshened workspace to upstream/${_def}: $(runuser -u dev -- git -C /workspace log -1 --format='%h %s')"
    }

    # Skip PR work (based on the PR's own base) and someone else's fork branch
    # (dev <branch-url>); dev . / dev new / dev <issue-url> freshen from main.
    if [ "$_ws_first_run" = true ] && [ -z "${DEV_PR_NUMBER:-}" ] && [ -z "${DEV_BACKPORT_PR:-}" ] \
        && ! { [ -n "${DEV_BRANCH_NAME:-}" ] && [ -n "${DEV_FORK_ORG:-}" ] \
               && [ "${DEV_FORK_ORG}" != "${DEV_AUTOMATION_USER:-dev-automation}" ]; }; then
        _auto_freshen_main
    fi
fi

# ── MCP server discovery (inject host IDE tools into container) ─────────────
if [[ -n "$HOST_IP" ]]; then
    _mcp_names=$(curl -sf --max-time 3 "http://${HOST_IP}:${PROXY_PORT}/mcp/config" 2>/dev/null) || true
    if [[ -n "$_mcp_names" && "$_mcp_names" != "[]" ]]; then
        _mcp_json=$(echo "$_mcp_names" | jq -r \
            --arg gw "host.internal" --arg port "$PROXY_PORT" \
            'reduce .[] as $name ({};
                . + {($name): {type: "sse", url: "http://\($gw):\($port)/mcp/\($name)/sse"}}
            )')

        _claude_json="/home/dev/.claude.json"
        jq --argjson mcp "$_mcp_json" '. + {mcpServers: $mcp}' "$_claude_json" \
            > "${_claude_json}.tmp" && mv "${_claude_json}.tmp" "$_claude_json"
        chown dev:dev "$_claude_json"

        _settings="/home/dev/.claude/settings.json"
        _perms=$(echo "$_mcp_names" | jq '[.[] | "mcp__\(.)__*"]')
        jq --argjson p "$_perms" '.permissions.allow += $p' "$_settings" \
            > "${_settings}.tmp" && mv "${_settings}.tmp" "$_settings"
        chown dev:dev "$_settings"

        echo "MCP servers: $(echo "$_mcp_names" | jq -r 'join(", ")')"
    fi
fi

# ── Auto-backup workspace (background — snapshots /workspace to a backup branch)
# Launch like the podman service above: runuser returns synchronously and the
# worker is backgrounded *inside* bash -c, so it survives this entrypoint's final
# exec under krun — the old `runuser ... &` form (runuser itself backgrounded)
# silently died there and backed up nothing. The script logs loudly to the
# bounded disk; `dev see`/`dev show`/`dev list` read the status it writes.
# Not for study workspaces: they are no repository, and must not reach GitHub.
if [ -n "${DEV_TEMPLATE_KEY:-}" ] && ! _has_profile study; then
    runuser -u dev -- bash -c 'nohup /opt/dev/dev-auto-backup.sh >> /mnt/bounded/backup/log 2>&1 &'
fi

# ── Start sshd (for additional terminals via dev enter) ─────────────────────
# Port 2222: passt runs unprivileged and cannot bind ports below 1024,
# so sshd must use a non-privileged port for port forwarding to work.
(ssh-keygen -A &>/dev/null && /usr/sbin/sshd -p 2222 &>/dev/null) &

# ── Cap /var/tmp on bounded disk (close the /var/tmp world-writable gap) ────
mkdir -p /mnt/bounded/var-tmp
chmod 1777 /mnt/bounded/var-tmp
mount --bind /mnt/bounded/var-tmp /var/tmp

# ── Drop to dev user ────────────────────────────────────────────────────────
exec runuser -u dev -- sh -c 'cd /workspace 2>/dev/null; DEV_MAIN_SHELL=1 exec "$@"' _ "${@:-bash --login}"

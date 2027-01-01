#!/bin/bash
set -euo pipefail

readonly _DEV_BASE_DIR="$(cd "$(dirname "$0")/.." && pwd)"
readonly _DEV_KEYS_DIR="${_DEV_BASE_DIR}/keys"
readonly _DEV_CONFIG_FILE="${_DEV_BASE_DIR}/config.local"

_dev_step_header() {
    local _dev_step="$1"
    local _dev_total="$2"
    local _dev_title="$3"
    echo ""
    echo "=== Step ${_dev_step}/${_dev_total}: ${_dev_title} ==="
    echo ""
}

# Keep the podman secret `bob-api-key` in sync with the key file. The secret is a
# snapshot taken when it is created, so it does not follow later edits to the file;
# this (re)creates it whenever the file's content differs, making key rotation just
# "replace the file + re-run dev install". A `keyhash` label stores the sha256 of
# the key (the fingerprint only, never the key) so the comparison needs no
# privileged read of the stored secret.
_dev_sync_bob_secret() {
    local _dev_keyfile="$1"
    local _dev_secret="bob-api-key"

    if [[ ! -f "$_dev_keyfile" ]]; then
        echo "Error: Bob key file not found: ${_dev_keyfile}" >&2
        return 1
    fi

    local _dev_want_hash
    _dev_want_hash=$(sudo cat "$_dev_keyfile" | sha256sum | cut -d' ' -f1)
    if [[ -z "$_dev_want_hash" ]]; then
        echo "Error: could not read Bob key file: ${_dev_keyfile}" >&2
        return 1
    fi

    if podman secret inspect "$_dev_secret" &>/dev/null; then
        local _dev_have_hash
        _dev_have_hash=$(podman secret inspect "$_dev_secret" \
            --format '{{if .Spec.Labels}}{{index .Spec.Labels "keyhash"}}{{end}}' 2>/dev/null) \
            || _dev_have_hash=""
        if [[ "$_dev_have_hash" == "$_dev_want_hash" ]]; then
            echo "Podman secret '${_dev_secret}' already matches the key file."
            return 0
        fi
        if [[ -n "$_dev_have_hash" ]]; then
            echo "Key file changed — rotating podman secret '${_dev_secret}'."
        else
            echo "Refreshing podman secret '${_dev_secret}' from the key file."
        fi
        if ! podman secret rm "$_dev_secret" >/dev/null 2>&1; then
            echo "Error: could not remove the old '${_dev_secret}' secret — a running container may still hold it." >&2
            echo "       Stop or 'dev recreate' the containers using Bob, then re-run 'dev install'." >&2
            return 1
        fi
    fi

    if ! sudo cat "$_dev_keyfile" | podman secret create --label "keyhash=${_dev_want_hash}" "$_dev_secret" - >/dev/null; then
        echo "Error: failed to create podman secret '${_dev_secret}'." >&2
        return 1
    fi
    echo "Podman secret '${_dev_secret}' is up to date. New containers use it immediately; 'dev recreate' a running one to refresh it."
    return 0
}

# --------------------------------------------------------------------------
# Step 0: config.local validation
# --------------------------------------------------------------------------
readonly _DEV_REQUIRED_VARS=(DEV_AUTOMATION_USER DEV_AUTOMATION_EMAIL DEV_AUTOMATION_NAME DEV_GHCR_USER DEV_IMAGE DEV_SOURCES_DIR)

if [[ ! -f "$_DEV_CONFIG_FILE" ]]; then
    cat > "$_DEV_CONFIG_FILE" <<'CONF'
# Dev sandbox configuration — machine-specific values.
# Fill in all values, then re-run 'dev install'.

# GitHub account used by the automation agent (for pushing branches, PRs)
DEV_AUTOMATION_USER=""

# Git identity for commits made inside containers
DEV_AUTOMATION_EMAIL=""
DEV_AUTOMATION_NAME=""

# GitHub username for GHCR authentication (repo owner)
DEV_GHCR_USER=""

# Container image to pull and run
DEV_IMAGE=""

# Parent directory for project source checkouts (used by project-templates.conf)
DEV_SOURCES_DIR="${HOME}/sources"

# Parent directory of study projects (templates with the study profile; optional)
DEV_EDUCATION_DIR="${HOME}/education"
CONF
    echo "Created ${_DEV_CONFIG_FILE} with empty values."
    echo "Fill it in and re-run: $0"
    exit 1
fi

source "$_DEV_CONFIG_FILE"

_dev_missing=()
for _dev_var in "${_DEV_REQUIRED_VARS[@]}"; do
    if [[ -z "${!_dev_var:-}" ]]; then
        _dev_missing+=("$_dev_var")
    fi
done

if [[ ${#_dev_missing[@]} -gt 0 ]]; then
    echo "Error: ${_DEV_CONFIG_FILE} is missing values for: ${_dev_missing[*]}" >&2
    echo "Fill them in and re-run: $0" >&2
    exit 1
fi

echo "Config loaded: ${_DEV_CONFIG_FILE}"

# --------------------------------------------------------------------------
# Step 1/10: SSH keys
# --------------------------------------------------------------------------
_dev_step_header 1 10 "SSH keys for ${DEV_AUTOMATION_USER}"

mkdir -p "$_DEV_KEYS_DIR"
chmod 700 "$_DEV_KEYS_DIR"

readonly _DEV_SSH_KEY="${_DEV_KEYS_DIR}/id_ed25519_dev_automation"

if [[ -f "$_DEV_SSH_KEY" ]]; then
    echo "SSH key already exists: ${_DEV_SSH_KEY}"
else
    ssh-keygen -t ed25519 -C "$DEV_AUTOMATION_EMAIL" -f "$_DEV_SSH_KEY" -N ""
    echo "SSH key generated."
fi

# Verify SSH access — if not working, guide the user
_dev_ssh_output=$(ssh -F /dev/null -i "$_DEV_SSH_KEY" -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new -T git@github.com 2>&1) || true
if echo "$_dev_ssh_output" | grep -q "$DEV_AUTOMATION_USER"; then
    echo "SSH key already registered and working."
else
    echo "SSH key is not yet registered on GitHub. Add it now:"
    echo ""
    echo "  1. Log in to GitHub as: ${DEV_AUTOMATION_USER}"
    echo "  2. Go to: https://github.com/settings/ssh/new"
    echo "  3. Title: dev-sandbox"
    echo "  4. Key type: Authentication key"
    echo "  5. Paste this public key:"
    echo ""
    cat "${_DEV_SSH_KEY}.pub"
    echo ""
    read -rp "Press Enter after adding the key..."

    _dev_ssh_output=$(ssh -F /dev/null -i "$_DEV_SSH_KEY" -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new -T git@github.com 2>&1) || true
    if echo "$_dev_ssh_output" | grep -q "$DEV_AUTOMATION_USER"; then
        echo "SSH verification passed."
    else
        echo "Error: SSH key not recognized as ${DEV_AUTOMATION_USER}." >&2
        echo "Response: ${_dev_ssh_output}" >&2
        echo "Fix this before continuing." >&2
        exit 1
    fi
fi

# Container-only SSH key (for sshd access, NOT on GitHub)
readonly _DEV_CONTAINER_SSH_KEY="${_DEV_KEYS_DIR}/id_ed25519_container"
if [[ -f "$_DEV_CONTAINER_SSH_KEY" ]]; then
    echo "Container SSH key already exists."
else
    ssh-keygen -t ed25519 -C "dev-sandbox-container" -f "$_DEV_CONTAINER_SSH_KEY" -N ""
    echo "Container SSH key generated (not for GitHub — sshd access only)."
fi

# --------------------------------------------------------------------------
# Step 2/10: Fine-grained PAT for containers
# --------------------------------------------------------------------------
_dev_step_header 2 10 "Fine-grained PAT for containers"

readonly _DEV_CONTAINER_PAT_FILE="${_DEV_KEYS_DIR}/gh-pat-container"

if [[ -f "$_DEV_CONTAINER_PAT_FILE" ]]; then
    echo "Container PAT already stored: ${_DEV_CONTAINER_PAT_FILE}"
else
    echo "Create a fine-grained PAT for use INSIDE containers:"
    echo ""
    echo "  1. Log in to GitHub as: ${DEV_AUTOMATION_USER}"
    echo "  2. Go to: https://github.com/settings/personal-access-tokens/new"
    echo ""
    echo "  Settings:"
    echo "    Name:              dev-container-readonly"
    echo "    Expiration:        30 days (rotate periodically)"
    echo "    Repository access: Public repositories (read-only)"
    echo "    Permissions:"
    echo "      (none needed — public repo read is default)"
    echo ""
    read -rs -p "Paste the token here: " _dev_container_token
    echo ""

    if [[ -z "$_dev_container_token" ]]; then
        echo "Error: empty token" >&2
        exit 1
    fi

    echo "$_dev_container_token" > "$_DEV_CONTAINER_PAT_FILE"
    chmod 600 "$_DEV_CONTAINER_PAT_FILE"
    echo "Container PAT saved."
fi

echo "To rotate: replace ${_DEV_CONTAINER_PAT_FILE} with a new token."
echo "New containers will use the new token automatically."

# --------------------------------------------------------------------------
# Step 3/10: Bob Shell API key
# --------------------------------------------------------------------------
_dev_step_header 3 10 "Bob Shell API key"

readonly _DEV_BOB_KEY_FILE="${_DEV_KEYS_DIR}/ibm_bob_shell_api.key"

# Ensure the key file exists — prompt for the key only when it is missing.
if [[ ! -f "$_DEV_BOB_KEY_FILE" ]]; then
    echo "Create a Bob Shell API key:"
    echo ""
    echo "  1. Go to: https://bob.ibm.com"
    echo "  2. Open your subscription instance"
    echo "  3. Create an API key with scope: Inference"
    echo "  4. Copy the key value (you won't see it again)"
    echo ""
    read -rs -p "Paste the API key here: " _dev_bob_key
    echo ""

    if [[ -z "$_dev_bob_key" ]]; then
        echo "Error: empty key" >&2
        exit 1
    fi

    echo "$_dev_bob_key" > "$_DEV_BOB_KEY_FILE"
    sudo chown root:root "$_DEV_BOB_KEY_FILE"
    sudo chmod 600 "$_DEV_BOB_KEY_FILE"
    echo "Key saved to ${_DEV_BOB_KEY_FILE} (root-only)."
fi

# (Re)create the podman secret from the file whenever they differ, so rotating a
# key is just "replace ${_DEV_BOB_KEY_FILE} + re-run dev install".
_dev_sync_bob_secret "$_DEV_BOB_KEY_FILE"

# --------------------------------------------------------------------------
# Step 4/10: System packages
# --------------------------------------------------------------------------
_dev_step_header 4 10 "System packages"

_dev_pkgs_needed=()
for _dev_pkg in libkrun crun-krun python3-google-auth python3-requests passt bubblewrap; do
    if ! rpm -q "$_dev_pkg" &>/dev/null; then
        _dev_pkgs_needed+=("$_dev_pkg")
    fi
done

if [[ ${#_dev_pkgs_needed[@]} -eq 0 ]]; then
    echo "All required packages already installed."
else
    echo "Installing: ${_dev_pkgs_needed[*]}"
    sudo dnf install -y "${_dev_pkgs_needed[@]}"
fi

# --------------------------------------------------------------------------
# Step 5/10: Firewall — block proxy port from external network
# --------------------------------------------------------------------------
_dev_step_header 5 10 "Firewall rule for proxy port"

# The range is defined once, in dev-common.sh (DEV_PROXY_PORTS from config.local).
read -r _DEV_FW_PORT_START _DEV_FW_PORT_END < <(
    source "${_DEV_BASE_DIR}/scripts/dev-common.sh" \
        && echo "$DEV_PROXY_BASE_PORT $(( DEV_PROXY_BASE_PORT + DEV_PROXY_PORT_COUNT - 1 ))"
) || { echo "Error: could not read the proxy port range from scripts/dev-common.sh" >&2; exit 1; }
readonly _DEV_FW_RULE_V4="rule priority=\"-1\" family=\"ipv4\" port port=\"${_DEV_FW_PORT_START}-${_DEV_FW_PORT_END}\" protocol=\"tcp\" reject"
readonly _DEV_FW_RULE_V6="rule priority=\"-1\" family=\"ipv6\" port port=\"${_DEV_FW_PORT_START}-${_DEV_FW_PORT_END}\" protocol=\"tcp\" reject"

# Rules of an earlier range (DEV_PROXY_PORTS changed) are replaced, not kept.
while read -r _dev_fw_old; do
    [[ "$_dev_fw_old" =~ port\ port=\"([0-9]+-[0-9]+)\" ]] || continue
    [[ "${BASH_REMATCH[1]}" != "${_DEV_FW_PORT_START}-${_DEV_FW_PORT_END}" ]] || continue
    echo "Removing rule of a previous port range: ${_dev_fw_old}"
    sudo firewall-cmd --remove-rich-rule="$_dev_fw_old" --permanent
done < <(firewall-cmd --list-rich-rules --permanent 2>/dev/null \
    | grep -F "port port=\"${_DEV_FW_PORT_START}-" | grep -F ' reject')

for _dev_fw_rule in "$_DEV_FW_RULE_V4" "$_DEV_FW_RULE_V6"; do
    if ! firewall-cmd --query-rich-rule="$_dev_fw_rule" --permanent &>/dev/null; then
        sudo firewall-cmd --add-rich-rule="$_dev_fw_rule" --permanent
    fi
done
sudo firewall-cmd --reload

if ! firewall-cmd --query-rich-rule="$_DEV_FW_RULE_V4" --permanent &>/dev/null; then
    echo "Error: firewall rule not active. Proxy port 9222 is exposed to the local network." >&2
    exit 1
fi
echo "Firewall rules verified (IPv4 + IPv6)."

# --------------------------------------------------------------------------
# Step 6/11: Raise host nofile limit for krun/virtiofsd
# --------------------------------------------------------------------------
_dev_step_header 6 11 "Host nofile limit for krun/virtiofsd"

readonly _DEV_NOFILE_CONF="/etc/security/limits.d/91-dev-sandbox.conf"
readonly _DEV_NOFILE_LIMIT=4194304

if [[ -f "$_DEV_NOFILE_CONF" ]] && grep -q "$_DEV_NOFILE_LIMIT" "$_DEV_NOFILE_CONF"; then
    echo "nofile limit already configured."
else
    sudo tee "$_DEV_NOFILE_CONF" > /dev/null <<LIMITS
# krun/virtiofsd holds a host FD per cached guest inode.
# Traversing large codebases (50K+ files) exhausts the default 524288 limit.
${USER} soft nofile ${_DEV_NOFILE_LIMIT}
${USER} hard nofile ${_DEV_NOFILE_LIMIT}
LIMITS
    echo "Set nofile limit to ${_DEV_NOFILE_LIMIT} for ${USER}."
    echo "NOTE: log out and back in (or reboot) for the new limit to take effect."
fi

# --------------------------------------------------------------------------
# Step 7/11: Register krun runtime
# --------------------------------------------------------------------------
_dev_step_header 7 11 "Register krun runtime"

readonly _DEV_CONTAINERS_CONF="${HOME}/.config/containers/containers.conf"

if [[ -f "$_DEV_CONTAINERS_CONF" ]] && grep -q 'krun' "$_DEV_CONTAINERS_CONF"; then
    echo "krun runtime already registered."
else
    mkdir -p "$(dirname "$_DEV_CONTAINERS_CONF")"
    if [[ -f "$_DEV_CONTAINERS_CONF" ]]; then
        if ! grep -q '\[engine\.runtimes\]' "$_DEV_CONTAINERS_CONF" 2>/dev/null; then
            printf '\n[engine.runtimes]\nkrun = ["/usr/bin/crun-krun"]\n' >> "$_DEV_CONTAINERS_CONF"
        else
            sed -i '/\[engine\.runtimes\]/a krun = ["/usr/bin/crun-krun"]' "$_DEV_CONTAINERS_CONF"
        fi
    else
        cat > "$_DEV_CONTAINERS_CONF" <<'CONF'
[engine.runtimes]
krun = ["/usr/bin/crun-krun"]
CONF
    fi
    echo "Registered krun runtime."
fi

echo "Verifying krun runtime..."
if podman run --runtime=krun --rm fedora:44 echo "krun: OK" 2>/dev/null; then
    echo "krun verification passed."
else
    echo "WARNING: krun verification failed. You may need to reboot or check /dev/kvm permissions."
fi

# --------------------------------------------------------------------------
# Step 8/11: GHCR auth + image pull
# --------------------------------------------------------------------------
_dev_step_header 8 11 "GHCR authentication and image pull"

source "$(dirname "$0")/dev-common.sh"
_dev_ensure_ghcr_auth
echo "GHCR authentication OK."

# Private per-PR review store on your account. dev review carries review notes
# across a PR's pushes by storing them here; dev delete pushes to it and dev sync
# prunes it. Host-side only — the container and proxy never touch it. See README.
case "$(_dev_reviews_ensure_repo)" in
    exists)  echo "Review store repo already exists: ${DEV_GHCR_USER}/${DEV_REVIEWS_REPO}" ;;
    created) echo "Created private review store repo: ${DEV_GHCR_USER}/${DEV_REVIEWS_REPO}" ;;
    *)       echo "WARNING: could not create ${DEV_GHCR_USER}/${DEV_REVIEWS_REPO} — create it manually and keep it private." >&2 ;;
esac

# Private per-container agent-state store on your account. dev delete/see/recreate
# push the agents' session state (transcripts, to-dos, memory) here so a deleted
# container's work is recoverable; dev sync prunes it. Host-side only — the
# container and proxy never touch it. See README.
case "$(_dev_agentstate_ensure_repo)" in
    exists)  echo "Agent-state store repo already exists: ${DEV_GHCR_USER}/${DEV_AGENT_STATE_REPO}" ;;
    created) echo "Created private agent-state store repo: ${DEV_GHCR_USER}/${DEV_AGENT_STATE_REPO}" ;;
    *)       echo "WARNING: could not create ${DEV_GHCR_USER}/${DEV_AGENT_STATE_REPO} — create it manually and keep it private." >&2 ;;
esac

echo "Pulling dev image (first time may take a few minutes)..."
podman pull --policy missing "$DEV_IMAGE"
echo "Dev image ready."

# --------------------------------------------------------------------------
# Step 9/11: Shell integration
# --------------------------------------------------------------------------
_dev_step_header 9 11 "Shell integration"

# ~/.bashrc only sources scripts/dev-shell-init.sh; the dev command and its tab
# completion live in the repo, so updates never require editing ~/.bashrc again.
readonly _DEV_SHELL_LINE="source ${_DEV_BASE_DIR}/scripts/dev-shell-init.sh"

if grep -qF 'scripts/dev-shell-init.sh' "${HOME}/.bashrc" 2>/dev/null; then
    echo "Shell integration already present in ~/.bashrc."
else
    printf '\n# Dev sandbox CLI (dev command + tab completion)\n%s\n' "$_DEV_SHELL_LINE" >> "${HOME}/.bashrc"
    echo "Added to ~/.bashrc: ${_DEV_SHELL_LINE}"
fi


# SSH config Include for container access (dev enter, dev see, dev cp)
# Uses wildcard in tmpfs — silently ignored when no containers exist, wiped on reboot
if ! grep -qF 'dev-sandbox-ssh' "${HOME}/.ssh/config" 2>/dev/null; then
    sed -i "1i Include /run/user/$(id -u)/dev-sandbox-ssh*.conf" "${HOME}/.ssh/config"
    echo "SSH config Include added."
else
    echo "SSH config Include already present."
fi

# --------------------------------------------------------------------------
# Step 10/11: Sources directory
# --------------------------------------------------------------------------
_dev_step_header 10 11 "Sources directory"

if [[ ! -d "$DEV_SOURCES_DIR" ]]; then
    mkdir -p "$DEV_SOURCES_DIR"
    echo "Created ${DEV_SOURCES_DIR}"
else
    echo "Sources directory exists: ${DEV_SOURCES_DIR}"
fi

# --------------------------------------------------------------------------
# Step 11/11: Systemd user service for login-time image pull
# --------------------------------------------------------------------------
_dev_step_header 11 11 "Systemd user service for login-time image pull"

readonly _DEV_SERVICE_DIR="${HOME}/.config/systemd/user"
readonly _DEV_SERVICE_FILE="${_DEV_SERVICE_DIR}/dev-pull.service"

mkdir -p "$_DEV_SERVICE_DIR"
cat > "$_DEV_SERVICE_FILE" <<UNIT
[Unit]
Description=Dev sandbox sync (pull images + prune branches)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=${_DEV_BASE_DIR}/scripts/dev-sync.sh

[Install]
WantedBy=default.target
UNIT

cat > "${_DEV_SERVICE_DIR}/dev-digest.service" <<UNIT
[Unit]
Description=Dev sandbox daily digest — GitHub + Zulip (fetch + summarize + render)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
# The pull may trigger a dropped digest.yml run and wait for it (plus the passt
# reachability gate), so allow well beyond the systemd default; the waits are
# themselves bounded (DEV_DIGEST_* budgets), and it stays a one-shot per login.
TimeoutStartSec=1800
ExecStart=${_DEV_BASE_DIR}/scripts/dev-news.sh pull
UNIT

# Runs a couple of minutes after login, so the sandbox VM's guest->host (passt)
# network has settled: the digest is the only container that boots right at login,
# when passt is still unreliable. OnStartupSec is relative to the user manager
# start (login). The pull also has an in-pipeline reachability gate as a backstop.
cat > "${_DEV_SERVICE_DIR}/dev-digest.timer" <<UNIT
[Unit]
Description=Run the dev sandbox digest shortly after login

[Timer]
OnStartupSec=2min
Unit=dev-digest.service

[Install]
WantedBy=timers.target
UNIT

systemctl --user daemon-reload
systemctl --user enable dev-pull.service
systemctl --user enable dev-digest.timer
echo "Enabled dev-pull.service (runs on graphical login — executes dev sync)."
echo "Enabled dev-digest.timer (runs the daily GitHub + Zulip digest ~2 min after login)."
echo "Logs: journalctl --user -u dev-pull ; journalctl --user -u dev-digest"

echo ""
echo "=== Setup complete ==="
echo ""
echo "Next steps:"
echo "  1. source ~/.bashrc   (or open a new terminal) — loads the dev command and tab completion"
echo "  2. dev list            (should show no containers)"
echo "  3. dev new my-sandbox  (create your first container)"
echo ""

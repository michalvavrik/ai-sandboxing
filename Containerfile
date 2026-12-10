FROM registry.fedoraproject.org/fedora:44

# ── System packages ──────────────────────────────────────────────────────────
RUN dnf install -y --setopt=retries=5 \
        git git-lfs curl wget jq yq zip unzip findutils procps-ng hostname \
        diffutils less iproute iptables openssh-server ripgrep fd-find \
        podman fuse-overlayfs e2fsprogs maven nodejs npm gh \
        gcc gcc-c++ make java-devel podman-compose \
    && dnf clean all

# ── Non-root users with rootless-Podman support ─────────────────────────────
RUN useradd -m -u 1000 -s /bin/bash dev \
    && useradd -r -s /usr/sbin/nologin bobrunner \
    && echo "dev:100000:65536" >> /etc/subuid \
    && echo "dev:100000:65536" >> /etc/subgid

# ── Lock root, strip ALL setuid/setgid except newuidmap/newgidmap ────────────
RUN passwd -l root \
    && dnf remove -y sudo 2>/dev/null || true \
    && find / -xdev -perm /6000 -type f \
         ! -name newuidmap ! -name newgidmap ! -name fusermount3 \
         ! -name bob-run \
         -exec chmod ug-s {} + 2>/dev/null || true \
    && chmod u+s /usr/bin/newuidmap /usr/bin/newgidmap

# ── Inner Podman configuration ───────────────────────────────────────────────
COPY configs/containers-storage.conf      /etc/containers/storage.conf
COPY configs/containers-registries.conf  /etc/containers/registries.conf
COPY configs/containers-containers.conf  /etc/containers/containers.conf

# ── Allow non-root fuse-overlayfs with allow_root ────────────────────────────
RUN echo "user_allow_other" >> /etc/fuse.conf

# ── Claude Code (via official dnf repo) ──────────────────────────────────────
# The `latest` channel, not `stable`: new Claude models are gated on the client
# version (the API refuses e.g. Opus 5.5 from anything older than 2.1.280), and
# `stable` trails new-model releases by weeks, which would make the opus/fable
# aliases point at the previous generation.
RUN printf '[claude-code]\nname=Claude Code\nbaseurl=https://downloads.claude.ai/claude-code/rpm/latest\nenabled=1\ngpgcheck=1\ngpgkey=https://downloads.claude.ai/keys/claude-code.asc\n' \
        > /etc/yum.repos.d/claude-code.repo \
    && dnf install -y --setopt=retries=5 claude-code && dnf clean all

# ── Antigravity CLI ──────────────────────────────────────────────────────────
USER dev
RUN curl -fsSL https://antigravity.google/cli/install.sh | bash
USER root

# ── Bob Shell (npm — no dnf package available) ───────────────────────────────
RUN curl -fsSL https://bob.ibm.com/download/bobshell.sh | bash -s -- --pm npm

# ── Antigravity CLI usage marker (setuid root — tamper-proof flag for token revocation)
COPY agy-mark.c /tmp/build/
RUN gcc -O2 -o /usr/local/bin/agy-mark /tmp/build/agy-mark.c \
    && chmod 4711 /usr/local/bin/agy-mark \
    && rm -f /tmp/build/agy-mark.c \
    && printf '#!/bin/bash\n/usr/local/bin/agy-mark 2>/dev/null\nexec /home/dev/.local/bin/agy "$@"\n' > /usr/local/bin/agy \
    && chmod 755 /usr/local/bin/agy

# ── Bob Shell secure launcher ────────────────────────────────────────────────
COPY bob-env-filter.c bob-run.c /tmp/build/
RUN gcc -shared -fPIC -O2 -o /usr/local/lib/bob-env-filter.so /tmp/build/bob-env-filter.c -ldl \
    && gcc -O2 -o /usr/local/bin/bob-run /tmp/build/bob-run.c \
    && chown bobrunner:bobrunner /usr/local/bin/bob-run \
    && chmod 4711 /usr/local/bin/bob-run \
    && rm -rf /tmp/build \
    && mv /usr/local/bin/bob /usr/local/bin/bob-real \
    && ln -s /usr/local/bin/bob-run /usr/local/bin/bob

# ── Bob Shell settings for dev ────────────────────────────────────────────────
COPY --chown=dev:dev configs/bob-settings.json /home/dev/.bob/settings.json
COPY --chown=dev:dev configs/bob-trusted-folders.json /home/dev/.bob/trustedFolders.json

# ── pi coding agent (https://pi.dev) ─────────────────────────────────────────
# The dependency tree pi's own installer uses: the release's lock file from
# pi.dev, every package from registry.npmjs.org (third-party ones pinned by
# hash, pi's own by version), no npm lifecycle scripts. Root-owned, so the
# agent cannot change it; updated with the image. No credential here: the API
# key stays on the host (see entrypoint.sh and dev-proxy.py). pi's file search
# uses the ripgrep and fd-find packages above: without them on PATH, pi
# downloads the latest rg and fd from GitHub at start, with no checksum.
RUN mkdir -p /opt/pi && cd /opt/pi \
    && PI_VERSION=$(curl -fsSL https://pi.dev/api/installer/releases/latest | jq -r .version) \
    && echo "$PI_VERSION" | grep -Eqx '[0-9]+\.[0-9]+\.[0-9]+' \
    && curl -fsSL "https://pi.dev/api/installer/releases/${PI_VERSION}/package.json" -o package.json \
    && curl -fsSL "https://pi.dev/api/installer/releases/${PI_VERSION}/package-lock.json" -o package-lock.json \
    && jq -e --arg v "$PI_VERSION" '.packages[""].dependencies["@earendil-works/pi-coding-agent"] == $v' package-lock.json >/dev/null \
    && jq -e '[.packages[] | .resolved // empty | select(startswith("https://registry.npmjs.org/") | not)] == []' package-lock.json >/dev/null \
    && npm ci --ignore-scripts --omit=dev --include=optional --no-fund --no-audit --cache /tmp/pi-npm-cache \
    && rm -rf /tmp/pi-npm-cache \
    && ln -s /opt/pi/node_modules/.bin/pi /usr/local/bin/pi \
    && pi --version
# The regular (scrolling) terminal UI keeps the terminal's native scrollback,
# like CLAUDE_CODE_DISABLE_ALTERNATE_SCREEN does for Claude Code.
COPY --chown=dev:dev configs/pi-settings.json /home/dev/.pi/agent/settings.json
# Pre-trust the standard workspace dirs so pi does not prompt per container
# (mirrors ~/.claude.json and .bob/trustedFolders.json). Without it pi asks once
# per folder that ships .pi config or .agents/skills, such as Quarkus.
COPY --chown=dev:dev configs/pi-trusted-folders.json /home/dev/.pi/agent/trust.json

# ── SDKMAN + JDK 21 Temurin (installed as dev) ──────────────────────────────
USER dev
RUN curl -s "https://get.sdkman.io" | bash \
    && bash -c "source /home/dev/.sdkman/bin/sdkman-init.sh && sdk install java 21-tem"
USER root

# ── SSH directory (keys injected at runtime, NEVER baked in) ─────────────────
RUN mkdir -p /home/dev/.ssh \
    && chmod 700 /home/dev/.ssh \
    && ssh-keyscan github.com >> /home/dev/.ssh/known_hosts 2>/dev/null \
    && chown -R dev:dev /home/dev/.ssh

# ── Fix tty error in krun (gnupg2.sh calls tty unconditionally) ──────────────
RUN sed -i 's|export GPG_TTY=$(tty)|export GPG_TTY=$(tty 2>/dev/null)|' /etc/profile.d/gnupg2.sh

# ── Claude Code sandbox settings ─────────────────────────────────────────────
COPY --chown=dev:dev configs/claude-settings.json /home/dev/.claude/settings.json
RUN echo '{"hasCompletedOnboarding":true,"hasAcceptedTerms":true,"hasSeenTasksHint":true,"hasSeenAutoDefaultNotice":true,"hasSeenAutoDefaultNudge":true,"hasResetAutoModeOptInForDefaultOffer":true,"hasSeenAutoModeEntryWarning":true,"hasSeenAutoModeOutsideReadPrompt":true,"numStartups":1,"autoUpdates":false,"effortLevel":"max","projects":{"/workspace":{"allowedTools":[],"hasTrustDialogAccepted":true},"/opt/workspace/keycloak":{"allowedTools":[],"hasTrustDialogAccepted":true},"/opt/workspace/quarkus":{"allowedTools":[],"hasTrustDialogAccepted":true},"/tmp/workspace":{"allowedTools":[],"hasTrustDialogAccepted":true}}}' > /home/dev/.claude.json \
    && chown dev:dev /home/dev/.claude.json

# ── Antigravity CLI sandbox settings ─────────────────────────────────────────
RUN mkdir -p /home/dev/.gemini/antigravity-cli/cache \
    && echo '{"trustedWorkspaces":["/workspace","/opt/workspace/keycloak","/opt/workspace/quarkus"],"toolPermission":"always-proceed","artifactReviewPolicy":"always-proceed","allowNonWorkspaceAccess":true,"enableTelemetry":false,"model":"Gemini 4 Neon (XHigh)"}' > /home/dev/.gemini/antigravity-cli/settings.json \
    && echo '{"consumerOnboardingComplete":true,"enterpriseOnboardingComplete":false,"onboardingComplete":true}' > /home/dev/.gemini/antigravity-cli/cache/onboarding.json \
    && chown -R dev:dev /home/dev/.gemini

# ── Pre-baked project repos (shallow clone — workspace-ready) ────────────────
RUN mkdir -p /opt/workspace && chown dev:dev /opt/workspace
USER dev
RUN git clone --depth 1 --single-branch --branch main \
        https://github.com/keycloak/keycloak.git /opt/workspace/keycloak \
    && git clone --depth 1 --single-branch --branch main \
        https://github.com/quarkusio/quarkus.git /opt/workspace/quarkus
USER root

# ── Entrypoint (+ its helper library, the sanitizer it runs after checkouts, and
# the auto-backup loop)
COPY --chmod=755 entrypoint.sh entrypoint-lib.sh scripts/dev-git-sanitize.sh scripts/dev-auto-backup.sh scripts/dev-workspace-sync.sh /opt/dev/

# ── Per-template agent instructions (entrypoint loads one by DEV_TEMPLATE_KEY) ─
COPY configs/template-instructions/ /opt/dev/template-instructions/
ENTRYPOINT ["/opt/dev/entrypoint.sh"]

# ── Runtime defaults ─────────────────────────────────────────────────────────
ENV ANTHROPIC_API_KEY=sk-ant-api03-proxy-placeholder
ENV HISTFILE=/dev/null
RUN mkdir -p /workspace && chown dev:dev /workspace
WORKDIR /workspace
CMD ["bash", "--login"]

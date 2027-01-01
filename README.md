# Dev Sandbox

This is imperfect AI sandboxing CLI tool good enough for my use cases. It is fast enough so that using it doesn't slow me down, but it is not intended for general use.

I know or guess (most) of its security limitations or false senses of safety and avoid taking risks in that areas. The idea here is that I don't have to learn better tools (like https://github.com/NVIDIA/OpenShell/, https://github.com/Sanne/incus-spawn) and I still get 99 % of what I do daily without risking my agents will affect my host environment.

This tool is (and will be even more) customized to automate my workflow and limit any repeated tasks.

## About this tool

Ephemeral, microVM-isolated dev containers for AI-assisted development. Each container runs in a krun microVM (KVM-backed), gets its own kernel, and has no access to your host filesystem or services. The container image ships a Java toolchain. The template's `profiles` field controls runtime behavior (Maven cache, study projects).

## Security model

- **krun microVM** — hardware-isolated guest kernel
- **Non-root agent** — Claude Code, Bob Shell, Antigravity CLI and pi run as unprivileged `dev` user, cannot modify iptables or escalate
- **Host-side proxy** — the Claude subscription token, the Anthropic API key for pi and Google Vertex AI credentials stay on the host; git push is bridged from container HTTP to GitHub SSH using the host's SSH key
- **pi is opt-in per container** — the API key is billed per token, so only a container created with `--pi` can use it through the proxy, and only for the Messages, token-counting and Models endpoints. See [pi with an Anthropic API key](#pi-with-an-anthropic-api-key)
- **Credential-free image** — only a read-only GitHub token, a container-only SSH key, and a Bob Shell API key are injected at runtime
- **No write credentials in container** — git push goes through the host proxy which adds auth; container has zero GitHub write access
- **Antigravity CLI OAuth tokens are exposed to the agent** — stored in plaintext on the container filesystem, readable by model-invoked tool calls. `dev delete` revokes the token automatically via Google's revocation endpoint. A setuid `agy-mark` binary writes a root-owned flag (`/mnt/bounded/agy-used`) on first launch — the agent cannot delete it, so `dev delete` reliably detects usage even if the agent deleted the token file (warns with manual revocation URL). The token is read from the bounded disk image via `debugfs` on the host — no VM restart needed
- **Per-container branch + repo isolation** — each container gets a unique proxy port (9223+), locked by nftables. The proxy only allows `git push` to `dev-auto/<container-name>` and sub-branches, and only on that container's own fork repo. The agent cannot push to other containers' branches, to any other repo the automation key can reach, or to upstream branches. Port assignment survives container stop/start; released on `dev delete`
- **Read-only GitHub token** — for `gh` CLI rate limits on public repos; cannot write to any repo
- **Bob Shell API key isolation** — the API key is never in the `dev` user's environment; a setuid launcher reads it from a protected file, `LD_PRELOAD` strips it from subprocess environments, and `PR_SET_DUMPABLE=0` blocks `/proc` inspection
- **Per-container disk caps** — each container gets two bounded ext4 loopback files on the host: one for workspace/builds (default 15–30 GiB), one for inner Testcontainers images (6 GiB). Both are locked (`root:600`) inside the VM so the agent can't extend them. Filling one doesn't corrupt the other. The container refuses to start if either disk image is missing. Cleaned up automatically by `dev delete`; orphans from raw `podman rm` are pruned on the next delete. **Caveats:** (1) caps cover `/workspace`, `/home/dev`, `/tmp`, `/var`, and inner podman storage — remaining system paths (`/etc`, `/opt`) are `root:755` so the `dev` user cannot write there without root escalation; (2) caps rely on the agent not escalating to real VM root — the attack surface is three setuid binaries (`newuidmap`, `newgidmap`, `fusermount3`); a CVE in any would let the agent unlock the files. Even then, the KVM boundary still contains the agent
- **Rootless inner Podman** — Testcontainers runs via rootless Podman inside the VM. User-namespace isolation prevents the agent from reading root-owned files, modifying nftables, or escalating privileges — even with `--privileged --net=host` on inner containers. The `/workspace` overlay (and only that mount) is mounted with `allow_other` so inner containers can bind-mount files from it; FUSE would otherwise admit only the mounting uid. Mode bits still apply, and this exposes the agent's own files to processes the agent spawns — nothing outside `/workspace` and no credential is affected
- **Host-side FD limit** — `dev install` raises the host user's nofile limit to 4M and each container sets `--ulimit nofile=4194304` on the krun host process, because virtiofsd holds a host FD per cached guest inode. This affects all processes of the host user, not just containers. At worst case (~1-2 GB host kernel memory per container), running many containers simultaneously could pressure the host's system-wide file table. A dedicated system user for running containers would isolate this (planned for future)
- **Guest firewall (fail-closed)** — nftables rules restrict outbound traffic to DNS, the auth proxy, and HTTPS (port 443); all other outbound is dropped, loopback is open for test servers. The firewall only works with passt (a real interface — under TSI egress bypasses netfilter), so the container **refuses to start** unless passt's default route is up and the ruleset applies atomically; it never runs the agent believing it is confined when it is not
- **Proxy firewall** — the host proxy binds to `0.0.0.0` (required — `127.0.0.1` is unreachable from krun/passt microVMs). A firewalld rule blocks external access to the proxy port (configured by install script)
- **No browsers** — the proxy refuses every request that carries `Origin` or `Sec-Fetch-Site`. Only web browsers send them: `Origin` with every request except GET and HEAD, `Sec-Fetch-Site` with every request in Chrome, Firefox and Safari. Without that, a web page open in a browser on the host could send the proxy requests without asking, for example a push through the git bridge, also by DNS rebinding. Claude Code, pi, git and curl send neither header. Node's `fetch`, which pi uses, adds `Sec-Fetch-Mode`, so that header is not refused. Software on the host that is not a browser can still reach the ports, such as another OS user or a container you run on the host outside `dev`
- **Sandboxed proxy** — `dev-proxy.py` holds the real credentials and parses untrusted guest traffic, so it runs in a bubblewrap jail (tmpfs `$HOME`) that exposes only its script, the three keys it uses (not the rest of `keys/`), the gcloud ADC and `~/.claude.json`, the runtime dir, and the network — a compromise can't read the rest of `$HOME` or the other keys. Fail-closed: without `bwrap` the proxy refuses to start (it is installed by `dev install`). The jail gets the key files that exist when the proxy starts. Rewriting, emptying or deleting a key file takes effect at the next request. A key file created later, or moved over the old one (`mv`), needs a proxy restart, and requests that need it fail until then. A new `dev-proxy.py` needs a restart too. `dev` commands warn while the running proxy is older than any of these files
- **Proxy lifetime** — the proxy runs only while a dev container needs it. `dev` starts it before it starts a container, and stops it when the last running dev container stops through `dev`: you leave its console, `dev see`, `dev cp` or `dev review` stop a container they started, or `dev delete` removes it. A container that stops any other way, such as a closed terminal window, leaves the proxy running until the next of these. A `dev` command about to start a container takes a lease on the proxy for it (`/run/user/<uid>/dev-proxy-leases/<name>`), so that a container stopping in another terminal cannot stop the proxy under it. A lease of a container that does not run counts for 5 minutes. Taking a lease and stopping the proxy share a lock
- **MCP whitelist** — only explicitly whitelisted MCP servers are proxied into containers (see `MCP_WHITELIST` in `scripts/dev-proxy.py`)
- **Selective key mounting** — only specific key files are mounted into containers (container SSH pubkey, read-only GitHub PAT); host-only keys like `id_ed25519_dev_automation` never enter containers. The Bob API key is injected via `podman secret` (never volume-mounted)


## Prerequisites

- Clone this repo to `~/sandboxing`: `git clone git@github.com:michalvavrik/ai-sandboxing.git ~/sandboxing`

## Configuration

All machine-specific values live in `config.local` (gitignored). The install script creates a template on first run — fill it in before proceeding:

| Variable               | Purpose                                       |
|------------------------|-----------------------------------------------|
| `DEV_AUTOMATION_USER`  | GitHub account for the automation agent       |
| `DEV_AUTOMATION_EMAIL` | Git commit email inside containers            |
| `DEV_AUTOMATION_NAME`  | Git commit author name inside containers      |
| `DEV_GHCR_USER`        | GitHub username for GHCR image pulls, branch backups and `dev merge -p` / `dev squash -p` |
| `DEV_IMAGE`            | Container image to pull and run               |
| `DEV_SOURCES_DIR`      | Parent directory for project source checkouts |
| `DEV_EDUCATION_DIR`    | Parent directory of [study projects](#study-projects) (optional, default `~/education`) |
| `DEV_PROXY_PORTS`      | Number of proxy ports (default 9, = 8 container slots). Re-run `dev install` after changing it: it rewrites the firewall rule for the range, and a port the host firewall does not reject from the network is never assigned to a container |
| `DEV_AUTH_METHOD`      | Claude Code auth for new containers: `api-key` (default, Claude subscription) or `vertex`. See [Claude auth and models](#claude-auth-and-models) |
| `DEV_SUBSCRIPTION_MODEL` | Default Claude model in `api-key` containers (default `opus` = latest Opus) |
| `DEV_PI`               | `on` lets new containers use pi with the Anthropic API key, as if created with `--pi` (default `off`). See [pi with an Anthropic API key](#pi-with-an-anthropic-api-key) |
| `DEV_VERTEX_OPUS_MODEL`, `DEV_VERTEX_FABLE_MODEL` | What `opus` / `fable` mean in `vertex` containers (opus defaults to the model in `configs/claude-settings.json`; fable has no default, so Fable is skipped on Vertex unless set) |
| `DEV_AGY_FLASH_MODEL`, `DEV_AGY_PRO_MODEL`, `DEV_AGY_CARBON_MODEL`, `DEV_AGY_CLAUDE_MODEL` | Pin the Antigravity model ids behind `flash` / `pro` / `carbon` / `opus` (default: the newest Gemini Hydrogen, Gemini Neon, Gemini Carbon and Claude Opus listed by `agy models`, at the highest effort listed) |
| `DEV_LOOP_NORMAL`, `DEV_LOOP_BEST`, `DEV_LOOP_ALL` | Override the review loop profiles (comma-separated reviewer lists) |

Project-specific source dirs in `configs/project-templates.conf` are relative to `DEV_SOURCES_DIR` (those of study projects to `DEV_EDUCATION_DIR`).

Per-template agent instructions are optional. A static Markdown file at `configs/template-instructions/<org>/<repo>.md` is appended to the in-container agent instructions (`CLAUDE.md` / `AGENTS.md` / `GEMINI.md`) for that template, with its own `##` headings. It is baked into the image, so a new file or an edit takes effect after the next image build. Quarkus uses this to tell agents that native image builds run here; Keycloak for its `spotless:apply` rule.

### Background sync

A systemd user service (`dev-pull.service`) runs on graphical login and executes `dev sync`, which:
1. Pulls newer container images for all language variants
2. Fetches latest sources for all template projects under `DEV_SOURCES_DIR`
3. Prunes dead branches on the host and on the automation fork (see [Branch lifecycle](#branch-lifecycle) below)

This means `dev new` never waits for a pull — it uses whatever image and source are already local.
Run `dev sync` manually to force an immediate update and branch cleanup.

## Setup

```bash
~/sandboxing/scripts/dev-install.sh
source ~/.bashrc
```

The install script adds one line to `~/.bashrc` — `source ~/sandboxing/scripts/dev-shell-init.sh` — which defines the `dev` command and its tab completion. Both live in the repo, so `git pull` updates them; `~/.bashrc` never needs editing again.

The install script walks you through each step. Manual actions required (browser):
1. Add SSH key to GitHub (must be a different GitHub account than you use for your own work)
2. Create a short-lived fine-grained read-only PAT for public repos (used inside containers for `gh` CLI rate limits)
3. Create a Bob Shell API key at [bob.ibm.com](https://bob.ibm.com) with scope: Inference

The install script also configures a firewall rule to block external access to the proxy port (`0.0.0.0` binding is required — `127.0.0.1` is unreachable from krun/passt microVMs due to crun passing `--no-map-gw` to passt).

## Usage

```bash
dev new fix-auth           # create container, enter it (detects project from cwd)
dev new fix-auth --pi      # same, and pi may use the Anthropic API key there (also dev . --pi, dev <url> --pi)
dev enter fix-auth         # (re-)enter an existing container, starting it if stopped
dev recreate fix-auth      # fresh container from the current image; keeps workspace, branches, agents' sessions
dev delete fix-auth        # save workspace to dev-auto/<name>/main, then remove (--dont-sync to skip)
dev see fix-auth           # fetch the container's workspace, check out dev-auto/<name>/main on the host
dev see -r 2               # same, then uncommit the last 2 commits for review (-r alone: 1)
dev show fix-auth          # push the host's current branch into the container (dev-auto/*, in-review/*)
dev merge                  # one new commit by you on in-review/<feature> from the last dev see (asks for the message)
dev merge -m "message"     # same, message given
dev squash                 # fold the last dev see into the HEAD commit of in-review/<feature>
dev squash -p              # same, then force-push in-review/<feature> to your fork (dev merge -p too)
dev cp ~/docs/analysis.md  # copy files/dirs into container's /tmp/workspace
dev cp --to /workspace f.patch # copy into a specific container directory
dev cpout pom.xml          # copy from container (relative to /workspace)
dev cpout /tmp/file.txt    # copy from container (absolute path)
dev cpout --to ~/review src # copy from container into a specific host directory
dev run ~/bin/setup.sh     # run a script of yours in container "setup", created if missing (see Running a script in a container)
dev run job.sh --then cpout out.txt --then delete # same, then dev subcommands for that container, in order
dev review fix-auth        # headless review in a named container — multi-model loop by default
dev review --loop=off      # old single-agent review (--agent=claude|bob|agy, --model=opus|fable|flash|pro|carbon)
dev review . --loop=best   # push the current project's branch first (like dev .), then a chosen loop profile
dev use fix-auth           # set current container without entering
dev list                   # show all dev containers
dev pull                   # pull newer images and fetch sources
dev sync                   # pull + prune dead branches (host and automation fork)

# From the current git project directory:
cd ~/sources/keycloak && dev .   # detect template, push local HEAD to container
cd ~/sources/keycloak && dev . --loop   # same, then run a review loop there instead of entering

# From a study directory (no git, see Study projects):
cd ~/education/psychology && dev .   # create or enter container psychology

# From a GitHub issue, PR, or branch URL:
dev https://github.com/keycloak/keycloak/issues/50167
dev https://github.com/keycloak/keycloak/pull/50801
dev https://github.com/your-user/keycloak-client/tree/my-branch
dev https://github.com/keycloak/keycloak/pull/50801 --loop        # set up the container and run the review loop
dev https://github.com/keycloak/keycloak/pull/50801 --loop=best   # opus, pro (Gemini Neon), fable

# Inside the container:
claude                     # start Claude Code (permissions bypassed via env var)
opus                       # Claude Code with the latest Opus  (= claude --model opus)
fable                      # Claude Code with the latest Fable (= claude --model fable)
claude-resume              # resume the Claude session of the last `dev review` (or the newest session)
claude-model fable         # make fable the default for `claude` and `dev review` (reset: claude-model reset)
bob                        # start Bob Shell (API key injected securely)
agy                        # start Antigravity CLI (Google Gemini models)
pi                         # start pi (containers created with --pi; the host proxy adds the API key)
```

The current container is remembered. Whatever a `dev` command worked with, created by `dev new`/`dev .`/`dev <url>`, named explicitly, or resolved from the cwd, becomes the target of the following `dev enter`, `dev see`, `dev cp`, `dev review` in that terminal. A failed command never clears it, and flags like `dev delete --dont-sync` are never mistaken for names.
A Ghostty split, tab or window takes over the current container of the terminal you open it from, so any number of terminals can work with different containers in the same directory. It does so once, when it opens. A container you switch to later in either terminal stays in that terminal. The container travels with the directory that Ghostty passes on, so this needs `split-inherit-working-directory`, `tab-inherit-working-directory` and `window-inherit-working-directory`, which Ghostty enables by default. `scripts/dev-pane.sh` describes how it works.
Any other new terminal falls back to the container used last in any terminal, so resuming work rarely needs `dev use`. Use `dev use <name>` to switch to a different one. `dev delete` clears the pointer so a new terminal never resumes a container that is gone.
The cwd still disambiguates by project. `cd ~/sources/quarkus && dev see` picks the quarkus container when exactly one matches, even from a brand-new terminal.

`dev see`, `dev show`, `dev merge` and `dev squash` change the checkout of the project's source directory, so they only run inside it (`~/sources/quarkus` for quarkus containers) and only for that project's containers: a container named on the command line or the remembered one is refused when it belongs to another project. Without a name they take the remembered container if it is the project's, else (`dev show`) the container the current branch maps to, else the project's only container — with two keycloak containers and one quarkus container, `cd ~/sources/quarkus && dev see` needs no name. Tab completion offers only the project's containers there. Containers of a project without a source directory are not bound to any directory.

## Development flow

The flow is always the same four commands; nothing rebases, nothing merges upstream, and nothing pushes to GitHub on your behalf unless you pass `-p`:

```
dev see      container → host     fetch the agent's workspace, check out dev-auto/<container>/main
dev show     host → container     push the host branch you are on into the container
dev merge    dev see → in-review  one new commit by you on in-review/<feature> (you type the message)
dev squash   dev see → in-review  fold the changes into the HEAD commit of in-review/<feature>
```

```bash
# 1. Work on an issue (or `dev new`, or `dev .` from a branch)
dev https://github.com/keycloak/keycloak/issues/53157     # container keycloak-53157

# 2. Agent works; review on the host
dev see                    # host is now on dev-auto/keycloak-53157/main — review in the IDE
dev show                   # edited something? push it back and let the agent continue
dev see                    # ...

# Review in parts: commit what you checked as "ok", the rest under any other title
dev see -r 2               # your "not-reviewed" commit and the agent's "WIP sync", staged
git commit -m ok -- src/A.java src/B.java
git commit -am not-reviewed
dev show                   # your consecutive "ok" commits become one

# 3. Looks good: make it your commit and open the PR
dev merge                  # editor opens for the message; creates in-review/53157, checks it out
git push -u michalvavrik in-review/53157
# open the PR from in-review/53157

# 4. Review comments: the agent works on top of the PR branch
git checkout in-review/53157 && dev show     # PR branch → container (commit messages are copied without issue links, see below)
# tell the agent what to change ...
dev see                    # review the result
dev squash                 # reviewers are fine with amending: fold into the PR commit
dev merge                  # reviewers want separate commits: new commit on top (asks for the message)
git push --force-with-lease michalvavrik in-review/53157     # or pass -p to dev squash / dev merge
```

### `dev see`

Commits whatever the container's workspace has (as the sandbox identity), pushes it to `dev-auto/<container>/main` on the automation fork, fetches it and checks it out in the project's source directory: the host branch and its working tree are then exactly the container's workspace. Commits are kept as they are, except that those made in the container lose issue links and co-authors (see [Commit messages and issue links](#commit-messages-and-issue-links)). Nothing of the host is carried over — if `dev-auto/<container>/main` had anything the container does not (commits of your own, uncommitted changes while it was checked out, which become a `WIP` commit first), that state is backed up to `dev-auto/<container>/backup-see/<timestamp>` on the automation fork and stays in the host's reflog. With uncommitted changes on any other branch `dev see` refuses to run (commit or stash them first); untracked files are left alone.

`dev see -r [N]` then uncommits the last N commits with `git reset --soft HEAD~N`. N is 1 when omitted. Their changes are staged for review, and the uncommitted commits are listed.

**Integrity check.** The container may only add commits on top of what `dev show` or `dev .` gave it. The host records that commit as `refs/dev-shown/<container>` in the source directory. `dev see` refuses the container's branch when one of those commits is gone or changed (amended, reordered, squashed, rebased or dropped). Upstream commits are not checked. It also refuses commits the container added in your name, meaning author and committer are both your `user.email`. A commit id is a hash of the commit and of all history below it, so no signatures are needed. When the check fails, nothing on the host changes. `--no-integrity` takes the branch anyway. Nothing is checked before the first `dev show` or `dev .`, or after a `dev <pr-url>` refresh, which replaces the branch with GitHub's.

### `dev show`

Pushes the host's current branch into the container, from any branch that belongs to the container: `dev-auto/<container>/main`, `in-review/<feature>` or the branch the container was created from. Uncommitted changes are committed first (`sync from host`). Everything the container's workspace has, committed or not, is backed up to `dev-auto/<container>/backup-show/<timestamp>` and then replaced: afterwards the container's checkout has exactly the content of the host's HEAD (`dev show` verifies that). See [Commit messages and issue links](#commit-messages-and-issue-links) for what exactly is pushed.

Before pushing, `dev show` squashes each run of consecutive commits titled `ok` that are your own (author and committer are your `user.email`) into one commit. It does this on the host branch too, so the host and the container end up on the same commits. The squashed commit has the message and author of the run's first `ok` commit and the content of its last. Commits are never reordered, so an `ok` commit with no other `ok` of yours next to it stays as it is. A branch with merge commits is left alone. When `commit.gpgsign` is set, the squashed commit and your commits above it are signed again.

### First start on the current upstream

The first time a container starts, before any code is written, the entrypoint fast-forwards the workspace to the current upstream default branch, so a fresh container does not begin on a stale `main` (the image is rebuilt every 3 days, and host/GitHub clones can lag too). It runs only for a clean workspace based on that branch — not a PR, not someone else's branch, and never once the workspace already has work of its own — and when the fetch cannot reach upstream (offline) it is skipped and the container starts anyway.

### `dev backport`

`dev backport <pr-url> [-b <X.Y>]` ports a merged pull request to a maintenance branch. It reads the PR, picks the target branch, brings up a container checked out on that branch with the original change staged at `refs/backport/source`, then runs an agent that ports the change and judges whether every part of it still applies on the older branch. The agent writes a report you read after, and the container stays up for `dev enter`, a `dev review` follow-up, `dev see`, or `dev pr open`.

The target branch comes from `-b`, or from the backport labels when you omit it. Keycloak carries them on the PR's closing issue, Quarkus on the PR itself. When several labels match and you pass no `-b`, the command lists them and stops so you rerun it once per branch. Each run makes its own container, named `<repo>-pr-<n>-<X.Y>`, so one container maps to one branch and `dev see` and `dev show` stay simple. Per-project settings live in `configs/backport.conf`, one row per project, giving the label source, the label prefix, the branch template, and whether the PR body closes the issue.

### `dev pr open`

`dev pr open [name]` opens the pull request from a finished backport container. It runs only deterministic code on the host, never an agent. It fetches the container's ported change, builds one commit with no co-author, pushes it to your fork, and opens the PR against the maintenance branch. The title is `[<X.Y>] <original title>` and the body is `* backports: <pr-url>`, plus `* closes: <issue-url>` for Keycloak. The commit is diffed against the maintenance-branch base the agent worked from, so the PR shows exactly the backport.

The commit's author is the author of the original PR's first commit, with the original date. The committer is your host git identity. When the original change is yours, you are both.

The commit has the same title as the PR. Its body has the bodies of the container's commits, their `(cherry picked from commit <sha>)` lines and your `Signed-off-by`. When the container's commits have no such line, it names the merge commit of the original PR. The link to the issue the original PR closes is restored where the container's commits mention it. For Keycloak it is added when they do not.

The automation account never gets into the PR. Lines of the commit message that name it are dropped. The command stops before it pushes to your fork when the commit still names the account, or when `gh` is not logged in as `DEV_GHCR_USER`. `dev pr push`, `dev merge` and `dev squash` check their commits the same way.

### `dev pr resolve` and `dev pr push`

`dev pr resolve <pr-url | number | .>` resolves a pull request's merge conflicts. Mechanically clearing the conflict markers is not the goal. A container comes up on the PR's head branch, and an agent first works out what the PR does and which security property it touches, reads every upstream commit on the base branch since the PR forked for anything relevant (the same files, the same subsystem, or transitively related), and only then rebases the PR onto the latest base, resolving each conflict by intent. It never silently weakens a check, and it stops and asks when a resolution genuinely needs your call. It writes a report and prints a console summary of what it did and what to double-check, then the container stops with its session kept. A bare `number` and `<tab>` completion work in a project's source directory; `dev pr list` shows your open PRs there with a `⚠ conflicting` marker.

`.` resolves the branch checked out in the current project directory instead of a PR. The issue number taken from the branch name gives the agent context; pass `--context "..."` when the branch has none. If an open PR already tracks the branch, `dev pr push` updates it; otherwise it force-pushes the branch to your fork.

After you review the result — agree, or `dev enter` + `claude-resume` / a `dev review "..."` follow-up to adjust it — `dev pr push [name]` finalizes it on the host with no agent. It rebuilds the rebased commits under your own git identity with any `Co-authored-by` trailer stripped, restores the original commit messages so `Closes #123` still auto-closes the issue, and force-pushes to the PR's head branch on your fork (the `DEV_GHCR_USER` remote). Then it deletes the container, unless you pass `--keep`. It refuses a PR whose head is not your fork.

### `dev merge` and `dev squash`

Both take **what the last `dev see` fetched** (the host branch `dev-auto/<container>/main` — not the container, so you only ever merge what you reviewed) and record the agent's changes on `in-review/<feature>` as a commit of your host git identity (`user.name`/`user.email` of the source repo; `-S` when `commit.gpgsign` is set). `in-review/<feature>` is checked out when done. Nothing is pushed unless you pass `-p`: then `in-review/<feature>` is force-pushed to your fork (the `DEV_GHCR_USER` remote), also when there was nothing new to add; a branch `dev merge` just created gets it as its upstream.

- `dev merge [-m <message>] [-p]` — one new commit. Without `-m` your git editor opens (like `git commit`, with the diff stat as comments; an empty message aborts). `Signed-off-by` is added. If `in-review/<feature>` does not exist yet it is created; its first commit starts where the container's work started (the newest commit on the agent branch that was not made by the sandbox), or at the branch the container was created from with `dev .`.
- `dev squash [-p]` — the changes are folded into the current HEAD commit of `in-review/<feature>` (message and author date kept, like `git commit --amend`). The branch must exist.

The target branch is the branch the container was created from with `dev .` (`main` → `main`, `feature-x` → `feature-x`). Containers created from an issue, a PR or by `dev new` target `in-review/<feature>` (`keycloak-53157` → `in-review/53157`, `keycloak-pr-51877` → `in-review/pr-51877`); a `dev <pr-url>` container of your own PR has the PR's `in-review/*` head branch as its label and targets that. The target is printed before anything happens.

The target branch is the base the container's commits are added to, and it is expected not to change behind the container's back: the container works on top of exactly what is on it (that is what `dev show` pushed), so the result is simply the container's tree. If the base did change on the host since (no commit in the container has its current content), both commands abort without touching anything and print how to continue by hand — `dev show` the current branch into the container and let the agent redo its changes, or cherry-pick the container's commits yourself. If the container has changes that `dev see` did not fetch yet, a warning is printed.

### Commit messages and issue links

GitHub links every pushed commit whose message mentions an issue or PR (`closes: https://github.com/org/repo/issues/123`, `#123`, `org/repo#123`, `GH-123`) to that issue — so your PR commit, pushed to the automation fork by `dev show`, used to show up in the issue's timeline under the automation account. The URL form is linked without `https://`, with any host, in any case and even with no host at all (`github.com/org/repo/issues/123`, `org/repo/Issues/123`), and `GH-123` also as `gh-123`. Therefore commits are rewritten before a `dev` command pushes them to the automation fork. This also drops `Co-authored-by` lines:

- `dev show` and `dev .` copy the branch's own commits (those not on origin) through `scripts/dev-git-sanitize.sh` before pushing: same trees, authors and dates, but `https://github.com/org/repo/issues/123` and all the variants above become `org/repo issue 123` (`/pull/` → `org/repo PR 123`, `/discussions/` → `org/repo discussion 123`), `#123` becomes `issue 123`, `org/repo#123` becomes `org/repo issue 123`, `GH-123` / `gh-123` becomes `GH 123` / `gh 123`. Your host branch is not changed. Commits without references keep their ids, so `dev show` from a clean `dev-auto` branch pushes exactly what it fetched. The host-state backup `dev see` pushes (`dev-auto/<container>/backup-see/<timestamp>`) goes through the same copy.
- `dev <pr-url>` and `dev <tree-url>` (container creation and refresh) rewrite the commits fetched from GitHub the same way right after the checkout, using GitHub's own list of the PR's / branch's commits.
- `dev see` and every other command that pushes a container's workspace (`dev show` for its backup, `dev delete`, `dev recreate`, `dev pr open`, `dev pr push`) rewrite the commits made in the container the same way, in the container, before pushing. A cherry-picked backport brings the original commit's links and co-authors along, and agents add themselves as co-authors. Commits that `dev show` or `dev .` gave the container keep their ids, so the [integrity check](#dev-see) still holds.
- Two pushes send commits unchanged: the [auto-backup](#auto-backup), and `dev recreate` for the container's other `dev-auto/<container>/*` branches. An issue link in a commit made in the container can reach the automation fork through them.
- Agents are told never to reference issues or PRs in commit messages.

Because the sanitized copy has the same tree, `dev merge` and `dev squash` work as if the container had the real commit. Upstream commits (anything on origin's branches or tags) are never rewritten — `dev show` fetches origin first to be sure of that, and refuses to continue if the fetch fails or if more than 100 commits would be rewritten.

## Branch lifecycle

| Branch | Created by | Pruned by `dev sync` when |
|--------|-----------|-------------|
| `in-review/<feature>` (host, your fork) | `dev merge` / `dev squash` | no open PR has this head and no commit for 20 days |
| `dev-auto/<container>/main` (host, automation fork) | `dev see`, `dev show`, `dev .`, `dev delete` | the container does not exist |
| `dev-auto/<container>/backup-{see,show}/<ts>` (automation fork) | `dev see`, `dev show` | the container does not exist, or older than 20 days |
| `dev-auto/<container>/backup` (automation fork) | the container's [auto-backup](#auto-backup) (snapshots on change, checked every 30 s) | the container does not exist |
| `refs/dev-shown/<container>` (host, a ref, not a branch) | `dev show`, `dev .` (for the [integrity check](#dev-see)) | the container does not exist |
| `backup/<feature>/<type>/<timestamp>` (your fork) | before any host branch is deleted | older than 20 days |

### How branches map to container names

The `<feature>` in `in-review/<feature>` is the branch suffix. When creating containers, the feature is sanitized and prefixed with the repo name if needed:

- `in-review/fix-auth` in keycloak repo → container `keycloak-fix-auth` → `dev-auto/keycloak-fix-auth/main`
- `fix-auth` (no prefix) → same container `keycloak-fix-auth`

Both branch forms map to the same container and the same `dev-auto` working branch. The `dev-original-branch` label records the host branch a container was created from (`dev .`), the PR's head branch (`dev <pr-url>`), or `in-review/<feature>` for containers created from an issue or by `dev new`; `dev merge` / `dev squash` derive their target from it (see above).

### `dev sync`

Superset of `dev pull`. Pulls images and sources, then prunes dead branches across all template projects, and old files of [study containers](#study-projects):

1. **`dev-auto/<x>/*`** on the host — deleted when no container `<x>` exists
2. **`in-review/<x>`** — deleted when no open PR is associated (checked via `gh pr list`) and the branch had no commit for 20 days; a fresh branch with no PR yet is kept as active work
3. **`backup/*/<timestamp>`** on your fork — deleted when timestamp is older than 20 days
4. **`dev-auto/<x>/*`** on the automation fork — deleted when no container `<x>` exists; `dev-auto/<x>/backup-{see,show}/<timestamp>` of existing containers deleted after 20 days, anything below `dev-auto/<x>/backup/` (their old name, which blocks the auto-backup) at once
5. **Study files** — saved workspaces (`dev delete`, `dev recreate`), the agents' state saved by `dev recreate` and the files of yours `dev merge` replaced, in `~/.local/share/dev-sandbox-saved/`, deleted after 20 days; a review copy in `~/.cache/dev-sandbox-see/<x>/` (`dev see`) deleted when no container `<x>` exists or no `dev see` refreshed it for 20 days
6. **Stored PR reviews** on `previous-reviews` (your account) — a PR's `pr/<owner>/<repo>/<number>` branch deleted once the PR is merged or closed, or when no review refreshed it for 30 days (see [Carrying reviews across pushes](#carrying-reviews-across-pushes-previous-reviews)); and orphan review stashes in `~/.cache/dev-sandbox-review/<x>.store.md` whose container is gone
7. **Stored agent state** on `agent-state` (your account) — a container's `state/<owner>/<repo>/<kind>/<id>` branch deleted once the linked issue/PR is closed or merged, or — with no linked issue — after 15 days (see [Recovering an agent's session](#recovering-an-agents-session-agent-state)); and orphan signatures in `~/.local/share/dev-sandbox-saved/<x>.agents.sig` whose container is gone

Before any host branch deletion, the branch is backed up to `backup/<feature>/<type>/<timestamp>` on the `DEV_GHCR_USER` remote (your GitHub fork).

Runs automatically on login via a systemd user service. Run manually with `dev sync` — safe at any time: while a container is being created or recreated (`dev .`, `dev <url>`, `dev new`, `dev recreate`), its branch exists before the container does, so branch cleanup is skipped for that run (a lock in `/run/user/<uid>/dev-containers.lock`), and a container creation that starts during cleanup waits for it.

### `dev delete` behavior

`dev delete` first saves the container's workspace to the host branch `dev-auto/<container>/main` (same as `dev see`, without checking it out), then removes the container, its disks, its branches on the automation fork and its local `dev-auto/<container>/*` branches — each local branch is backed up to your fork as `backup/<feature>/dev-auto/<timestamp>` first, so the container's last state stays recoverable for 20 days. It also deletes `refs/dev-shown/<container>`. `in-review/*` branches are never touched. `--dont-sync` skips saving the workspace. For a review of someone else's PR (whose workspace save is skipped anyway), the newest review is first pushed to the `previous-reviews` repo so the next push's reviewers can build on it (see [Carrying reviews across pushes](#carrying-reviews-across-pushes-previous-reviews)). The agents' session state (transcripts, to-dos, memory) is also saved to the private `agent-state` repo first, so a deleted container's work is recoverable even though its agent state lives nowhere else; when the linked issue/PR is already closed that state is obsolete and is dropped instead (see [Recovering an agent's session](#recovering-an-agents-session-agent-state)).

```bash
dev delete fix-auth              # save workspace, then delete
dev delete --dont-sync fix-auth  # delete without saving the workspace
```

`dev recreate` uses `dev delete` without its workspace save and without deleting any branch (see below).

### `dev recreate`

`dev recreate <name>` replaces a container with a fresh one of the same name from the current image. Use it to get a new image into a container, or to change `--auth-method` or `--pi`. The work and the agents' context are kept:

- **Workspace.** It goes to `dev-auto/<name>/main` as a `WIP sync` commit, uncommitted and untracked files included, like `dev see`. The new container checks the branch out. The branch must be checked out in the container. On another branch or a detached HEAD, recreate refuses. Files git ignores, stashes and branches outside `dev-auto/<name>/` are not kept.
- **Branches.** The container's other `dev-auto/<name>/*` branches are pushed to the automation fork first. No branch is deleted, on the fork or on the host. The new container continues the [auto-backup](#auto-backup) chain, and the `dev see` and `dev show` backups stay.
- **Agents.** Their state goes to a tarball, `~/.local/share/dev-sandbox-saved/<name>-agents-<timestamp>-*.tar.gz` (mode 600), unpacked in the new container with the original file times:
  - Claude Code's `~/.claude`: sessions with their tool output and memory, rewind checkpoints, prompt history, plans, tasks, and user-level skills, commands, agents and plugins
  - pi's `~/.pi/agent`: sessions and trust decisions
  - agy's `~/.gemini`: conversations
  - Bob's `~/.bob`: its session database
  - `~/.config/dev-sandbox`: the `claude-model` choice and the last review session
  - `/workspace/.reviews` and `/tmp/workspace`

  Settings and instructions that the image and the entrypoint provide are not kept, because the new container brings its own. Credentials are not kept either. Sign in to agy again, because `dev delete` revokes its login. Caches are rebuilt.
- **Nothing is deleted before everything is saved.** When the workspace sync, the push or the save fails, recreate stops and the old container stays as it was.

The tarball also stays for 20 days as a backup (`dev sync` prunes it). To put it back by hand, unpack it inside a container, never on the host: `dev cp <file>`, then run `tar -C / -xzf /tmp/workspace/<file>` in the container.

Exit the agents before recreating: a session that still runs loses what it writes after the save. Afterwards, `claude -c` continues the newest Claude Code session in `/workspace`, `claude -r` lists all of them, and `claude-resume` takes the last `dev review` session. For pi, run `pi -c`.

### Backup safety

Nothing is ever deleted without a backup. Before any host branch deletion:
1. The branch is pushed to `backup/<feature>/<type>/<timestamp>` on your remote (`DEV_GHCR_USER`)
2. Only then is the local branch deleted

Backups are pruned after 20 days by `dev sync`.

## Antigravity CLI (Google Gemini models)

On first run inside a container, `agy` detects the SSH environment and prints an auth URL — open it in your host browser, sign in with your Google account, and paste the code back. Subsequent runs use cached tokens.

Google OAuth tokens live in plaintext inside the container — the agent can read them. `dev delete` revokes the token; always verify revocation or check `myaccount.google.com/permissions`.

## Local project workflow

```bash
# 1. Start — push your branch to an agent container
cd ~/sources/keycloak && git checkout -b in-review/my-feature
dev .
# → creates container keycloak-my-feature, you're inside it
# → uncommitted changes included (temporary WIP commit, reset after push)

# 2. Work with the agent
claude

# 3. Review — pull agent's changes to host
dev see                    # checks out dev-auto/keycloak-my-feature/main

# 4. Edit locally, then push back to the container
dev show                   # pushes host edits into the container (works from in-review/*, dev-auto/*)
dev .                      # alternative: re-syncs and re-enters

# Repeat steps 2–4 as needed

# 5. Finish — your commit on in-review/my-feature, then push it yourself
dev merge                  # asks for the message; checks out in-review/my-feature
git push -u michalvavrik in-review/my-feature
```

`dev see` / `dev show` / `dev merge` / `dev squash` only run inside the project's source directory (see [Usage](#usage)). `dev-auto/` branches from `dev see` reuse the original container name when passed to `dev .`. Before `dev see` or `dev show` replaces a branch, its state is backed up to a timestamped branch. All agent branches are cleaned up by `dev delete`.

Works with PRs — a `dev <pr-url>` container of your own PR targets the PR's `in-review/*` branch (fetched to the host if missing):

```bash
dev https://github.com/keycloak/keycloak/pull/53587       # your PR, head in-review/53157
# ... agent work, dev see/show cycle ...
dev squash                 # or dev merge — amends / extends in-review/53157
```

## PR review workflow

```bash
dev https://github.com/keycloak/keycloak/pull/50801
# → creates keycloak-pr-50801, checks out the PR branch, saves PR details to .pr
# → you're inside the container

claude
# → give your prompt: "thoroughly analyze https://github.com/keycloak/keycloak/pull/50801 ..."

# PR got updated? Just re-enter — it re-checkouts automatically:
dev https://github.com/keycloak/keycloak/pull/50801
```

## Study projects

For material to learn from instead of code to change: a directory under `~/education` (`DEV_EDUCATION_DIR`) with books, notes, slides, past exams — no git, no GitHub. Each directory gets a template with the `study` profile, its `source_dir` relative to `DEV_EDUCATION_DIR`:

```
study/psychology|psychology|4096|4|10|study
```

```bash
cd ~/education/psychology && dev .   # create or enter container psychology
dev see                    # fetch what the agents made for review, list it
dev merge                  # take the new files into ~/education/psychology
dev merge --all            # take everything, including files that replace yours (yours backed up)
dev merge notes/lecture-03.md   # take one named file that replaces one of yours (yours is backed up)
```

- **Your directory is the material, read-only.** It is mounted at `/workspace/psychology` as a live view, subdirectories and all: books and notes you add or edit on the host show up there, and nothing in the container can change them. Nothing is copied, so the size of the library does not matter; the disk cap only has to hold what the agents make. (Not a copy-on-write overlay like the git workspaces: fuse-overlayfs never shows files added to its lower directory after it has listed it, and reads lower files changed since at their old size.) Only the directory is mounted: a symlink in it that points outside (`books -> ~/Documents/books`) is dead in the VM — move or copy the files in.
- **The rest of `/workspace` is what the agents make for you** — cards, Anki decks, printable sheets, summaries, practice questions. Their instructions (`CLAUDE.md` / `AGENTS.md` / `GEMINI.md`) tell them to lay it out like your directory (a corrected version of one of your files goes to the same relative path), to keep scratch files out of it, and to tell you which files they created or changed. What `dev see` and `dev merge` show does not rely on that.
- **Your own instructions**: an `AGENTS.md` in the study directory is part of the agents' instructions. Claude Code loads instruction files at startup only from `/workspace` and its parents, so a file under `/workspace/<subject>` would otherwise be seen only once Claude reads something there; the generated instructions therefore import it (`@/workspace/<subject>/AGENTS.md`, expanded at every session start) and tell Bob and Gemini to read it first. The file is checked when the container starts: one added later counts after a restart. Edits to it on the host are picked up by the next session, since the material is a live mount.
- **`dev see` fetches it for review**: the agents' files (only regular files, read-only, at most what the container's disk holds) replace `~/.cache/dev-sandbox-see/<container>/` (one copy per container, never more; `dev delete` removes it, `dev sync` too once it is 20 days old), and are listed newest first against your directory — `A` new, `M` replaces a file of yours (same relative path, other content); files identical to yours are only counted. Open them there (Anki can import a deck from there, a PDF prints from there); compare a changed file with `diff -u ~/education/psychology/<path> ~/.cache/dev-sandbox-see/<container>/<path>`. Your directory is not touched.
- **`dev merge [path...]` takes them into your directory**, from what the last `dev see` fetched (so only what you could look at), at the same relative paths (as `dev see` lists them, relative to `/workspace`; tab completion offers them). Without paths it takes only the new files and lists those it left out; a file that replaces one of yours is taken only when you name it or a directory it is in, and your versions are saved to `~/.local/share/dev-sandbox-saved/<container>-merge-<timestamp>-*.tar.gz` first (`dev sync` deletes them after 20 days). `dev merge --all` takes the whole tree at once, replacements included (the same as naming `.`). Nothing is ever deleted from your directory. `dev cpout <path>` still copies anything anywhere.
- `dev show` has nothing to do (the material is live); `dev squash` refuses. Like for git projects, `dev see`, `dev show` and `dev merge` run only inside the study directory, for its containers.
- **No git, no GitHub.** The container's git bridge refuses every repository, it has no auto-backup branch, and `dev sync` / `dev pull` skip study templates. So `dev delete` first saves the workspace (without the material) to `~/.local/share/dev-sandbox-saved/<name>-<timestamp>-*.tar.gz`, kept 20 days like the other backups (pruned by `dev sync`), and does not delete the container when that fails (`--dont-sync` skips the save). `dev recreate` saves the workspace the same way and unpacks it into the new container.
- Your directory may be a git repository of its own (history of your notes, no remote needed); the container gets it read-only with the rest, dev never uses it.
- Host files show up root-owned in the VM: a file only you can read (mode 600) is not readable by the agents.
- More containers for one directory: `dev new psychology-exam` (the name prefix picks the template).

## Running a script in a container

`dev run` runs a script of yours in a container and then runs `dev` subcommands for that container.
The script is any file on the host. It needs no place in the image or in a repository.
Use it for setup that does not belong in the image, such as installing tools, or for a whole job whose result you copy out.

```bash
dev run ~/bin/experimental-tools.sh                  # container experimental-tools: created if missing, the script runs there
dev run ~/bin/experimental-tools.sh --then enter     # same, then enter the container
dev run --name fix-auth ~/bin/experimental-tools.sh  # run it in the container fix-auth
# an argument for the script, the result copied to the current directory, the container deleted
dev run test.sh 'arg-1' --then cpout /tmp/example --then delete
```

- **Container.** `--name <container>` names it. Without `--name` it is the script's file name without the extension, where what a container name cannot hold becomes `-`. A container that does not exist is created like `dev new` creates it, with the same template detection. An existing one is used, and started when it is stopped.
- **Script.** It is copied to `/tmp/workspace/` like `dev cp` copies it, so `dev recreate` carries it over. It runs as `dev` in `/workspace`, from a login shell. A script with a `#!` line runs by that interpreter, any other by bash. Arguments up to the first `--then` go to the script. In a terminal the script gets a terminal too. Otherwise it gets no input.
- **`--then <subcommand> [args...]`.** Runs that `dev` subcommand for the container once the script has succeeded. Repeat it for more steps. They run in order, and the first that fails ends the command with its exit status. A failed script skips all steps, and `dev run` exits with the script's status. The subcommands are `enter`, `cp`, `cpout`, `see`, `show`, `merge`, `squash`, `review`, `follow`, `recreate` and `delete`.
- **Afterwards.** A container that `dev run` started is stopped again at the end, also when the script fails or is interrupted. It becomes the current container.
- `--auth-method=` and `--pi` are options of `dev` itself wherever they stand, so a script cannot get them as arguments.

## Headless review

Run an AI review without entering the container — a multi-model loop by default, output streamed to your terminal:

```bash
# Review a PR (sets up the container like `dev <url>`, then runs the multi-model loop)
dev review https://github.com/keycloak/keycloak/pull/50801

# Review local work: push the current project's branch into its container
# (created if needed, uncommitted changes included — like `dev .`), then review it
cd ~/sources/keycloak && git checkout in-review/spiffe
dev review . --loop=all      # or: dev . --loop=all

# Review in an existing container
dev review keycloak-pr-50801

# Review the current container
dev review

# Follow-up question (continues the review session; never loops)
dev review "what about thread safety in the token store?"

# Old single-agent review (one agent, no cross-checking) — opt out of the loop
dev review --loop=off keycloak-pr-50801

# A single agent or model (naming either implies --loop=off)
dev review --agent=bob https://github.com/keycloak/keycloak/pull/50801
dev review --model=fable keycloak-pr-50801          # claude, latest Fable
dev review --model=pro keycloak-pr-50801            # agy (implied by flash/pro/carbon), newest Gemini Neon, highest effort
dev review --agent=agy --model=flash keycloak-pr-50801

# Custom prompt (replaces agent-specific template, base kept)
dev review --prompt "focus only on security issues"

# Append to the default prompt
dev review --append-to-prompt "also check for Java 21 API usage"
```

Model shortcuts always mean the newest model of their tier, so a new model version needs no update here. `opus` and `fable` are Claude Code aliases for the latest model of each family. On Vertex they are pinned by `DEV_VERTEX_OPUS_MODEL` and `DEV_VERTEX_FABLE_MODEL`. `flash`, `pro` and `carbon` pick the newest matching id from `agy models`, at the highest effort listed. agy puts the effort into the model id, for example `gemini-4-neon-xhigh`.

The names `flash` and `pro` come from the Flash and Pro tiers of Gemini 3. Gemini 4 replaced those tiers with code names. `flash` is Gemini Hydrogen, the fast tier. `pro` is Gemini Neon, the flagship. Neon replaced Argon, which agy no longer offers. `carbon` is Gemini Carbon, a slower tier for deep reasoning. Google AI Pro gets Carbon in agy, not only Ultra. On coding-agent benchmarks from late 2026, Neon at XHigh scores above Carbon, so `carbon` is meant as an extra reviewer. When Google renames a tier again, update the patterns in `_devreview_agy_model` in `scripts/dev-review.sh`. Until then, pin a model id with `DEV_AGY_FLASH_MODEL`, `DEV_AGY_PRO_MODEL` or `DEV_AGY_CARBON_MODEL` in `config.local`.

Review prompts use a two-layer system in `configs/review-prompts/`:
- `base.txt` — shared context instructions (always included)
- `claude.txt`, `bob.txt`, `agy.txt` — agent-specific personality/style
- `loop.txt` — extra instructions for review loops (see below)

Edit these files to improve prompts over time. `--prompt` replaces only the agent-specific part; `--append-to-prompt` appends to the combined prompt.

Every review (any agent, and every step of a `--loop`) is printed to the terminal in full — the maintainer reads the printed output, not just the file in `.reviews/`. `base.txt` tells the reviewer to treat the issue, the PR description and all comments as claims to verify rather than facts (the author may be an untrusted or AI contributor): confirm the problem is real, call out gaps in the description, and judge the solution as the maintainer would, while still reviewing every change and never dropping a finding because it would not fix it. The output opens with plain-language `What this PR does` and `What the issue it closes is about` explainers, then a `Premise & solution assessment`, then findings. Each finding is a card: severity and a `NEW` / `PRE-EXISTING` tag, the concept in play (explained and linked), a `Path` that traces the whole route from entry point through the call chain to the impact (each step with its own `file:line`, permalink and snippet), the affected user scenario and the exact setting that triggers it, how the finding was verified and how certain it is (what was proved versus guessed), and a concrete fix. The card is a default, not a cage — a reviewer may reshape it rather than drop information that does not fit. Edit `base.txt` to tune any of this.

A positional argument that is neither a URL, `.`, nor the name of a container is a follow-up question for the last review session in the current container; `--loop` and `--prompt` are refused there. Study containers have no code to review.

Without a PR (a `dev .` or `dev show` branch, a branch URL), the review is the diff between the branch and the upstream commit it is based on, uncommitted edits in the container included. The host records that commit in the container's `/workspace/.base` whenever it pushes the branch (`dev .`, `dev show`; `dev recreate` keeps it; a branch-URL container asks GitHub for it), because the workspace is a shallow clone in which git cannot find the merge base of a branch that started from a commit older than the clone. The prompt tells the reviewer to use `.base`, `gh pr diff` for a PR, and only otherwise to guess.

For interactive follow-up (when headless isn't enough): `dev enter` then `claude-resume` — it resumes the Claude session of the last `dev review` in that container (recorded by the review; falls back to the most recent Claude session in `/workspace`). Extra arguments are passed to `claude`, e.g. `claude-resume --model fable`. The session ID is also printed at the end of each review for `claude -r <session-id>`.

Agents are instructed (in the generated `CLAUDE.md` / `AGENTS.md` / `GEMINI.md` and in the review prompt) to always give the direct URL of any GitHub comment, review, issue, PR, commit or CI run they mention, never just a comment number or a paraphrase, and in reviews to give a clickable GitHub permalink (a full-SHA `blob` URL) for every piece of code they point at, falling back to `file:line` for uncommitted or local-only lines. They are also told not to commit on `dev-auto/<container>/main` unless asked — their changes stay uncommitted for `dev see` to pick up; branches for experiments, PoCs or backports are fine — never to rewrite or remove the commits already on it (the [integrity check](#dev-see)), and that the commits and resets `dev see` / `dev show` make on that branch are the user's doing: not to be investigated, repaired or reported. Reviews must not change files or run formatters, and must not report housekeeping (the keycloak `spotless:apply` rule applies only to changes the agent made).

### Review loop (`--loop`)

The multi-model loop is what `dev review` runs by default; opt out with `--loop=off` (or by naming a single `--agent`/`--model`) for the old one-agent review. `--loop=<profile|list>` picks which reviewers run. The loop runs several reviewers one after another in the same container. Every reviewer first does its own independent review, then fact-checks each earlier review of the loop (CONFIRMED / REJECTED / UNVERIFIED per finding, with evidence) and writes both into `/workspace/.reviews/<agent>/<timestamp>-<model>.md`. The last reviewer therefore verifies everything before it. Every loop review — the file and the answer printed in the terminal — ends with a `Verified findings` section: all findings that reviewer stands behind after fact-checking, its own and the confirmed ones of earlier reviewers, merged, ordered by severity, and numbered so you can refer to one by its number in a follow-up. The last reviewer's list is the result of the loop.

```bash
dev https://github.com/keycloak/keycloak/pull/50801 --loop      # set up the container (like dev <url>) + run the loop
dev review                                                      # normal loop in the current container (the default)
dev review --loop=best keycloak-pr-50801
dev review --loop=bob,pro,fable                                 # any list, in this order
dev review --loop=normal,fable                                  # profiles can be mixed into a list
dev review --append-to-prompt "focus on the token store"       # the loop is the default; append still works
```

| Profile  | Reviewers, in order                                    |
|----------|--------------------------------------------------------|
| `normal` | `bob`, `pro` (Gemini Neon, highest effort), `opus`     |
| `best`   | `opus`, `pro` (Gemini Neon, highest effort), `fable`   |
| `all`    | `bob`, `pro`, `opus`, `flash`, `carbon`, `fable`       |

List entries: `bob`, `flash`, `pro`, `carbon`, `opus`, `fable`; `gemini` means `flash`, `claude` means `opus`, and `agent:model` (e.g. `agy:pro`, `claude:fable`) also works. Ran out of Bob credits? Leave `bob` out: `--loop=pro,opus`. Profiles can be redefined with `DEV_LOOP_NORMAL`, `DEV_LOOP_BEST`, `DEV_LOOP_ALL` in `config.local`.

When a Gemini reviewer is in the loop and Antigravity is not signed in yet in the container, the sign-in (Google URL + code) is triggered before the loop starts, so you don't have to wait for Bob to finish and then paste a code; later runs reuse the token. A failing reviewer (e.g. no Bob credits) is reported and the loop continues with the next one; the summary at the end lists every review file. In `vertex` containers, `fable` is skipped unless `DEV_VERTEX_FABLE_MODEL` is set.

### Carrying reviews across pushes (`previous-reviews`)

A review of someone else's PR runs in a throwaway container recreated for every push, so each run starts with an empty `.reviews/` and the reviewers re-derive, and restate, things you already judged. To carry context across pushes, the review is copied to a host stash while the container is still up (at the end of `dev review`, and when a dev command stops the container). Deleting the (by then exited) container pushes that stash — no restart needed — to a private repo `previous-reviews` under your own account (`DEV_GHCR_USER`), one branch per PR (`pr/<owner>/<repo>/<number>`), latest only (what `dev follow` shows). The next `dev review <pr-url>` fetches it back into the container's `/workspace/.prev-reviews/`.

This is all host-side, with your own git credentials — never the automation key, the proxy, or the container. The container holds only the automation account's read-only PAT and a public SSH key (the automation private key lives in the proxy jail, not the container), so a compromised agent cannot push to or tamper with the store. Keep `michalvavrik-dev-automation` off the repo's collaborators. The stored text has its control and escape bytes stripped. The repo must be private; a confirmed-public repo blocks the push.

`base.txt` tells the reviewers to treat `.prev-reviews/` as untrusted prior notes. They re-verify every claim against the current push and re-think every prior conclusion, since the PR may have changed. What you decided (accepted, deferred, dismissed) lives in the PR comments, not these notes, so reviewers cross-check there and re-raise anything still relevant instead of suppressing it. Because only the latest review is kept, they also record what they considered and did not report (a `Considered but not reported` section), so a later push can resurrect a dismissed point.

`dev sync` drops a PR's stored review once the PR is merged or closed, or when no review refreshed it for 30 days (`DEV_REVIEW_MAX_AGE_DAYS`).

### Recovering an agent's session (`agent-state`)

An agent's session state — conversation transcripts, to-dos, memory (`DEV_AGENT_STATE_PATHS`, minus the credentials and caches in `DEV_AGENT_STATE_EXCLUDES`) — lives only in the container's bounded disk. The `/workspace` auto-backup never holds it, so deleting a container used to lose the "what was left to do". This store keeps it: captured host-side from the live container and pushed to a private repo `agent-state` under your own account (`DEV_GHCR_USER`), one branch per container (`state/<owner>/<repo>/<kind>/<id>`, where `kind` is `issue` or `pull` keyed by the number, or `none` keyed by the container name), latest only. `dev delete` and `dev recreate` push it; `dev see` pushes it when it changed (a signature of the kept files skips an unchanged state).

This is all host-side, with your own git credentials — never the automation key, the proxy, or the container. A container only ever gets its own state back; it cannot reach the store. The text of `dev state show` has its control and escape bytes stripped. The repo must be private; a confirmed-public repo blocks the push.

See and recover it with `dev state`:

- `dev state list` — every stored state: container, the linked issue/PR and its state, and the capture age.
- `dev state show [name]` — the newest "what was left to do" for a container (works even after the container is gone).
- `dev state restore [name]` — fetch a container's own state back into it (recreate the container first, e.g. `dev <issue-url>`, then restore).

`dev sync` drops a container's stored state once its linked issue/PR is closed or merged, or — with no linked issue — after 15 days (`DEV_AGENT_STATE_MAX_AGE_DAYS`); `dev delete` drops it at once when the linked issue/PR is already closed.

### Live review document (`dev follow`)

A review is a dozen-plus findings you discuss one at a time while the agent keeps rewriting the file as the discussion goes. `dev follow` gives that document its own terminal pane, so you stop scrolling the conversation back to re-read finding #7.

```bash
dev follow                      # the current container
dev follow keycloak-pr-50801    # a named one
dev follow --mirror-only        # keep a host .md fresh to open in your IDE instead
```

The review file lives inside the micro-VM (`/workspace/.reviews/<agent>/<timestamp>.md`), where `podman cp`/`exec` are unreliable, so `dev follow` streams it over SSH: a one-second loop in the container sends the newest review file — length-framed, and only when it changes — and the host writes it atomically to `${XDG_CACHE_HOME:-~/.cache}/dev-sandbox-review/<container>.md`. The connection reconnects on its own if the container restarts.

By default, a small `curses` viewer renders that mirror and re-reads it on every change, keeping you anchored to the finding you are reading even when a revision resizes the findings above it. Keys: `j`/`k` or arrows scroll, space/`b` page, `n`/`p` jump between findings, `g`/`G` top/bottom, `/` search, `q` quit; the status bar shows which container and PR you are following, `finding 3/15`, and how long ago the document last changed. `--mirror-only` skips the viewer and only keeps the host file fresh, for opening on another screen in an IDE whose Markdown preview auto-reloads (IntelliJ does).

Every line is sanitized before it reaches the screen (control and escape bytes, the terminal answerback/report class, and bidirectional-override "Trojan Source" characters are neutralized), nothing in the document is executed, and raw permalink URLs are left intact so the terminal keeps them clickable.

While a container is in active use, by `dev follow`, `dev enter`, or `dev review`, the terminal tab is titled with the container name and, for a PR container, the PR title. A strict `[A-Za-z0-9 space]` allowlist on that untrusted PR text keeps any escape sequence out of your terminal, and the previous title is restored when the command exits. Plain issues and older containers show the name and number only.

## MCP server proxy

The host proxy can reverse-proxy MCP SSE servers running on the host into containers. Only whitelisted servers are proxied (see `MCP_WHITELIST` in `scripts/dev-proxy.py`). The entrypoint auto-discovers available servers and injects the `mcpServers` config into the container's Claude Code settings at startup.

## Projects

`configs/project-templates.conf` maps `org/repo` to source dir, resources, disk caps, and profiles. Template detection (first match wins):

1. **GitHub URL** — `dev https://github.com/keycloak/keycloak-client/pull/42` → exact `org/repo` from URL
2. **`dev .`** — `cd ~/sources/keycloak && dev .` → matches template whose `source_dir` contains the cwd (requires non-DEFAULT match and a git branch; a [study template](#study-projects) needs no git)
3. **cwd** — `cd ~/sources/keycloak-client && dev new fix` → matches template whose `source_dir` contains the cwd
4. **Name heuristic** — `dev new keycloak-client-fix` → longest repo name matching the container name or its prefix
5. **DEFAULT** — fallback when nothing matches

```bash
dev new keycloak-client              # → keycloak-client template (profiles: java)
dev new keycloak-client-my-feature   # → keycloak-client template (prefix match, beats shorter "keycloak")
cd ~/sources/quarkus && dev new foo  # → quarkus template (profiles: java)
```

### Pre-installed toolchains

Every container ships a Java stack:
- **Java:** SDKMAN + JDK 21 Temurin, Maven
- **Shared:** Git, gcc/g++, Make, podman-compose, Claude Code, Bob Shell, Antigravity CLI, pi

Projects pre-baked into the image (keycloak, quarkus) start instantly. Other templates clone from the host source on first start.

### Profiles

The `profiles` field in `project-templates.conf` is a comma-separated list that controls runtime behavior:

| Profile | Effect |
|---------|--------|
| `java`  | Maven cache overlay from host `~/.m2/repository` |
| `study` | Study project instead of a git project: the source dir (relative to `DEV_EDUCATION_DIR`) is mounted read-only at `/workspace/<name>`, no git, no GitHub. See [Study projects](#study-projects) |

## Keys

`keys/` is `.gitignored`. Contains:
- `id_ed25519_dev_automation` — GitHub SSH key (host only, used by proxy for git push to agent's forks, **never enters containers**)
- `id_ed25519_container` — container-only SSH key for sshd access (not authorized on GitHub; only the `.pub` is mounted)
- `gh-pat-container` — short-lived read-only fine-grained PAT for public repos (injected into containers for `gh` CLI rate limits)
- `ibm_bob_shell_api.key` — IBM Bob Shell API key (injected via podman secret, never volume-mounted; readable only by `bobrunner` user inside containers)
- `claude-oauth-token` — Claude subscription token for Claude Code (read only by the host proxy, **never enters containers**; see [Claude auth and models](#claude-auth-and-models))
- `claude-api-key` — Anthropic API key from the Claude Console for pi (read only by the host proxy, **never enters containers**; see [pi with an Anthropic API key](#pi-with-an-anthropic-api-key))

Token expiry warnings appear automatically when using `dev` commands.

### Bob Shell API key setup

The Bob API key is injected via `podman secret` (never as a volume mount). Handled automatically by `dev install`.

To rotate: replace `keys/ibm_bob_shell_api.key` and re-run `dev install` — no manual `podman secret` commands. Install fingerprints the key with a `keyhash` label (the sha256 of the key, never the key itself) and recreates the secret whenever the file differs from it. New containers pick up the new key immediately; `dev recreate` a long-lived one to refresh it. If a running container still holds the old secret.

### Claude auth and models

Claude Code authenticates through the host proxy either with a Claude Pro/Max subscription token (`api-key`, the default) or with Google Vertex AI (`vertex`). Pass `--auth-method=vertex|api-key` when a container is created (`dev new`, `dev .`, `dev <url>`, `dev review <url>`, `dev recreate`), or set `DEV_AUTH_METHOD` in `config.local` to change the default. Bob Shell and Antigravity CLI ignore it.

```
dev new fix-auth --auth-method=vertex
dev review --agent=claude --auth-method=vertex https://github.com/keycloak/keycloak/pull/50801
dev recreate --auth-method=api-key fix-auth   # switch an existing container
```

On first `api-key` use, `dev` asks for a token from `env -u CLAUDE_CODE_USE_VERTEX claude setup-token` (one browser login on the host) and saves it to `keys/claude-oauth-token` (mode 600). The method is fixed at creation (label `dev-auth-method`); `dev recreate` keeps it unless `--auth-method` is given.

**Models.** Claude Code picks the model in this order: `--model` > `ANTHROPIC_MODEL` > `model` in `~/.claude/settings.json`. The aliases `opus` and `fable` always mean the latest model of that family, so they never need updating.

**What "latest" means.** An alias resolves to the newest model of that family *known to the installed Claude Code* (Fable 5.2 needs 2.1.321+, Opus 5.5 2.1.280+): an older client keeps resolving `fable` to the previous Fable, and the full model ID is no better — the API may refuse it (`400 ... version 2.1.280 or newer is required`) or the client runs it as an unrecognized model with a 200K context window. So the Claude Code version in the image decides how new `opus`/`fable` can be. The image installs Claude Code from the `latest` RPM channel (`stable` trails new-model releases by weeks) and is rebuilt every 3 days; `dev pull` / `dev sync` print a note when the image's Claude Code is older than the newest release. To update a single running container without waiting for a new image, run `claude install latest` inside it (installs into `~/.local/bin`, which precedes `/usr/bin` in PATH).

- Subscription containers set `ANTHROPIC_MODEL=opus` (change with `DEV_SUBSCRIPTION_MODEL` in `config.local`).
- Vertex containers use the `model` from `configs/claude-settings.json` and pin the aliases with `ANTHROPIC_DEFAULT_OPUS_MODEL` / `ANTHROPIC_DEFAULT_FABLE_MODEL` (from `DEV_VERTEX_OPUS_MODEL` / `DEV_VERTEX_FABLE_MODEL`), because the newest model of a family may not be enabled for the Vertex project.
- Inside a container, `opus` and `fable` start Claude Code with that model (`opus -r <session>` etc. pass arguments through), and `claude-model opus|fable|<model>` changes the default for plain `claude` and for `dev review` in that container (persisted; `claude-model reset` restores the container default, `claude-model` shows it). `/model` inside a session still overrides everything for that session.

The token works like the Vertex credentials: it **never enters the VM**. The container gets `ANTHROPIC_BASE_URL=http://host.internal:<port>/anthropic` and a placeholder `ANTHROPIC_AUTH_TOKEN`; `dev-proxy.py` replaces the auth with the real token and forwards to `api.anthropic.com`. Per-port rules: a container's port serves either Vertex or the subscription (never both), and only `/v1/messages`, `/v1/messages/count_tokens` and `/v1/models` are forwarded. The proxy reads the token file on every request, so rewriting the file rotates the token at once, and deleting it stops Claude Code at its next request. A file created after the proxy started, or moved over the old one, needs a proxy restart (see [Sandboxed proxy](#security-model)).

Caveats: a compromised agent can still spend subscription usage through the proxy while its container exists (same as Vertex), but cannot take the token with it. This relies on the API accepting subscription tokens with the `oauth-2025-04-20` beta header — not an officially documented setup, so it may break. Claude Code sees itself as API-key authenticated, so `/status` does not show plan usage; check it on claude.ai.

### pi with an Anthropic API key

[pi](https://pi.dev) is a minimal coding agent without permission prompts. Every image has it, but it gets answers only in a container created with `--pi`. It uses an Anthropic API key from the Claude Console, billed per token, and never the Claude subscription. Claude Code never uses the API key.

Setup, once:

1. Save the API key to `keys/claude-api-key`. `dev` sets mode 600. Cap what it can cost in the Console: with prepaid credits and auto-reload off, the most is the credit left. Otherwise set a spend limit. Without the file, `dev` refuses to create a container with `--pi`. Deleting or emptying it later stops pi at its next request, with `403 … Credential missing on the host`. Deleting the key in the Console stops it for good.
2. After updating these scripts, restart the proxy if a container runs, because it keeps the old `dev-proxy.py` until it stops: `kill "$(cat /run/user/$(id -u)/dev-proxy.pid)"`. The next `dev` command starts it again. Without a running container it has stopped already, or stops when you leave the last one.

Then create the container with `--pi` (`dev new fix-auth --pi`, `dev . --pi`, `dev <url> --pi`), or switch an existing one with `dev recreate --pi fix-auth`, which also brings it a current image. `dev recreate` keeps the setting unless `--pi=off` is given, and keeps pi's sessions (see [`dev recreate`](#dev-recreate)). `DEV_PI=on` in `config.local` makes `--pi` the default for new containers, and `--pi=off` overrides it. In a container without it, `pi` only says how to enable it.

The key works like the subscription token: it **never enters the VM**. The entrypoint writes `~/.pi/agent/models.json` with the base URL `http://host.internal:<port>/pi-anthropic` and a placeholder key. `dev-proxy.py` replaces the auth with the real key and forwards to `api.anthropic.com`. Per-port rules: only the port of a container created with `--pi` serves this route, and only `/v1/messages`, `/v1/messages/count_tokens` and `/v1/models` are forwarded. The subscription route never sends the API key, and this route never sends the subscription token. pi ignores `ANTHROPIC_BASE_URL`, so it cannot reach Claude Code's route by accident. The proxy relays the request body unchanged, so `models.json` also turns on message threads, which pi otherwise enables only for `api.anthropic.com`: each turn sends only the new messages. The entrypoint updates only these fields, so other changes to `models.json` stay.

The image installs pi under `/opt/pi`, owned by root, with the dependency versions of the lock file that pi's own installer uses and without npm install scripts. Containers set `PI_OFFLINE=1`, so pi contacts nothing but the host proxy. Without it, interactive pi would check `pi.dev` for a new version and for package updates, refresh its list of models and their metadata (context sizes, prices, thinking levels) from `pi.dev` every 4 hours, and download the latest `rg` and `fd` from GitHub, unverified, when they are missing. The image brings all of that instead: a new image brings a new pi with its list of models, and `rg` and `fd` come from Fedora's `ripgrep` and `fd-find` packages. `pi update` could not change the root-owned install anyway. pi starts in its regular terminal mode, which keeps the terminal's scrollback; `/settings` switches it to fullscreen. pi gets the sandbox instructions that Claude Code gets, as `~/.pi/agent/AGENTS.md`.

Risks, and how pi differs from Claude Code here:

- Anything that runs in a `--pi` container can spend the key's credit through the proxy while the container exists, such as a compromised agent or a malicious dependency in a build. It can also answer its own prompts with it. It cannot take the key with it. If you suspect abuse, delete the key in the Console.
- pi has no permission system. It runs every command as `dev` without asking, like Claude Code in this sandbox, which runs with permissions bypassed.
- pi loads `AGENTS.md` and `CLAUDE.md` of the working directory and its parents without asking, so a malicious repository can steer it, as it can any agent.
- Project resources that run code inside pi need a trust decision per container: `.pi/settings.json` (it can install packages), `.pi/extensions`, `.pi/skills`, `.agents/skills`. Quarkus has `.agents/skills`, so pi asks there once. Answer no for a repository you do not trust.
- Extensions and pi packages (`pi install ...`) are code that runs with pi's permissions, and anything in the container can spend the key. None is installed: `pi list` shows no packages, and only pi's own built-in extensions exist (`codemode` and `tool_search`, off until enabled, `mcp` without servers, `llama`). `pi install` needs network access: `env -u PI_OFFLINE pi install ...`. Install only what you trust, at a pinned version. The pi package ships example extensions in `/opt/pi/node_modules/@earendil-works/pi-coding-agent/examples/extensions` (`plan-mode`, `subagent`, `handoff`, ...), which add no new code to trust: `pi -e <path>` tries one, its path in `extensions` in `~/.pi/agent/settings.json` keeps it.
- Do not run `/login` in a container. Nothing needs it, and it would store a credential in `~/.pi/agent/auth.json`, where everything in the VM can read it.
- `/share` uploads the session, to a GitHub gist or to Radius. Review it first.

Models: pi starts with its own default for Anthropic, the newest Opus it knows (Claude Opus 5.5 in pi 1.7.0), so nothing needs configuring. `pi --model fable`, `--model sonnet` and `--model haiku` take the newest model of that family, like Claude Code's aliases. `/model` switches within a session; `Ctrl+S` there saves a default. The thinking level (`/thinking`, `Shift+Tab`) is pi's effort, `medium` by default, where Claude Code here runs at `max`. Higher levels think longer, which costs more output tokens. `/session` shows a session's tokens and cost. For up to 30 minutes after a task, pi may refresh the prompt cache when it expects that to save money (`cacheWarming` in `~/.pi/agent/settings.json`, default `idle`). `streaming` limits that to running tasks, `off` turns it off.

Quick reference (start it in `/workspace`):

```
pi                    start; pi -c continues the last session of this directory
Enter                 send (Shift+Enter: new line). @ adds a file, !cmd runs a command and shows pi its output
Enter while working   steer the current task; Alt+Enter queues a follow-up; Escape stops pi
/model  /thinking     model, reasoning level (Shift+Tab cycles the levels)
/new  /resume         fresh session, another saved session
/session  /compact    tokens and cost so far, shrink the history sent each turn
Ctrl+D                exit (empty editor), or Ctrl+C twice
```

## Daily digest

`dev news` shows a daily digest of what changed in Keycloak and Quarkus. You no longer visit GitHub, the blogs, the release pages and the mailing lists yourself. It covers what you track. Keycloak cloud-native work, Quarkus security and OIDC, and a high-level view of everything else that merged.

```
dev news          # open the latest report in your browser (default)
dev news pull     # fetch new data, summarize it, re-render (runs on login too)
dev news status   # how fresh the local report is
dev news setup    # (optional) pre-create the sandbox; pull creates it on demand
```

Day to day you run nothing. The login refresh does the work and you reload the pinned tab. The commands above are for the first look and for troubleshooting.

The report is a static HTML file. `dev news` opens `file://.../index.html`. Keep it as a pinned browser tab and reload it. The newest day is shown. A menu at the top links to the last 15 days. The newest entry is marked "latest" and links `index.html`, so it always opens the newest day. Days you were away are just more entries to open. Each day covers only its own window, so nothing repeats. There is no "mark as read".

**Two halves, so no credential is ever in CI.** A scheduled GitHub Actions workflow (`.github/workflows/digest.yml`) fetches only public data with the ephemeral `GITHUB_TOKEN` and uploads a raw snapshot as a build artifact. It is an artifact rather than a branch, so the repo's branch ruleset is untouched. It uses no Anthropic key. A crafted issue or PR therefore cannot make a model leak a key into the public log. The summarizing happens on your laptop, inside the `--pi` sandbox. On login `dev news pull` downloads the newest snapshots with `gh run download` and asks Opus for the one-line gists and the overviews. The request goes over the proxy's `/pi-anthropic` route, so the API key is injected on the host and never enters the VM. Only the raw public data is published, and on a public repo those snapshot artifacts are publicly downloadable. The curated report stays local.

**What it covers.**
- Quarkus: merged security/OIDC/Keycloak PRs listed one by one. A short overview of everything else that merged. Open security/OIDC/Keycloak issues. New blog posts and releases. The newest migration guides from the wiki, which runs ahead of releases so you also see the next version's guide.
- Keycloak: open cloud-native PRs you have neither opened, reviewed, nor commented on, with a `DRAFT` badge on any still in draft. Merged cloud-native PRs and a short overview of the rest. Open cloud-native issues. Releases and milestones.

Every item links to its source in a new tab. Every PR and issue names its author. Any PR targeting a branch other than `main` shows that branch beside its title, so a release backport or a fix made straight on a release branch stands out before you open it. The badge states the target branch only, not that the PR is a backport, since Keycloak marks backports inconsistently.

**It skips what you are already in.** Issues and PRs you are involved in never reach the report, because you are subscribed to them and GitHub already notifies you. The fetch drops anything GitHub counts under `involves:` for you (you are the author, an assignee, a commenter, or @-mentioned) and, for PRs, anything you reviewed (`reviewed-by:`). This happens at fetch time, so the model never even sees those items.

**Security of the summary.** The model has no tools and no secrets. It receives the snapshot as data, not instructions, and returns only text keyed by item id. `render.py` builds the HTML itself. It escapes every field, caps each line, and pairs each line with the trusted canonical URL by id. The model never supplies a link. Links are allowed only to github.com, quarkus.io, keycloak.org and groups.google.com, and a strict Content-Security-Policy is set. A prompt injection in a title can at worst place odd text in a bullet, already escaped and length-capped.

**Setup.** Two one-time prerequisites, then it runs itself.
1. `keys/claude-api-key` must be present, the same key pi uses. Summaries are billed per token. The daily volume is small.
2. Enable the workflow. It runs on a daily schedule once it is on the default branch. Trigger it now with `gh workflow run digest.yml`.

After that there is nothing to run. The login refresh (`dev-pull.service` runs `dev news pull`) downloads each new snapshot, creates the summarization sandbox the first time one is needed, summarizes the day inside it, and re-renders. The sandbox is a study container (no git, no GitHub, no auto-backup) created with `--pi`, so it reaches Opus only through the proxy and the key never enters the VM. It is also created without the Bob API key, since it never runs Bob. `dev news setup` pre-creates it to avoid a slightly heavier first login, but it is optional.

Configuration lives in `scripts/digest/sources.json`. It holds the repositories, the security label set and keywords, the Keycloak cloud-native label, the blog feed URLs, how many days to keep (15), how many of the newest Quarkus migration guides to show (2), and the default branch (`main`); a PR targeting any other branch has that branch shown beside its title.

**Note.** The "awaiting your review" list is your whole backlog of untouched cloud-native PRs, not only this window's. It stays until you review or comment. PRs you opened yourself never appear there.

### Zulip channels

`dev news zulip` summarizes what you have not read in the Quarkus Zulip. It groups unread messages by topic within each channel, writes a one-line gist per topic with a deeplink to the thread, and marks those messages read so your unread count clears. Run `dev news zulip` to fetch, summarize, and open the page. Add `open` to just reopen the latest.

**Setup.**
1. `keys/zuliprc` must hold your Zulip API credentials (`[api]` with `email`, `key`, and `site`). `keys/` is gitignored.
2. Copy `scripts/digest/zulip-channels.example.json` to `~/.config/dev-sandbox/zulip-channels.json` and list your channels. Find each channel's id and slug in its URL (`#narrow/channel/<id>-<name>`). Add private channels there only. That file is outside the repo.

The report is a separate local page, `zulip-index.html`, with its own day menu. Snapshots and summaries stay under `~/.cache/dev-sandbox-digest/zulip/`, and the last 15 days are kept.

## How it works

```
Host                              krun MicroVM
├── dev-proxy.py ◄─────────────── Claude Code (Vertex AI requests)
│   ├── ADC stays here            ├── JDK 21 / Maven
│   ├── git push (HTTP→SSH) ◄──── git push (container HTTP, proxy bridges to GitHub SSH)
│   └── MCP SSE relay ◄────────── Claude Code (whitelisted host MCP servers)
├── ~/.m2/repository ──ro mount── ├── overlayfs .m2 (profile: java)
│   (profile: java only)
├── podman storage ────ro mount── ├── additionalimagestores (host images available without pulling)
├── keys/ (individual files)      ├── credentials (mounted per-file, not whole dir)
│   ├── id_ed25519_dev_automation │   ├── id_ed25519_container.pub  (sshd authorized_keys)
│   ├── id_ed25519_container      │   └── gh-pat-container          (read-only gh token)
│   ├── gh-pat-container          ├── podman secret
│   └── ibm_bob_shell_api.key    │   └── bob-api-key → /run/bob-secrets/api.key (bobrunner:400)
└── dev-sandbox-disks/            └── bounded loopback disks (ext4, root:600 inside VM)
    ├── <name>.img (workspace)        ├── /mnt/bounded → /workspace, /home/dev, /tmp, /var
    └── <name>-podman.img             └── /mnt/podman  → rootless Podman storage
        (6 GiB default)                   (Testcontainers)
```

### Bob Shell credential isolation

```
dev runs: bob
  → symlink to bob-run (setuid bobrunner, mode 4711)
  → reads /run/bob-secrets/api.key (bobrunner:400)
  → sets BOBSHELL_API_KEY + LD_PRELOAD in process memory
  → drops back to dev (setresuid)
  → exec bob-real
  → LD_PRELOAD constructor restores PR_SET_DUMPABLE=0 (kernel resets it during exec)

Result:
  ├── Bob process runs as dev (full workspace access)
  ├── /proc/<pid>/environ unreadable (PR_SET_DUMPABLE=0)
  ├── Child processes don't inherit API key (LD_PRELOAD strips it)
  └── Key file unreadable by dev (owned by bobrunner)
```

## Auto-backup

Every 30 seconds, a background process (`scripts/dev-auto-backup.sh`, launched by the entrypoint) checks the workspace — including uncommitted and untracked files — and its HEAD. When either changed since the last snapshot, it adds a snapshot commit (`backup`) and force-pushes the snapshots to `dev-auto/<name>/backup` on the automation fork, without touching the workspace; while nothing changes, nothing is pushed. A push failure (e.g. the proxy is down) is logged and retried every 30 seconds, and the snapshots are kept locally (`refs/dev-auto-backup` in the workspace), so the work is still recoverable with `dev see` or directly from the disk image.

The branch is a chain: each snapshot's first parent is the snapshot before it, its second the workspace's HEAD at that time (so commits made in the container are backed up too). It keeps every snapshot that was the current state in the last 10 minutes and, before that, the newest of every 20 minutes on the clock (:00, :20, :40). To get something back:

```bash
git fetch dev-automation dev-auto/<name>/backup
git log --first-parent --format='%h %ci %s' FETCH_HEAD   # newest first; add -p for what each one changed
git restore --source=<snapshot> -- <path>                # or: git diff <snapshot>
```

It records progress to `/mnt/bounded/backup/{status,log}` on the bounded disk, which the host reads even when the container is stopped:

- `dev list` shows a `BACKUP` column — the age of the last loop run for running containers (`STALE`/`never` means the loop is not working, `PUSH FAILING (last ok: <age>)` that it runs but its last push failed, so the backup on the automation fork is that old, `?` that the container could not be reached over SSH; study containers have no auto-backup and show `-`).
- `dev see` / `dev show` warn if a container that has been up a while has an inactive auto-backup, or one that cannot push (with git's error).

### Unclean stops

`podman stop` ends in a SIGKILL of the microVM (its PID 1 ignores SIGTERM), and a hard stop throws away whatever the guest had not flushed to the bounded disk — git files written seconds earlier can come back zero-length. Two safeguards: a `dev` command that started a stopped container (`dev see`, `dev show`, ...) runs `sync` inside it before stopping it again, and at every start the entrypoint runs the same repairs as the sync behind `dev see` (`scripts/dev-workspace-sync.sh --repair`: zeroed `HEAD`, index, refs and objects, stale lock files; a zeroed branch ref is restored from its reflog). A workspace that is still unusable never prevents the container from starting — a warning is printed and sshd comes up, so `dev show` or `dev recreate` can restore it.

If the whole mechanism fails and the container won't even start, the workspace still lives in the disk image's fuse-overlay upperdir (`~/.local/share/dev-sandbox-disks/<name>.img`, dir `ws-upper`; dir `ws-study` for study containers) and can be recovered read-only with `debugfs`.

## Known issues

- agy review doesn't print progress

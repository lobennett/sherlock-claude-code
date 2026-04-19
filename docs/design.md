# Design

## Problem

Running Claude Code on Stanford's Sherlock HPC fails in three ways out of the box:

1. **Stale module.** The `module load claude-code` provided by Sherlock lags upstream by weeks because SRCC's module-update cadence is irregular.
2. **Self-install broken by glibc.** `curl https://claude.ai/install.sh | bash` and `npm install -g @anthropic-ai/claude-code` both deliver a native ELF binary that requires `GLIBC_2.18`, `2.24`, and `2.25`. Sherlock's login and compute nodes ship glibc 2.17 (CentOS 7), so the binary can't load.
3. **Layered access.** The common workaround — Sherlock OnDemand → code-server → module load — adds two proxy layers between laptop and terminal, degrading latency and UI reliability.

Sessions are typically long-running (hours), need to survive SSH disconnects, and should share configuration with the user's local Claude Code install as much as is reasonable.

## Goals

- Run the **latest** Claude Code on Sherlock without fighting glibc.
- **Same dotfiles, same config** on laptop and Sherlock modulo machine-specific credentials.
- **Persistent sessions** that survive network drops, with resumable conversations on a fresh node after wall-time expiry.
- **Low-friction update path** — staying current should be a single command.
- **Stay within Sherlock policy** — no heavy interactive work on login nodes.

## Non-goals

- Replacing the laptop editor.
- Sharing session history across laptop and Sherlock. Sessions are keyed by absolute cwd, which necessarily differs between hosts.

## Architecture

```
┌─────────────────┐   SSH / tmux    ┌────────────────────┐   ssh $NODE    ┌───────────────────────┐
│ Local terminal  │ ──────────────▶ │  Sherlock login    │ ─────────────▶ │  Compute node         │
│  (laptop)       │                 │  (CentOS 7)        │  (from         │  (CentOS 7 host)      │
└─────────────────┘                 │                    │   claude-dev)  │                       │
                                    │  - salloc holds    │                │  tmux 'claude'        │
                                    │    allocation      │                │   └─ apptainer exec   │
                                    │  - ssh-jump to     │                │      ┌─────────────┐  │
                                    │    compute node    │                │      │ Ubuntu 24   │  │
                                    │                    │                │      │ glibc 2.36  │  │
                                    │                    │                │      │ node 20     │  │
                                    │                    │                │      │ claude      │  │
                                    └────────────────────┘                │      └─────────────┘  │
                                                                          │       (reads binary   │
                                                                          │        from $HOME     │
                                                                          │        via --bind)    │
                                                                          └───────────────────────┘
                                                                                   │
                                               $GROUP_HOME/singularity_images/ ────┤
                                               NFS $HOME (sessions, creds, ────────┘
                                               ~/.local/bin/claude binary)
```

Four responsibilities, each on one layer:

- **Laptop**: any terminal emulator. No claude runtime here for Sherlock work.
- **Login node**: SSH beachhead; holds the Slurm allocation via `salloc --no-shell`. No heavy work here.
- **Compute node (configurable partition, 16 GB, CentOS 7 host)**: Slurm-allocated machine. Too-old glibc to run native claude directly; hosts the apptainer runtime.
- **Apptainer container (Ubuntu 24.04, glibc 2.36, node 20)**: the actual runtime environment for claude. `$HOME` is bind-mounted in, so `~/.local/bin/claude`, `~/.claude/` sessions, and dotfiles are all visible.

## Components

### Local (laptop)

- Any terminal emulator that supports tmux-friendly keybindings (iTerm2, Terminal.app, Ghostty, etc.).
- `~/.ssh/config` entry for Sherlock with `ControlMaster auto` and `ControlPersist` ≥ 10 min so the Duo MFA prompt doesn't fire on every reconnect.

**Not available:** VS Code Remote-SSH. VS Code 1.99+ (March 2025) dropped glibc 2.17 support; Sherlock's alpine-x64 fallback also segfaults on the 3.10 kernel. Revisit when login nodes migrate to Rocky 8+.

### Sherlock shared filesystems

- `$GROUP_HOME/singularity_images/claude_ubuntu24.sif` — Apptainer container image. Built once from `docker://node:20`, roughly 350–500 MB. Rebuilt only when a newer base OS is wanted (yearly cadence at most).
- `~/.local/bin/claude` — native Claude Code binary, installed **from inside the container** so it's linked against Debian/Ubuntu glibc. Lives on NFS; all compute nodes see the same binary. Never invoked outside the container.
- `~/.claude/oauth_token` — mode-600 file containing the long-lived OAuth token. Exported as `CLAUDE_CODE_OAUTH_TOKEN` by `claude-dev`. Not tracked in any repo.

### Scripts in `~/bin/`

- `claude-dev` — allocates (or reuses) a compute node, ssh-jumps to it, drops into tmux running claude via apptainer.
- `claude-update` — allocates a short-lived compute node, runs `claude update` inside the container, releases the node.

### Compute node (ephemeral)

- Configurable RAM, default 24 h walltime (overridable per invocation).
- tmux session named `claude`, cwd `$HOME`.
- Inside tmux: `apptainer exec --bind $HOME,$SCRATCH,$GROUP_HOME <sif> claude`.
- Inherits everything from shared `$HOME` (bind-mounted); no per-node state.

## Resume behavior

| Scenario | What happens |
| --- | --- |
| Laptop closes, user reopens hours later | Allocation still alive → `claude-dev` reattaches same tmux, same claude session. No data loss. |
| SSH drops mid-conversation | tmux absorbs the drop; reconnect re-attaches. |
| Wall-time expires overnight | Compute node releases; tmux + claude die. `~/.claude/projects/` on NFS is intact. Next `claude-dev` grabs a new node; `claude --resume` picks the conversation. |
| Scheduled cluster maintenance | Same as wall-time expiry. |
| Partition fully booked | `salloc` queues. User waits or falls back to the stale module as a pinch hitter. |

Because `claude-dev` runs from `$HOME`, all sessions file under the single project key `-home-users-<user>`, giving one continuous memory/history lane for Sherlock work. Starting `claude` from a specific project directory re-keys sessions naturally when per-project isolation is desired.

## Update strategy

Three layers of freshness, each independent:

1. **Automatic background update.** The native installer runs a silent updater on each `claude` launch. Sessions started tomorrow will have tomorrow's version without user action.
2. **Explicit update.** `claude-update` forces a pull without starting a session.
3. **Pinning / downgrade.** Override via `install.sh --version <tag>` when a specific build is needed.

Since `~/.local/bin/claude` lives on NFS, a single update is visible to every compute node instantly — no per-node installation to maintain.

## Rejected alternatives

- **Stay on the stale module.** Simpler, but lags upstream and depends on SRCC's update cadence. Rejected because "latest version" is a stated goal.
- **Run native claude directly on the host OS.** Attempted first; login nodes and compute nodes alike are CentOS 7 / glibc 2.17. The native binary rejects it. Revisit when the host OS migrates.
- **Pin to the last pure-JS npm release.** Avoids glibc entirely (Node runtime) but freezes Claude Code's feature set at an old version. Rejected as a long-term strategy.
- **Run claude locally with SSHFS-mounted Sherlock $HOME.** Puts the editor backend on the laptop, but file I/O latency over SSHFS makes interactive Claude Code sluggish and unreliable.
- **VS Code Remote-SSH.** Requires glibc ≥ 2.28; Sherlock has 2.17. Microsoft's sysroot workaround exists but is high-friction for a constraint that dissolves with the next Sherlock OS refresh.

## Open questions

- **Partition-saturation fallback.** Currently, `claude-dev` surfaces the queue wait when the configured partition is full rather than silently falling back to a login-node module load. A fallback branch could be added if users prefer automation over visibility.

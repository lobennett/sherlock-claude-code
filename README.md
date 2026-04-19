# Sherlock Claude Code

Run [Claude Code](https://claude.ai/code) on Stanford's [Sherlock HPC](https://www.sherlock.stanford.edu/) — the latest upstream release, with persistent sessions that survive SSH disconnects, resumable conversations, and no dependence on the stale `claude-code` module.

## The problem

Sherlock's login and compute nodes run CentOS 7 with glibc 2.17. Modern Claude Code ships a native binary that requires glibc ≥ 2.28, so `curl https://claude.ai/install.sh | bash` produces a binary the OS refuses to load. The existing `module load claude-code` works but lags upstream by weeks, and running anything long-lived on a login node is out of policy.

Running Claude Code through Sherlock OnDemand → code-server → module load adds two proxy layers between your laptop and the terminal, introducing latency and UI flakiness.

## The solution

Install and run Claude Code **inside an Apptainer container** (Ubuntu 24.04 / glibc 2.36) on a compute node, with `$HOME` bind-mounted so the binary, credentials, and conversation history all live on NFS. A single `claude-dev` script allocates (or reuses) a compute node, attaches a tmux session, and launches claude through apptainer. A second script, `claude-update`, refreshes the binary on a short-lived allocation.

Persistence: tmux absorbs network drops; conversations auto-save to `~/.claude/projects/` on NFS and resume via `claude --resume` across allocations.

## Requirements

- Sherlock account with a dedicated partition (or any partition you're willing to allocate from). Defaults to `russpold` — override with `CLAUDE_DEV_PARTITION=your_partition`.
- `$GROUP_HOME` accessible (this is where the `.sif` lives; typical on Sherlock).
- Apptainer installed on Sherlock (it is — `/usr/bin/apptainer` as of April 2026).
- A Claude Code subscription (Pro, Team, or Max) or an Anthropic API key.

## Quick start

All commands run on Sherlock unless noted. **On first setup you need outbound HTTPS and a ~500 MB `.sif` write to `$GROUP_HOME`.**

```bash
# 1. Clone this repo to your Sherlock $HOME.
git clone https://github.com/<your-username>/sherlock-claude-code.git ~/src/sherlock-claude-code

# 2. Build the Apptainer image on a compute node (one-time, ~5 min).
bash ~/src/sherlock-claude-code/apptainer/pull.sh

# 3. Install Claude Code inside the container, into your $HOME.
srun --partition=russpold --mem=4G --time=00:30:00 --pty bash -c 'apptainer exec --bind $HOME "$GROUP_HOME/singularity_images/claude_ubuntu24.sif" bash -c "curl -fsSL https://claude.ai/install.sh | bash"'

# 4. Authenticate. Run `claude setup-token` on your laptop (browser OAuth flow),
#    then provision the token to Sherlock without pasting it anywhere logged:
mkdir -p ~/.claude && umask 077 && read -rs TOKEN && printf '%s' "$TOKEN" > ~/.claude/oauth_token && chmod 600 ~/.claude/oauth_token && unset TOKEN
# (Paste the sk-ant-oat01-... token when the terminal goes silent, press Enter.)

# 5. Install the launcher scripts to ~/bin/.
mkdir -p ~/bin && cp ~/src/sherlock-claude-code/scripts/claude-dev ~/src/sherlock-claude-code/scripts/claude-update ~/bin/ && chmod +x ~/bin/claude-dev ~/bin/claude-update
grep -q 'HOME/bin' ~/.bashrc 2>/dev/null || echo 'export PATH="$HOME/bin:$PATH"' >> ~/.bashrc
```

## Daily use

From any terminal on your laptop:

```bash
ssh sherlock -t '$HOME/bin/claude-dev'
```

What happens:
1. `salloc` grabs a compute node (16 GB, 24 h walltime) on your partition — or reuses a live allocation.
2. `ssh` jumps into the compute node.
3. `tmux new -A -s claude` attaches (or creates) the `claude` session.
4. Inside tmux, `apptainer exec` launches Claude Code.

Detach with `Ctrl-b d` — the allocation stays alive; reconnect with the same command any time within the 24 h window and you're back in the same conversation.

When the walltime expires (or you `scancel`), the next `claude-dev` allocates a fresh node. Inside claude, `/resume` picks up your prior conversation from NFS.

## Updating Claude Code

```bash
ssh sherlock -t '$HOME/bin/claude-update'
```

Allocates a 10-minute compute node, runs `claude update` inside the container (falls back to reinstalling if needed), and auto-releases the node.

## Customization

All defaults are env-var overridable:

| Variable | Default | Purpose |
|---|---|---|
| `CLAUDE_DEV_PARTITION` | `russpold` | Slurm partition |
| `CLAUDE_DEV_MEM` | `16G` | Memory per allocation |
| `CLAUDE_DEV_WALL` | `24:00:00` | Default walltime (or pass as `$1` to `claude-dev`) |
| `CLAUDE_DEV_JOB_NAME` | `claude-dev` | Slurm job name (for squeue lookups) |
| `CLAUDE_DEV_TMUX` | `claude` | tmux session name |
| `CLAUDE_SIF` | `$GROUP_HOME/singularity_images/claude_ubuntu24.sif` | Apptainer image path |
| `CLAUDE_BASE_IMAGE` | `docker://node:20` | Base image (only used by `pull.sh`) |

Override example: `CLAUDE_DEV_PARTITION=owners CLAUDE_DEV_MEM=32G claude-dev 48:00:00`.

## Known limitations

- **VS Code Remote-SSH doesn't work.** VS Code 1.99+ requires glibc ≥ 2.28; Sherlock login nodes are 2.17. The alpine-x64 fallback also segfaults on the 3.10 kernel. Use any native terminal (iTerm2, Terminal.app, Ghostty) instead.
- **Interactive web-style OAuth can't run on Sherlock.** Compute nodes are headless. Generate the OAuth token on your laptop with `claude setup-token` and provision it to Sherlock via the pipe in step 4 above.
- **Authorization is per-host.** Your laptop stores the token in Keychain (macOS) or a credentials file (Linux); Sherlock uses `~/.claude/oauth_token` read via `CLAUDE_CODE_OAUTH_TOKEN`. These are separate auth states.
- **Apptainer image pulls fail on login nodes.** Per-user thread caps in mksquashfs. Always pull from a compute node (`pull.sh` handles this).

## When the landscape changes

When SRCC migrates Sherlock login and compute nodes to Rocky 8+ (glibc ≥ 2.28):
- The Apptainer layer becomes unnecessary — `curl https://claude.ai/install.sh | bash` will just work.
- VS Code Remote-SSH will work again.
- The scripts can be simplified by dropping the `apptainer exec --bind ...` wrappers.

Until then, the container approach is the durable solution.

## Troubleshooting

See [`docs/troubleshooting.md`](docs/troubleshooting.md) for the failure modes we hit while building this, with fixes. Highlights:

- `salloc: unrecognized option '--parsable'` — Sherlock's Slurm rejects it; parse job ID from output instead.
- `salloc: unrecognized option '--pty'` — use `srun --pty bash` for interactive allocations.
- `Error for command "exec": invalid argument ... must be formatted as key=value` — use `APPTAINERENV_VAR=...` on the host to auto-pass env vars into the container.
- `Failed to create thread` during `apptainer pull` — you're on a login node; pull on a compute node.
- `GLIBC_2.18 not found` running claude — binary was installed on the host instead of inside the container; reinstall via `apptainer exec` from inside the container.

## Design notes

See [`docs/design.md`](docs/design.md) for the architecture and tradeoffs, and [`docs/setup.md`](docs/setup.md) for the step-by-step install with expected outputs.

## Contributing

Issues and PRs welcome, especially from others running Claude Code on glibc-old HPC environments or SRCC-like shared clusters. If this works for you on another Sherlock-like cluster (Rivanna, SciNet, Wynton, etc.) or another partition, I'd love to hear about it in an issue.

## License

MIT. See [`LICENSE`](LICENSE).

## Acknowledgements

Built by a Stanford PI tired of fighting code-server latency and the stale `claude-code` module, with the help of Claude Code itself as the pair-programming partner.

# Setup

Step-by-step install with expected outputs. If you just want the fast path, the [`README.md`](../README.md) quick start has a condensed version. This document shows every check and verification so you can confirm each layer is working before moving to the next.

All commands run on Sherlock unless explicitly marked `[Laptop]`.

## Prerequisites

- [ ] A Sherlock account with SSH access working (Duo configured, `ssh sherlock.stanford.edu` prompts for password/Duo).
- [ ] Access to a Slurm partition where your lab has dedicated nodes. If you don't know which partition, `sshare -u $USER` lists your accounts.
- [ ] A Claude Code subscription (Pro, Team, or Max) or an Anthropic API key.
- [ ] Claude Code installed on your laptop (for generating the OAuth token).

## 1. Clone this repo

```bash
git clone https://github.com/<your-username>/sherlock-claude-code.git ~/src/sherlock-claude-code
```

## 2. Verify Apptainer and `$GROUP_HOME`

```bash
apptainer --version
echo "$GROUP_HOME"
df -h "$GROUP_HOME" | head -2
```

Expected: an apptainer version string, a path for `$GROUP_HOME`, and `df` output showing at least ~2 GB free.

## 3. Build the Apptainer image

```bash
bash ~/src/sherlock-claude-code/apptainer/pull.sh
```

This allocates a small compute node (4 CPU, 8 GB, 30 min), redirects apptainer's cache and tmp to `$SCRATCH`, and pulls `docker://node:20` to `$GROUP_HOME/singularity_images/claude_ubuntu24.sif`. Takes ~3–5 minutes.

**Why on a compute node, not login?** Login nodes hit per-user thread caps in `mksquashfs` and fail with `Failed to create thread`. The compute node has a fresh cgroup with its own limits.

Expected: at the end, an `ls -lh` line showing a ~350–500 MB `.sif` file.

Verify it's usable:

```bash
apptainer exec "$GROUP_HOME/singularity_images/claude_ubuntu24.sif" bash -c 'ldd --version | head -1; node --version'
```

Expected: glibc 2.36 (Debian bookworm) and `v20.x.x`.

## 4. Install Claude Code inside the container

Must run inside the container so the binary is linked against the newer glibc. `$HOME` is bind-mounted in, so the install persists to NFS after the container exits.

```bash
srun --partition=russpold --mem=4G --time=00:30:00 --pty bash -c 'apptainer exec --bind $HOME "$GROUP_HOME/singularity_images/claude_ubuntu24.sif" bash -c "curl -fsSL https://claude.ai/install.sh | bash"'
```

Adjust `--partition=russpold` to your partition if needed.

Expected: "Setting up Claude Code..." → installation summary mentioning `~/.local/bin/claude`. No glibc errors, because we're inside glibc 2.36.

Verify the binary runs **inside** the container:

```bash
apptainer exec --bind $HOME "$GROUP_HOME/singularity_images/claude_ubuntu24.sif" ~/.local/bin/claude --version
```

Expected: version string like `2.1.114 (Claude Code)`.

And confirm it fails **outside** the container (this is the expected behavior and proves we must always go through apptainer):

```bash
~/.local/bin/claude --version 2>&1 | head -3
```

Expected: `GLIBC_2.XX not found` errors.

## 5. Authenticate (OAuth via team subscription)

Compute nodes are headless; browser-OAuth must happen on a machine with a browser.

**On your laptop:**

```bash
claude setup-token
```

Expected: browser opens → sign in to your subscription account → terminal prints a `sk-ant-oat01-...` token (1-year expiry). Keep the terminal window visible; the token isn't displayed again.

**On Sherlock (in a terminal):**

```bash
mkdir -p ~/.claude && umask 077 && read -rs TOKEN && printf '%s' "$TOKEN" > ~/.claude/oauth_token && chmod 600 ~/.claude/oauth_token && unset TOKEN && ls -la ~/.claude/oauth_token
```

Terminal goes silent after `read -rs`. Paste the token from your laptop, press Enter. Expected: the `ls -la` line showing mode `-rw-------` and a non-zero size. The token is now on Sherlock, never echoed, never in shell history.

**Never commit this file to a repo, never paste it into an LLM conversation, never screenshot it.** If it leaks, revoke it via the Anthropic console or `claude logout` from a signed-in machine, then regenerate.

## 6. Smoke-test end to end from laptop

```bash
ssh sherlock -t 'srun --partition=russpold --mem=2G --time=00:05:00 --pty bash -c "export APPTAINERENV_CLAUDE_CODE_OAUTH_TOKEN=$(cat ~/.claude/oauth_token); apptainer exec --bind \$HOME \$GROUP_HOME/singularity_images/claude_ubuntu24.sif ~/.local/bin/claude -p hello"'
```

Adjust `--partition=russpold` to your partition.

Expected: allocation → a short greeting from Claude. If you see `Not authenticated` or similar, the token file didn't transfer correctly or the `APPTAINERENV_` prefix isn't being picked up. See [`troubleshooting.md`](troubleshooting.md).

**Why `APPTAINERENV_` and not `--env`?** Apptainer's `--env` flag requires `KEY=VALUE` format. The `APPTAINERENV_VAR` prefix on the host auto-imports `VAR` into the container, stripping the prefix.

## 7. Install the launcher scripts

```bash
mkdir -p ~/bin && cp ~/src/sherlock-claude-code/scripts/claude-dev ~/src/sherlock-claude-code/scripts/claude-update ~/bin/ && chmod +x ~/bin/claude-dev ~/bin/claude-update
```

Add `~/bin` to your PATH in your shell rc:

```bash
grep -q 'HOME/bin' ~/.bashrc 2>/dev/null || echo 'export PATH="$HOME/bin:$PATH"' >> ~/.bashrc
```

(Substitute `~/.zshrc` if your login shell is zsh.)

## 8. Verify the full daily-use path

From your laptop:

```bash
ssh sherlock -t '$HOME/bin/claude-dev 01:00:00'
```

Note the single quotes — they keep `$HOME` from expanding on the laptop side.

Expected:
1. `[claude-dev] No live allocation; requesting one (wall=01:00:00 mem=16G on russpold)...`
2. `[claude-dev] Allocated job NNNNN` within ~10 seconds.
3. `[claude-dev] Connecting to <node> (tmux session: claude)`
4. You land in a tmux pane with Claude Code's welcome screen.

Ask claude something trivial (e.g., `What's 2+2?`) to prove it's alive.

Detach tmux with **Ctrl-b d**, then re-run `claude-dev` to confirm reuse:

```bash
ssh sherlock -t '$HOME/bin/claude-dev'
```

Expected: `[claude-dev] Reusing existing job NNNNN` (same job ID); drops you back into the same session.

Release the test allocation:

```bash
ssh sherlock 'scancel -u $USER -n claude-dev'
```

## 9. Verify resume across allocations

```bash
ssh sherlock -t '$HOME/bin/claude-dev'
# Inside claude, ask something memorable:
# "Remember: my favorite phrase is 'purple armadillo 42'. Reply 'ok'."
# Then /exit to close claude, Ctrl-b d to detach tmux.
ssh sherlock 'scancel -u $USER -n claude-dev'
# Allocate a fresh node:
ssh sherlock -t '$HOME/bin/claude-dev'
# Inside the new claude, run /resume (or --resume at startup) and pick the prior conversation.
# Ask: "What was my favorite phrase?"
```

Expected: claude recalls "purple armadillo 42" — proving that conversation persistence survives allocation turnover via NFS-stored history.

## 10. Try a Claude Code update

```bash
ssh sherlock -t '$HOME/bin/claude-update'
```

Expected: 10-min allocation → `claude update` runs → "Already at latest" or a version bump → allocation auto-releases (trap on EXIT). `squeue -u $USER -n claude-update` returns empty afterward.

## Retire the old workflow

- Remove any `module load claude-code` from shell rc files.
- Stop launching claude via Sherlock OnDemand code-server.
- Delete any stale `~/.claude/downloads/` or `~/.claude/local/` from failed native-install attempts.

## Optional: customize defaults

Override any of these in your shell rc or per-invocation:

```bash
export CLAUDE_DEV_PARTITION=owners
export CLAUDE_DEV_MEM=32G
export CLAUDE_DEV_WALL=48:00:00
export CLAUDE_SIF=$GROUP_HOME/my_custom_path/claude_ubuntu24.sif
```

Or pass walltime as a positional arg: `claude-dev 12:00:00`.

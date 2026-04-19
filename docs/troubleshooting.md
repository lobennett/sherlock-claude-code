# Troubleshooting

Failure modes encountered while building this workflow, with root causes and fixes.

## `GLIBC_2.18 not found` when running claude

**Symptom:**
```
~/.local/bin/claude: /lib64/libc.so.6: version `GLIBC_2.18' not found (required by /home/users/.../claude)
~/.local/bin/claude: /lib64/libc.so.6: version `GLIBC_2.24' not found ...
~/.local/bin/claude: /lib64/libc.so.6: version `GLIBC_2.25' not found ...
```

**Cause:** You ran the native Claude Code binary directly on the host OS (CentOS 7, glibc 2.17). The binary was either installed on the host (not inside the container) or it's being invoked outside the container.

**Fix:**
1. Verify `/etc/os-release` shows CentOS 7 (the host) vs Debian/Ubuntu (inside container).
2. Remove any host-installed copy: `rm -rf ~/.local/bin/claude ~/.claude/downloads ~/.claude/local`.
3. Reinstall from inside the container:
   ```bash
   apptainer exec --bind $HOME "$GROUP_HOME/singularity_images/claude_ubuntu24.sif" bash -c 'curl -fsSL https://claude.ai/install.sh | bash'
   ```
4. Always invoke claude via `apptainer exec ...` — the `claude-dev` script does this automatically.

## `salloc: unrecognized option '--pty'`

**Cause:** Sherlock's Slurm build doesn't support `--pty` on `salloc`. Some Slurm versions do; Sherlock's doesn't.

**Fix:** Use `srun --pty bash` instead for interactive allocations. Only `salloc --no-shell` (which doesn't need `--pty`) is used in the scripts.

## `salloc: unrecognized option '--parsable'`

**Cause:** Same Slurm-version mismatch; Sherlock rejects `--parsable`.

**Fix:** Parse the job ID from salloc's output:

```bash
SALLOC_OUT=$(salloc --partition=... --no-shell 2>&1)
JOBID=$(echo "$SALLOC_OUT" | grep -oE '[Gg]ranted job allocation [0-9]+' | head -1 | awk '{print $NF}')
# Fallback if the "Granted" line format changes:
if [[ -z "$JOBID" ]]; then
  JOBID=$(squeue -h -u "$USER" -n "$JOB_NAME" -o %i | head -1)
fi
```

Both `claude-dev` and `claude-update` handle this.

## `apptainer pull` fails with "Failed to create thread"

**Symptom:**
```
INFO:    Creating SIF file...
FATAL:   While making image from oci registry: ... /usr/libexec/apptainer/bin/mksquashfs command failed: exit status 1: FATAL ERROR: Failed to create thread
```

**Cause:** Sherlock login nodes have per-user process/thread caps. `mksquashfs` fans out to all cores by default and hits the limit.

**Fix:** Run the pull from a compute node, where the cgroup gives you your own process slots. `apptainer/pull.sh` does this automatically by wrapping the pull in `srun`.

## Apptainer `--env CLAUDE_CODE_OAUTH_TOKEN` rejected

**Symptom:**
```
Error for command "exec": invalid argument "CLAUDE_CODE_OAUTH_TOKEN" for "--env" flag: CLAUDE_CODE_OAUTH_TOKEN must be formatted as key=value
```

**Cause:** Apptainer's `--env` expects `KEY=VALUE` pairs, not bare variable names.

**Fix options:**
- **Preferred:** use the `APPTAINERENV_` prefix on the host. Apptainer auto-imports `APPTAINERENV_FOO` into the container as `FOO`:
  ```bash
  export APPTAINERENV_CLAUDE_CODE_OAUTH_TOKEN=$(cat ~/.claude/oauth_token)
  apptainer exec --bind $HOME $SIF ~/.local/bin/claude
  ```
- **Alternative:** `--env KEY=VALUE` with shell substitution:
  ```bash
  apptainer exec --env CLAUDE_CODE_OAUTH_TOKEN="$(cat ~/.claude/oauth_token)" --bind $HOME $SIF ~/.local/bin/claude
  ```
- **Alternative:** `--env-file FILE` loading `KEY=VALUE` lines from a file.

## VS Code Remote-SSH segfaults on connect

**Symptom:** Extension log shows `Segmentation fault` trying to run `code-<commit>` or the `cli-alpine-x64` binary. "Failed to parse remote port from server output."

**Cause:** VS Code 1.99+ (March 2025) requires glibc ≥ 2.28 for its remote server. Sherlock login nodes are glibc 2.17. The alpine-x64 fallback (which is musl-linked) also segfaults on Sherlock's 3.10 kernel — unclear exact reason, but the combination is unsupported.

**Fix:** There isn't a clean one. Three options in order of practicality:

1. **Use any native terminal** (iTerm2, Terminal.app, Ghostty) and invoke `claude-dev` directly. You lose the same-window file editor but keep everything else. Recommended.
2. **Build a sysroot with newer glibc and configure VS Code to use it.** Microsoft documents this in their Remote Development FAQ. Non-trivial setup; you're maintaining a private rootfs.
3. **Downgrade your laptop VS Code to 1.85** (last release supporting glibc 2.17 remote). Not recommended — you lose local editor updates for the sake of one remote host.

This constraint dissolves when Sherlock migrates login nodes to Rocky 8+ (glibc 2.28).

## `claude -p hello` returns "Not authenticated"

**Cause:** The `CLAUDE_CODE_OAUTH_TOKEN` environment variable didn't reach claude inside the container.

**Fix checklist:**
1. `ls -la ~/.claude/oauth_token` — file exists, mode `-rw-------`, non-zero size?
2. `cat ~/.claude/oauth_token | head -c 20` — starts with `sk-ant-oat01-`?
3. Confirm you're using `APPTAINERENV_CLAUDE_CODE_OAUTH_TOKEN` (prefix) on the host, not a bare export of `CLAUDE_CODE_OAUTH_TOKEN`.
4. Check the token hasn't expired (1-year lifetime) or been revoked.

## `ssh sherlock -t ~/bin/claude-dev: No such file or directory`

**Cause:** The `~` expanded on the laptop (to `/Users/<you>/bin/claude-dev`) before ssh sent the command. Sherlock then tries to run that non-existent path.

**Fix:** Quote the path so it expands on Sherlock:

```bash
ssh sherlock -t '$HOME/bin/claude-dev'
```

Or use an absolute remote path: `ssh sherlock -t '/home/users/<you>/bin/claude-dev'`.

## OAuth token accidentally ended up somewhere it shouldn't

**If the token appears in:** git history, chat transcripts, screenshots, shared logs, Slack, pastebin, anywhere:

1. **Revoke it immediately.** `claude logout` from a signed-in machine, or via the Anthropic console.
2. Generate a new one: `claude setup-token`.
3. Provision it to Sherlock using the `read -rs` pipe pattern that doesn't echo or log.
4. If it was committed to git, rewrite history with `git filter-repo` or `git filter-branch` and force-push. The revoked token is useless to attackers but still shouldn't linger publicly.

The token grants 1 year of subscription-backed API access against your account. Treat leaks as seriously as you would a password.

## `~/.claude/projects/` fills up over time

**Cause:** Every Claude Code conversation saves a `.jsonl` file in `~/.claude/projects/<encoded-cwd>/`. These accumulate.

**Fix:** Periodically prune old ones:

```bash
# Delete project dirs older than 90 days (adjust as needed)
find ~/.claude/projects -mindepth 1 -maxdepth 1 -type d -mtime +90 -exec rm -rf {} \;
```

Or archive specific ones to scratch/oak before deleting.

## My $HOME is full

Sherlock's per-user HOME quota is typically 15 GB. If claude installs, sessions, and caches are pushing you near the limit:

1. Check sizes: `du -sh ~/.claude ~/.local ~/.npm ~/.cache 2>/dev/null | sort -h`
2. Purge claude downloads: `rm -rf ~/.claude/downloads`
3. Purge old Claude Code versions: `ls -lh ~/.local/share/claude/versions/` and delete old ones; `~/.local/bin/claude` symlinks to whichever is current.
4. Move the `.sif` to `$GROUP_HOME` if you accidentally pulled to `$HOME`.
5. Move `~/.claude/projects/` to `$OAK` or `$SCRATCH` and symlink (tradeoff: session resume across purges).

## Partition is always saturated

**Current behavior:** `claude-dev` surfaces the `salloc` queue wait and lets you decide.

**Options:**
- Wait — most partitions clear within minutes.
- Override partition per-invocation: `CLAUDE_DEV_PARTITION=normal claude-dev`.
- Fall back to the module: `ssh sherlock -t 'module load claude-code && claude'` (but you'll get whatever version SRCC has pinned, and you're running on a login node, which is out of policy for long work).
- Request higher QoS from SRCC or your PI.

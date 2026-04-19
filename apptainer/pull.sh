#!/usr/bin/env bash
# pull.sh: build the Apptainer image on a Sherlock compute node.
# Login nodes hit per-user thread caps during mksquashfs, so this always
# allocates a small compute node and redirects apptainer's cache/tmp to $SCRATCH.
#
# Env overrides:
#   CLAUDE_DEV_PARTITION   (default: russpold)
#   CLAUDE_SIF             (default: $GROUP_HOME/singularity_images/claude_ubuntu24.sif)
#   CLAUDE_BASE_IMAGE      (default: docker://node:20)
set -euo pipefail

PARTITION="${CLAUDE_DEV_PARTITION:-russpold}"
SIF_PATH="${CLAUDE_SIF:-$GROUP_HOME/singularity_images/claude_ubuntu24.sif}"
BASE_IMAGE="${CLAUDE_BASE_IMAGE:-docker://node:20}"

if [[ -f "$SIF_PATH" ]]; then
  echo "[pull.sh] Image already exists at $SIF_PATH" >&2
  echo "[pull.sh] Delete it first if you want to rebuild, or set CLAUDE_SIF to a different path." >&2
  exit 0
fi

mkdir -p "$(dirname "$SIF_PATH")"

echo "[pull.sh] Pulling $BASE_IMAGE → $SIF_PATH on partition=$PARTITION..." >&2

srun --partition="$PARTITION" --mem=8G --cpus-per-task=4 --time=00:30:00 --pty bash -c "
  set -euo pipefail
  export APPTAINER_CACHEDIR=\$SCRATCH/apptainer-cache
  export APPTAINER_TMPDIR=\$SCRATCH/apptainer-tmp
  mkdir -p \"\$APPTAINER_CACHEDIR\" \"\$APPTAINER_TMPDIR\"
  apptainer pull \"$SIF_PATH\" \"$BASE_IMAGE\"
  ls -lh \"$SIF_PATH\"
"

echo "[pull.sh] Done." >&2

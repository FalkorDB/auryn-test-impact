#!/usr/bin/env bash
# Build Auryn wheels from a local checkout, for the action to install instead of PyPI.
# AURYN_SRC defaults to the test-impact worktree.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
src="${AURYN_SRC:-$HOME/Dev/temp/wt-tia}"
rm -rf "$here/wheels" && mkdir -p "$here/wheels"
(cd "$src" && uv build --all-packages --wheel -q -o "$here/wheels")
echo "$(ls "$here/wheels" | wc -l | tr -d ' ') wheels from $src at $(git -C "$src" rev-parse --short HEAD)"

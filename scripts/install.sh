#!/usr/bin/env bash
# Install Auryn into its own virtualenv, so it never touches the project's Python.
set -euo pipefail
venv="$RUNNER_TEMP/auryn-venv"
"$PY" -m venv "$venv"
"$venv/bin/pip" install --quiet --upgrade pip
if [ -n "$WHEELS" ]; then
  # Development: wheels built from a local checkout (dev/build-wheels.sh).
  "$venv/bin/pip" install --quiet "$WHEELS"/*.whl
else
  "$venv/bin/pip" install --quiet "falkordb-auryn${VERSION:+==$VERSION}"
fi
# Only the auryn command goes on PATH: the venv's python must not shadow the project's,
# whose pytest `auryn coverage collect` runs.
mkdir -p "$RUNNER_TEMP/auryn-bin"
ln -sf "$venv/bin/auryn" "$RUNNER_TEMP/auryn-bin/auryn"
echo "$RUNNER_TEMP/auryn-bin" >> "$GITHUB_PATH"
"$venv/bin/auryn" --version 2>/dev/null || true

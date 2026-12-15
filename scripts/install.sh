#!/usr/bin/env bash
# Install Auryn into its own virtualenv, so it never touches the project's Python.
set -euo pipefail
venv="$RUNNER_TEMP/auryn-venv"
# uv (from the setup-uv step) installs in ~3 s what pip takes ~30 s for. --python takes the given
# interpreter if it is 3.12+, else uv fetches a 3.12.
uv venv --quiet --python "$("$PY" -c 'import sys; print(sys.executable if sys.version_info >= (3, 12) else "3.12")' 2>/dev/null || echo 3.12)" "$venv"
if [ -n "$WHEELS" ]; then
  # Development: wheels built from a local checkout (dev/build-wheels.sh).
  extra=(); [ "$EMBEDDED" = true ] && extra=(--find-links "$WHEELS" "auryn-core[embedded]")
  VIRTUAL_ENV="$venv" uv pip install --quiet "$WHEELS"/*.whl ${extra[@]+"${extra[@]}"}
else
  pkg="falkordb-auryn"; [ "$EMBEDDED" = true ] && pkg="falkordb-auryn[embedded]"
  spec=">=1.4.0"; [ -n "$VERSION" ] && spec="==$VERSION"   # 1.4.0: selects from the commit its coverage is of; Jest and Vitest
  VIRTUAL_ENV="$venv" uv pip install --quiet "$pkg$spec"
fi
# Only the auryn command goes on PATH: the venv's python must not shadow the project's,
# whose pytest `auryn coverage collect` runs.
mkdir -p "$RUNNER_TEMP/auryn-bin"
ln -sf "$venv/bin/auryn" "$RUNNER_TEMP/auryn-bin/auryn"
echo "$RUNNER_TEMP/auryn-bin" >> "$GITHUB_PATH"

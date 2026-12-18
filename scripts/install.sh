#!/usr/bin/env bash
# Install Auryn into its own virtualenv, so it never touches the project's Python.
set -euo pipefail
# This runs in the checkout, which on a pull request is the PR's: uv must not read its uv.toml or
# pyproject.toml ([tool.uv] index-url, sources...), which could change where Auryn comes from.
export UV_NO_CONFIG=1
venv="$RUNNER_TEMP/auryn-venv"
# uv (from the setup-uv step) installs in ~3 s what pip takes ~30 s for. --python takes the given
# interpreter if it is 3.12+, else uv fetches a 3.12.
uv venv --quiet --python "$("$PY" -I -c 'import sys; print(sys.executable if sys.version_info >= (3, 12) else "3.12")' 2>/dev/null || echo 3.12)" "$venv"
if [ -n "$WHEELS" ]; then
  # Development: wheels built from a local checkout (dev/build-wheels.sh).
  extra=(); [ "$EMBEDDED" = true ] && extra=(--find-links "$WHEELS" "auryn-core[embedded]")
  VIRTUAL_ENV="$venv" uv pip install --quiet "$WHEELS"/*.whl ${extra[@]+"${extra[@]}"}
else
  # Lean: Auryn's core, then only the language plugins this repository needs. Test selection reads
  # the code the tests run; the infrastructure plugins (Kubernetes, Terraform, Docker, CI, HTTP
  # links...) only add ingest time. The core's own plugin catalog says which plugin reads which
  # file type, so this list never goes stale here.
  pkg="auryn-core"; [ "$EMBEDDED" = true ] && pkg="auryn-core[embedded]"
  spec=">=1.4.0"; [ -n "$VERSION" ] && spec="==$VERSION"   # 1.4.0: selects from the commit its coverage is of; Jest and Vitest
  VIRTUAL_ENV="$venv" uv pip install --quiet "$pkg$spec"
  if [ -n "$LANGUAGES" ]; then
    plugins=$(for l in $LANGUAGES; do echo "auryn-${l#auryn-}"; done)
  else
    plugins=$(git ls-files -z 2>/dev/null | "$venv/bin/python" -I -c '
import os, sys
from auryn.core.plugins import PLUGIN_PACKAGES
# Suffixes the plugins read that the catalog of Auryn <= 1.5.0 leaves out.
catalog = {".mts": "auryn-typescript", ".cts": "auryn-typescript", ".ipp": "auryn-cpp",
           ".tpp": "auryn-cpp", ".inl": "auryn-cpp", ".cshtml": "auryn-csharp", **PLUGIN_PACKAGES}
suffixes = {os.path.splitext(p)[1].lower() for p in sys.stdin.read().split("\0") if p}
print("\n".join(sorted({catalog[s] for s in suffixes if s in catalog})))')
  fi
  core=$("$venv/bin/python" -I -c 'import importlib.metadata as m; print(m.version("auryn-core"))')
  if [ -n "$plugins" ]; then
    # at the core's version: a release publishes every plugin at it
    VIRTUAL_ENV="$venv" uv pip install --quiet $(for p in $plugins; do echo "$p==$core"; done)
  fi
  langs=$(echo $plugins | sed 's/auryn-//g')
  echo "Auryn $core with: $langs"
  # The graph cache is keyed on the plugin set: a graph built with another set would keep the nodes
  # of a language no plugin now cleans up.
  echo "plugins=$(echo "${langs:-none}" | tr ' ' '.')" >> "$GITHUB_OUTPUT"
fi
[ -n "$WHEELS" ] && echo "plugins=dev" >> "$GITHUB_OUTPUT"
# Only the auryn command goes on PATH: the venv's python must not shadow the project's,
# whose pytest `auryn coverage collect` runs.
mkdir -p "$RUNNER_TEMP/auryn-bin"
ln -sf "$venv/bin/auryn" "$RUNNER_TEMP/auryn-bin/auryn"
echo "$RUNNER_TEMP/auryn-bin" >> "$GITHUB_PATH"

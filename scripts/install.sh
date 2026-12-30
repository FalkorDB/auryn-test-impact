#!/usr/bin/env bash
# Install Auryn into its own virtualenv, so it never touches the project's Python.
set -euo pipefail
# This runs in the checkout, which on a pull request is the PR's: uv must not read its uv.toml or
# pyproject.toml ([tool.uv] index-url, sources...), which could change where Auryn comes from.
export UV_NO_CONFIG=1
venv="$RUNNER_TEMP/auryn-venv"
# Each release of the action runs one Auryn version, the one in AURYN_VERSION: the action's version
# decides Auryn's, and @v1 moves to a newer Auryn only with a new action release. Every Auryn dist
# installed below is pinned to it (a release publishes the core and every plugin at one version).
pin=$(tr -d '[:space:]' < "$(dirname "$0")/../AURYN_VERSION")
if ! [[ "$pin" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "::error title=Auryn test impact::AURYN_VERSION holds '$pin', not a version."; exit 1
fi
# The auryn-version input is gone: the action's own version picks Auryn's.
if [ -n "${VERSION:-}" ]; then
  echo "::warning title=Auryn test impact::The auryn-version input ('$(tr -cd '[:alnum:]._+-' <<<"$VERSION")') is deprecated and ignored: this release of the action runs Auryn $pin. To run another Auryn, use the action release that pins it (the releases page lists each one's)."
fi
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
  VIRTUAL_ENV="$venv" uv pip install --quiet "$pkg==$pin"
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
  if [ -n "$plugins" ]; then
    # (a plugin that needs another, auryn-cuda on auryn-cpp, names it at its own version: the pin too)
    VIRTUAL_ENV="$venv" uv pip install --quiet "$pkg==$pin" $(for p in $plugins; do echo "$p==$pin"; done)
  fi
  # Nothing floats: every Auryn dist in the virtualenv is at the pin.
  off=$("$venv/bin/python" -I -c '
import importlib.metadata as m, sys
names = ((d.metadata["Name"] or "", d.version) for d in m.distributions())
print(" ".join(sorted({n + "==" + v for n, v in names
                       if n.lower().startswith(("auryn-", "falkordb-auryn")) and v != sys.argv[1]})))' "$pin")
  if [ -n "$off" ]; then
    echo "::error title=Auryn test impact::Auryn $pin is pinned, but the install holds: $off"; exit 1
  fi
  langs=$(echo $plugins | sed 's/auryn-//g')
  echo "Auryn $pin (pinned by this release of the action) with: $langs"
  # The graph cache is keyed on the plugin set: a graph built with another set would keep the nodes
  # of a language no plugin now cleans up.
  echo "plugins=$(echo "${langs:-none}" | tr ' ' '.')" >> "$GITHUB_OUTPUT"
fi
[ -n "$WHEELS" ] && echo "plugins=dev" >> "$GITHUB_OUTPUT"
# The Auryn that runs (dev wheels: theirs), for the summary, the comment and telemetry
version=$("$venv/bin/python" -I -c 'import importlib.metadata as m; print(m.version("auryn-core"))' 2>/dev/null || echo "$pin")
echo "version=$version" >> "$GITHUB_OUTPUT"
# Only the auryn command goes on PATH: the venv's python must not shadow the project's,
# whose pytest `auryn coverage collect` runs.
mkdir -p "$RUNNER_TEMP/auryn-bin"
ln -sf "$venv/bin/auryn" "$RUNNER_TEMP/auryn-bin/auryn"
echo "$RUNNER_TEMP/auryn-bin" >> "$GITHUB_PATH"

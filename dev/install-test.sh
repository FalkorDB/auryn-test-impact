#!/usr/bin/env bash
# Offline check of scripts/install.sh: on a pull request it runs in the PR's checkout, so uv must
# not read the checkout's uv.toml / pyproject.toml, and the interpreter probe runs isolated (-I).
# Fakes `uv` and the interpreter; no network.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
mkdir -p "$t/bin" "$t/wheels" "$t/repo" "$t/tmp"
touch "$t/wheels/auryn_core-0-py3-none-any.whl"
cat > "$t/bin/uv" <<'SH'
#!/usr/bin/env bash
echo "UV_NO_CONFIG=${UV_NO_CONFIG:-} $*" >> "$LOG"
[ "$1" = venv ] && mkdir -p "${@: -1}/bin" && touch "${@: -1}/bin/auryn"
exit 0
SH
cat > "$t/bin/py" <<'SH'
#!/usr/bin/env bash
echo "PY $*" >> "$LOG"
echo /usr/bin/python3.12
SH
chmod +x "$t/bin/uv" "$t/bin/py"
# the PR's checkout pointing uv at another index
printf '[tool.uv]\nindex-url = "https://evil.example/simple"\n' > "$t/repo/pyproject.toml"
export LOG="$t/log" PATH="$t/bin:$PATH" RUNNER_TEMP="$t/tmp" GITHUB_OUTPUT="$t/out" GITHUB_PATH="$t/path" \
  PY=py WHEELS="$t/wheels" EMBEDDED=false VERSION="" LANGUAGES=""
(cd "$t/repo" && "$here/../scripts/install.sh")
fails=0
if grep -qv '^UV_NO_CONFIG=1 ' <<<"$(grep '^UV_NO_CONFIG=' "$LOG")"; then echo "FAIL uv reads the checkout's config"; fails=1
else echo "ok   uv ignores the checkout's config"; fi
if grep -q '^PY -I -c ' "$LOG"; then echo "ok   interpreter probe isolated"; else echo "FAIL interpreter probe not isolated"; fails=1; fi
[ "$fails" -eq 0 ] && echo "all passed" || exit 1

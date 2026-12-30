#!/usr/bin/env bash
# Offline check of scripts/install.sh: on a pull request it runs in the PR's checkout, so uv must
# not read the checkout's uv.toml / pyproject.toml, and the interpreter probe runs isolated (-I).
# And the pin: Auryn's core and every plugin at AURYN_VERSION, the auryn-version input only warned
# about, an install holding another Auryn version refused. Fakes `uv` and the interpreters; no network.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
mkdir -p "$t/bin" "$t/wheels" "$t/repo" "$t/tmp"
touch "$t/wheels/auryn_core-0-py3-none-any.whl"
cat > "$t/bin/uv" <<'SH'
#!/usr/bin/env bash
echo "UV_NO_CONFIG=${UV_NO_CONFIG:-} $*" >> "$LOG"
if [ "$1" = venv ]; then
  mkdir -p "${@: -1}/bin" && touch "${@: -1}/bin/auryn"
  # the venv's python: the installed core's version; the Auryn dists off the pin (FAKE_OFF)
  printf '#!/usr/bin/env bash\ncase "$*" in *distributions*) echo "${FAKE_OFF:-}" ;; *m.version*) echo "$(cat "%s")" ;; esac\n' \
    "$PIN_FILE" > "${@: -1}/bin/python"
  chmod +x "${@: -1}/bin/python"
fi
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
export PIN_FILE="$here/../AURYN_VERSION" LOG="$t/log" PATH="$t/bin:$PATH" RUNNER_TEMP="$t/tmp" GITHUB_OUTPUT="$t/out" GITHUB_PATH="$t/path" \
  PY=py WHEELS="$t/wheels" EMBEDDED=false VERSION="" LANGUAGES=""
(cd "$t/repo" && "$here/../scripts/install.sh")
fails=0
if grep -qv '^UV_NO_CONFIG=1 ' <<<"$(grep '^UV_NO_CONFIG=' "$LOG")"; then echo "FAIL uv reads the checkout's config"; fails=1
else echo "ok   uv ignores the checkout's config"; fi
if grep -q '^PY -I -c ' "$LOG"; then echo "ok   interpreter probe isolated"; else echo "FAIL interpreter probe not isolated"; fails=1; fi

# PyPI (no wheels): the core and the plugins at the pin, whatever auryn-version says
pin=$(cat "$here/../AURYN_VERSION")

: > "$LOG"; : > "$GITHUB_OUTPUT"
warn=$(cd "$t/repo" && WHEELS="" EMBEDDED=true VERSION="1.2.3" LANGUAGES="python cuda" "$here/../scripts/install.sh")
installs=$(grep ' pip install ' "$LOG")
if grep -q "auryn-core\[embedded\]==$pin\$" <<<"$(head -1 <<<"$installs")" &&
   grep -q " auryn-core\[embedded\]==$pin auryn-python==$pin auryn-cuda==$pin\$" <<<"$installs"; then
  echo "ok   the core and every plugin at the pin ($pin)"
else echo "FAIL not pinned: $installs"; fails=1; fi
if grep -q '==1.2.3' "$LOG"; then echo "FAIL auryn-version was installed"; fails=1
elif grep -q "^::warning title=Auryn test impact::The auryn-version input ('1.2.3') is deprecated and ignored: this release of the action runs Auryn $pin" <<<"$warn"; then
  echo "ok   auryn-version: ignored, with a warning naming the pin"
else echo "FAIL no deprecation warning: $warn"; fails=1; fi
if grep -qx "version=$pin" "$GITHUB_OUTPUT" && grep -qx "plugins=python.cuda" "$GITHUB_OUTPUT"; then echo "ok   version and plugins outputs"
else echo "FAIL outputs: $(cat "$GITHUB_OUTPUT")"; fails=1; fi
if (cd "$t/repo" && WHEELS="" EMBEDDED=false VERSION="" LANGUAGES="python" "$here/../scripts/install.sh") | grep -q '::warning'; then
  echo "FAIL a warning without auryn-version"; fails=1
else echo "ok   no warning without auryn-version"; fi
# The real check (install.sh's own Python) on .dist-info fixtures: Auryn dists off the pin are
# named, those at it and other packages aren't
site="$t/site"
dist() { mkdir -p "$site/$1-$2.dist-info"; printf 'Metadata-Version: 2.1\nName: %s\nVersion: %s\n' "$1" "$2" > "$site/$1-$2.dist-info/METADATA"; }
dist auryn-core "$pin"; dist auryn_python "$pin"; dist falkordb-auryn 1.0.0; dist auryn-cpp 9.9.9; dist requests 2.0.0; dist Auryn-Go 0.1
code=$(sed -n "/^  off=\$(\"\$venv\/bin\/python\" -I -c '\$/,/' \"\$pin\")\$/p" "$here/../scripts/install.sh" | sed "1d;\$s/' \"\\\$pin\")\$//")   # (the program between the quotes)
got=$(python3 -I -S -c "import sys; sys.path[:0] = [sys.argv.pop(1)]
$code" "$site" "$pin")
if [ "$got" = "Auryn-Go==0.1 auryn-cpp==9.9.9 falkordb-auryn==1.0.0" ]; then echo "ok   the check names the Auryn dists off the pin, only them"
else echo "FAIL the check names: '$got'"; fails=1; fi
# an install holding another Auryn version (a dependency floating) fails the step
if out=$(cd "$t/repo" && FAKE_OFF="auryn-cpp==9.9.9" WHEELS="" EMBEDDED=false VERSION="" LANGUAGES="cuda" "$here/../scripts/install.sh" 2>&1); then
  echo "FAIL an install off the pin passed"; fails=1
elif grep -q "::error title=Auryn test impact::Auryn $pin is pinned, but the install holds: auryn-cpp==9.9.9" <<<"$out"; then
  echo "ok   an install off the pin fails"
else echo "FAIL off the pin, but: $out"; fails=1; fi
[ "$fails" -eq 0 ] && echo "all passed" || exit 1

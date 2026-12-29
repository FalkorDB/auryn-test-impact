#!/usr/bin/env bash
# bounded() in scripts/run.sh, the selection's time limit: the real helper on a real command, with
# GNU timeout where the system has it and perl's alarm where it doesn't (macOS).
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd); t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
eval "$(sed -n '/^bounded() {$/,/^}$/p;/^timed_out() {/p' "$here/../scripts/run.sh")"
type bounded >/dev/null 2>&1 || { echo "FAIL: bounded() not found in run.sh"; exit 1; }
fails=0
check() { local name=$1; shift; if "$@"; then echo "ok   $name"; else echo "FAIL $name"; fails=$((fails + 1)); fi; }
run() { rc=0; got=$(bounded "$@") || rc=$?; }
paths() {  # $1 = label; PATH as given
  SELECTION_TIMEOUT=1 _BOUNDED_SECONDS=1 run sleep 5
  check "$1: past the limit: 124" timed_out "$rc"
  SELECTION_TIMEOUT=1 _BOUNDED_SECONDS=5 run sh -c 'echo out; exit 3'
  check "$1: in time: its output and exit code" test "$rc:$got" = "3:out"
  SELECTION_TIMEOUT=0 _BOUNDED_SECONDS=1 run sh -c 'sleep 2; echo done'
  check "$1: 0: no limit" test "$rc:$got" = "0:done"
  SELECTION_TIMEOUT=08 _BOUNDED_SECONDS=5 run sh -c 'echo eight'
  check "$1: 08 is a number (decimal)" test "$rc:$got" = "0:eight"
}
paths "system PATH"
# without GNU timeout (macOS): perl's alarm
mkdir "$t/bin"; for c in sh sleep perl; do ln -s "$(command -v $c)" "$t/bin/$c"; done
PATH="$t/bin" paths "perl only"
rc=0; (SELECTION_TIMEOUT=x bounded true) 2>/dev/null || rc=$?
check "not a number: refused" test "$rc" = 1
[ "$fails" = 0 ] && echo "all passed"; exit "$fails"

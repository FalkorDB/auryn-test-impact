#!/usr/bin/env bash
# fetch() in scripts/run.sh: retries a failed `git fetch`, and still fails when every try does.
set -u
here=$(cd "$(dirname "$0")" && pwd); work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
eval "$(grep -E '^fetch\(\) \{.*\}$' "$here/../scripts/run.sh" || sed -n '/^fetch() {$/,/^}$/p' "$here/../scripts/run.sh")"
type fetch >/dev/null 2>&1 || { echo "FAIL: fetch() not found in run.sh"; exit 1; }
export FETCH_RETRY_SECS=0
have() { [ -e "$work/have-$1" ]; }
fails=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1 (got $2, want $3)"; fails=$((fails+1)); fi; }
# a fake git that fails its first $FAILS calls, then "fetches" (creates the commit)
git() { local n; n=$(cat "$work/calls" 2>/dev/null || echo 0); n=$((n+1)); echo $n > "$work/calls"
        [ "$n" -le "$FAILS" ] && return 128; touch "$work/have-${*: -1}"; [ "${LIE:-0}" = 1 ] && return 1; return 0; }
FAILS=2; rm -f "$work/calls"; fetch abc; check "two failures, then a fetch: success" $? 0
check "  ... after three tries" "$(cat "$work/calls")" 3
rm -f "$work"/have-*; FAILS=5; rm -f "$work/calls"; fetch def; check "every try fails: failure" $? 1
check "  ... after three tries, no more" "$(cat "$work/calls")" 3
# a fetch that gets the commit but exits non-zero (say, a later step of it fails) still counts
rm -f "$work"/have-*; FAILS=2; LIE=1; rm -f "$work/calls"; fetch jkl; check "the last try gets the commit but fails: success" $? 0
LIE=0
touch "$work/have-ghi"; rm -f "$work/calls"; fetch ghi; check "already present: no fetch" "$(cat "$work/calls" 2>/dev/null || echo 0)" 0
[ $fails = 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }

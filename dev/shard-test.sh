#!/usr/bin/env bash
# shellcheck disable=SC2034,SC2154,SC2329  # variables and stubs the sourced functions read
# Recording in shards, offline: the inputs' checks, the shards' decision (decide() in scripts/run.sh,
# against a stubbed `auryn tests-for`), the plan each shard writes and the merge job's checks of the
# downloaded shards (scripts/shard.sh). No network, no Auryn.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd); t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
# shellcheck source=scripts/shard.sh
. "$here/../scripts/shard.sh"
# shellcheck source=scripts/report.sh
. "$here/../scripts/report.sh"   # picked()
eval "$(sed -n '/^decide() {$/,/^}$/p;/^big() {/,/^}$/p;/^why_all() {/,/^}$/p;/^coverage_holds() {/,/^}$/p;/^timed_out() {/p' "$here/../scripts/run.sh")"
type decide >/dev/null 2>&1 || { echo "FAIL: decide() not found in run.sh"; exit 1; }
fails=0
check() {  # name, then a command that must succeed
  local name=$1; shift
  if "$@"; then echo "ok   $name"; else echo "FAIL $name"; fails=$((fails + 1)); fi
}
has() { grep -qF -- "$2" <<<"$1"; }
merges() { check_shards "$@" >/dev/null; }

# --- the inputs
inputs() { SHARD=$1 MERGE=$2 SHARDS=$3 SHARD_ARGS=$4 shard_inputs_error; }
check "no shard inputs: no problem"      test -z "$(inputs "" false "" "")"
check "a shard: no problem"              test -z "$(inputs unit false "" "-m unit")"
check "merge with a count: no problem"   test -z "$(inputs "" true 3 "")"
check "merge with names: no problem"     test -z "$(inputs "" true "unit slow-1 rest" "")"
check "shard and merge together: refused" has "$(inputs a true 2 "")" "different jobs"
check "a shard name with a slash: refused" has "$(inputs "a/b" false "" "")" "letters, digits"
check "merge without shards: refused"     has "$(inputs "" true "" "")" "merge needs shards"
check "shards with a comma: refused"      has "$(inputs "" true "a,b" "")" "a number, or the shards' names"
check "shard-args without shard: refused" has "$(inputs "" false "" "-m x")" "shard-args goes with shard"
check "merge not a boolean: refused"      has "$(inputs "" yes "2" "")" "true or false"

# --- decide(): the same graph and diff give every shard the same decision
list="$t/list"; RUN_ALL_ABOVE=90
fetch() { [ "$1" != gone ]; }
fetch_covered() { :; }
git() { echo head1; }   # git rev-parse HEAD
auryn() { echo "$SEL"; }
bounded() { "$@"; }   # (the time limit: below)
EVENT=push SEL='{"tests": {"t/a.py::test_1": [], "t/b.py::test_2": []}, "run_all": [], "known_tests": 40, "diffed_from": "cov0"}'
decide g prev0
check "incremental: no reason to record everything" test -z "$why"
check "incremental: the selection listed" test "$(paste -sd' ' "$list")" = "t/a.py::test_1 t/b.py::test_2"
check "incremental: --since the covered commit" test "${since[*]}" = "--since cov0"
cp "$list" "$t/list1"; decide g prev0
check "a second shard: the same tests" cmp -s "$list" "$t/list1"
EVENT=schedule decide g prev0;  check "a scheduled run: full"  has "$why" "a schedule run records every test"
EVENT=push decide g "";          check "no graph yet: full"     test "$why" = "a new graph"
decide g gone;                   check "its commit gone: full"  test "$why" = "a new graph"
SEL='{"tests": {}, "run_all": ["pyproject.toml"], "known_tests": 40}'; decide g prev0
check "a build file changed: full" test "$why" = "pyproject.toml changed"
bounded() { return 124; }; decide g prev0
check "the selection timed out: full" has "$why" "the test selection took longer than"
bounded() { "$@"; }
# full-recording: code -- a push whose whole-suite files are no code keeps the other tests' coverage
SEL='{"tests": {"t/a.py::test_1": []}, "run_all": [".github/workflows/ci.yml", "uv.lock"], "run_all_code": [], "run_all_rest": {"selected_tests": 1, "time": {"timed_tests": 40, "all_s": 400, "selected_timed": 1, "selected_s": 5}}, "known_tests": 40, "selected_tests": 40, "diffed_from": "cov0"}'
decide g prev0; check "no code, full-recording any (the default): full" test "$why" = ".github/workflows/ci.yml, uv.lock changed"
FULL_RECORDING=code decide g prev0
check "no code, full-recording code: incremental" test -z "$why"
check "  ... the rest of the selection listed" test "$(paste -sd' ' "$list")" = "t/a.py::test_1"
check "  ... --since the covered commit" test "${since[*]}" = "--since cov0"
check "  ... and why every test isn't recorded" test "$not_code" = ".github/workflows/ci.yml, uv.lock changed"
check "  ... telemetry counts the rest, not every test" test "$(jq -c '[.selected_tests, .time.selected_s, .run_all]' <<<"$sel")" = '[1,5,[]]'
SEL='{"tests": {}, "run_all": ["pkg/m.py"], "run_all_code": ["pkg/m.py"], "known_tests": 40}'
FULL_RECORDING=code decide g prev0; check "code, full-recording code: full" test "$why" = "pkg/m.py changed"
SEL='{"tests": {}, "run_all": ["uv.lock"], "known_tests": 40}'
FULL_RECORDING=code decide g prev0; check "an Auryn without run_all_code: full" test "$why" = "uv.lock changed"
SEL='{"tests": {}, "run_all": ["uv.lock"], "run_all_code": [], "known_tests": 40}'
FULL_RECORDING=code decide g prev0; check "an Auryn without run_all_rest (its selection incomplete): full" test "$why" = "uv.lock changed"
SEL='{"tests": {"a": [], "b": []}, "run_all": ["uv.lock"], "run_all_code": [], "run_all_rest": {"selected_tests": 2, "known_tests": 2, "time": null}, "known_tests": 1, "selected_tests": 1}'
FULL_RECORDING=code decide g prev0; check "no code, but the rest is big: full" test "$why" = "2 of 2 tests changed"
SEL='{"tests": {"a": []}, "run_all": ["uv.lock"], "run_all_code": [], "run_all_rest": {"selected_tests": 1, "time": null}, "known_tests": 40, "selected_tests": 40}'
FULL_RECORDING=code decide g prev0; check "no code: the rest's size, not selected_tests (every test)" test -z "$why"
SEL='{"tests": {"a": []}, "run_all": ["uv.lock"], "run_all_code": [], "run_all_rest": {"selected_tests": 38, "time": null}, "known_tests": 40, "selected_tests": 40}'
FULL_RECORDING=code decide g prev0; check "no code: the rest counted by case (one test, 38 of 40 cases): full" test "$why" = "38 of 40 tests changed"
EVENT=schedule FULL_RECORDING=code decide g prev0; check "a scheduled run: full, full-recording code too" has "$why" "a schedule run records every test"
SEL='{"tests": {"a": [], "b": []}, "run_all": [], "known_tests": 2}'; decide g prev0
check "a big selection: full" test "$why" = "2 of 2 tests changed"
SEL='{"tests": {}, "run_all": [], "known_tests": 0}'; decide g prev0
check "no coverage yet: full" test "$why" = "no coverage recorded yet"
SEL='{"tests": {}, "run_all": [], "known_tests": 40, "diffed_from": "cov0"}'; decide g prev0
check "nothing selected: incremental, an empty list" test -z "$why" -a ! -s "$list"
unset -f git

# --- the plans and the merge job's checks
H1=$(printf "a%.0s" {1..40}) H2=$(printf "b%.0s" {1..40})   # commit ids
P0=$(printf "c%.0s" {1..40}) P5=$(printf "f%.0s" {1..40}) P8=$(printf "e%.0s" {1..40}) P9=$(printf "d%.0s" {1..40}) C0=$(printf "1%.0s" {1..40})
shards="$t/shards"
mk() {  # name head prev why since tests...
  local d="$shards/auryn-shard-$1" n=$1 head=$2 prev=$3 why=$4 since=$5; shift 5
  mkdir -p "$d"; printf '%s\n' "$@" | grep . > "$t/l" || true
  write_plan "$d" "$n" "$head" "$prev" "$why" "$since" "$t/l" 40
}
reset() { rm -rf "$shards"; mkdir -p "$shards"; }
reset
mk unit "$H1" "$P0" "" "$C0" t/a.py::x t/b.py::y
mk slow "$H1" "$P0" "" "$C0" t/b.py::y t/a.py::x   # the same tests, in another order
plan=$(check_shards "$shards" 2 "$H1" "$P0"); rc=$?
check "two agreeing incremental shards: merged" test $rc = 0
check "  ... the plan says incremental" test "$(jq -r .mode <<<"$plan")" = incremental
check "  ... with the selection's size" test "$(jq -r .selected <<<"$plan")" = 2
check "by names: merged" merges "$shards" "unit slow" "$H1" "$P0"
msg=$(check_shards "$shards" 3 "$H1" "$P0"); check "one shard short of the count: refused" has "$msg" "expected 3 shards, found 2"
msg=$(check_shards "$shards" "unit slow rest" "$H1" "$P0"); check "a named shard missing: refused" has "$msg" "missing shards: rest"
msg=$(check_shards "$shards" "unit" "$H1" "$P0"); check "a shard not named: refused" has "$msg" "shards not in the list: slow"
msg=$(check_shards "$shards" 2 "$H2" "$P0"); check "another commit than the checkout: refused" has "$msg" "this checkout is at $H2"
msg=$(check_shards "$shards" 2 "$H1" "$P9"); check "incremental on another graph commit: refused" has "$msg" "another recording saved in between"
mk slow "$H1" "$P0" "" "$C0" t/a.py::x
msg=$(check_shards "$shards" 2 "$H1" "$P0"); check "different selections: refused" has "$msg" "the shards disagree"
mk slow "$H1" "$P0" "a new graph" ""
msg=$(check_shards "$shards" 2 "$H1" "$P0"); check "full and incremental mixed: refused" has "$msg" "the shards disagree"
mk slow "$H1" "$P8" "" "$C0" t/a.py::x t/b.py::y
msg=$(check_shards "$shards" 2 "$H1" "$P0"); check "different graph commits: refused" has "$msg" "the shards disagree"
rm "$shards/auryn-shard-slow/$PLAN"
msg=$(check_shards "$shards" 2 "$H1" "$P0"); check "a shard without its plan: refused" has "$msg" "shard slow: no $PLAN"
reset
mk unit "$H1" "" "a new graph" ""
mk slow "$H1" "" "a new graph" ""
check "two full shards: merged" merges "$shards" 2 "$H1" ""
check "  ... also when the graph moved meanwhile (a full recording replaces it)" merges "$shards" 2 "$H1" "$P5"
reset
mk unit "$H1" "$P0" "" "$C0"
mk slow "$H1" "$P0" "" "$C0"
check "incremental with nothing selected: merged" merges "$shards" 2 "$H1" "$P0"
reset
mk solo "$H1" "$P0" "" "$C0" t/a.py::x
mv "$shards/auryn-shard-solo/"* "$shards/" && rmdir "$shards/auryn-shard-solo"   # download-artifact's layout for one
check "one shard, downloaded flat: merged" merges "$shards" 1 "$H1" "$P0"
check "  ... moved into its own folder" test -f "$shards/auryn-shard-solo/$PLAN"
reset
mk solo "$H1" "$P0" "" "$C0" t/a.py::x
mv "$shards/auryn-shard-solo/"* "$shards/" && rmdir "$shards/auryn-shard-solo"
msg=$(check_shards "$shards" "solo other" "$H1" "$P0"); check "one of two shards, downloaded flat: refused" has "$msg" "missing shards: other"
reset
msg=$(check_shards "$shards" 2 "$H1" "$P0"); check "no shard downloaded: refused" has "$msg" "expected 2 shards, found 0"
msg=$(check_shards "$shards" "a b" "$H1" "$P0"); check "no shard downloaded, by names: refused" has "$msg" "missing shards: a b"

if [ $fails = 0 ]; then echo "all passed"; else echo "$fails failed"; exit 1; fi

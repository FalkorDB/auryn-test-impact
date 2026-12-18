#!/usr/bin/env bash
# Offline checks of scripts/report.sh: the step summary and the PR comment rendered from sample
# `auryn tests-for --json` output, and the sticky comment's post / update / leave-alone / no-access
# paths against a fake GitHub API (a `curl` on PATH). No network, no Auryn.
#   dev/report-test.sh          run the checks
#   dev/report-test.sh --show   also print the rendered summary and comment
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=scripts/report.sh
. "$here/../scripts/report.sh"
show=false; [ "${1:-}" = --show ] && show=true
fails=0
check() {  # name, then a command that must succeed
  local name=$1; shift
  if "$@"; then echo "ok   $name"; else echo "FAIL $name"; fails=$((fails + 1)); fi
}
has() { grep -qF -- "$2" <<<"$1"; }
hasnt() { ! grep -qF -- "$2" <<<"$1"; }

run_url="https://github.com/o/r/actions/runs/42"

# A selection with times and two changed functions no test runs
sel='{"tests": {"t/a.py::test_1": ["covers pkg/a.py::f"], "t/a.py::test_2": ["covers pkg/a.py::g"],
  "t/b.py::test_3": ["t/b.py changed"]}, "run_all": [], "uncovered": ["pkg/a.py::h", "pkg/c.py::k"],
  "changed": ["pkg/a.py::f", "pkg/a.py::h"], "known_tests": 1240,
  "time": {"timed_tests": 1240, "all_s": 2900.5, "selected_timed": 3, "selected_s": 380.2}}'
all=false why="" selected=186 total=1240
summary=$(render_summary); comment=$(render_comment)
check "headline with thousands" has "$summary" "**186 / 1,240 tests selected (85% not run)**"
check "time saved, estimated" has "$summary" "Estimated time saved: ~42 min (the unselected tests' time at the last recording)."
check "uncovered counted" has "$summary" "2 changed functions run by no known test."
check "uncovered listed" has "$summary" '- `pkg/c.py::k`'
check "reasons grouped" has "$summary" "- 2: run the changed code"
check "tests folded" has "$summary" "<details><summary>The tests</summary>"
check "time-saved output" test "$(time_saved)" = 2520
check "comment: marker first" test "$(head -1 <<<"$comment")" = "$COMMENT_MARKER"
check "comment: headline" has "$comment" "**Auryn test impact:** 186 / 1,240 tests selected · ~42 min saved"
check "comment: confidence line" has "$comment" "2 changed functions run by no known test."
check "comment: link" has "$comment" "[Details →]($run_url)"
check "comment: no test list" hasnt "$comment" "t/a.py::test_1"
check "comment: short" test "$(grep -c . <<<"$comment")" -le 5
if $show; then printf '\n----- summary -----\n%s\n\n----- comment -----\n%s\n\n' "$summary" "$comment"; fi

# Everything covered, part of the tests timed
sel='{"tests": {"t/a.py::test_1": ["covers pkg/a.py::f"]}, "run_all": [], "uncovered": [],
  "changed": ["pkg/a.py::f"], "known_tests": 300, "time": {"timed_tests": 200, "all_s": 30, "selected_timed": 1, "selected_s": 2}}'
selected=1 total=300
summary=$(render_summary); comment=$(render_comment)
check "covered: stated plainly" has "$summary" "every changed function is run by a known test, and those tests are selected."
check "partly timed: said so" has "$summary" "200 of 300 tests have a time"
check "covered: no confidence line in the comment" test "$(grep -c . <<<"$comment")" -eq 3

# An older Auryn: no time field
sel='{"tests": {"t/a.py::test_1": ["covers pkg/a.py::f"]}, "run_all": [], "uncovered": [], "known_tests": 300}'
summary=$(render_summary); comment=$(render_comment)
check "no time: said so" has "$summary" "Time saved: no test timings recorded yet."
check "no time: no time in the comment" hasnt "$comment" "saved"
check "no time: empty output" test -z "$(time_saved)"

# The whole suite
sel='{"tests": {}, "run_all": ["pom.xml"], "uncovered": [], "changed": [], "known_tests": 1240,
  "time": {"timed_tests": 1240, "all_s": 2900, "selected_timed": 1240, "selected_s": 2900}}'
all=true why="pom.xml changed" selected=1240 total=1240
summary=$(render_summary); comment=$(render_comment)
check "whole suite: headline" has "$summary" "**1,240 / 1,240 tests selected (whole suite: pom.xml changed)**"
check "whole suite: no time saved" hasnt "$comment" "saved"
check "whole suite: zero saved" test "$(time_saved)" = 0
check "whole suite: no test list" hasnt "$summary" "The tests"

# No coverage recorded yet
sel="" all=true why="no coverage recorded yet" selected="" total="" detail="A push to main builds it."
summary=$(render_summary); comment=$(render_comment)
check "no coverage: headline" has "$summary" "**All tests selected (whole suite: no coverage recorded yet)**"
check "no coverage: detail" has "$summary" "A push to main builds it."
check "no coverage: comment" has "$comment" "All tests selected (whole suite: no coverage recorded yet)"

check "human_secs" test "$(human_secs 0)|$(human_secs 45)|$(human_secs 3600)|$(human_secs 3930)" = "under 1 s|~45 s|~1 h|~1 h 6 min"
check "commas" test "$(commas 7)|$(commas 1240)|$(commas 1234567)" = "7|1,240|1,234,567"

# The sticky comment against a fake GitHub API
fake=$(mktemp -d); trap 'rm -rf "$fake"' EXIT
cat > "$fake/curl" <<'SH'
#!/usr/bin/env bash
# A fake GitHub issue-comments API. State: $FAKE/comments.json; $FAKE/log gets "METHOD url".
o="" method=GET data="" url=""
while [ $# -gt 0 ]; do
  case "$1" in -o) o=$2; shift ;; -X) method=$2; shift ;; --data) data=$2; shift ;; -w|-H) shift ;; -sS) ;; *) url=$1 ;; esac
  shift
done
echo "$method $url" >> "$FAKE/log"
db="$FAKE/comments.json"; [ -f "$db" ] || echo '[]' > "$db"
if [ "$method" != GET ] && [ -n "${FAKE_WRITE_CODE:-}" ]; then echo '{}' > "$o"; printf %s "$FAKE_WRITE_CODE"; exit 0; fi
case "$method" in
  GET) cp "$db" "$o"; printf 200 ;;
  POST) jq --argjson b "$data" '. + [{id: 7, body: $b.body}]' "$db" > "$db.n" && mv "$db.n" "$db"; echo '{}' > "$o"; printf 201 ;;
  PATCH) id=${url##*/}; jq --argjson b "$data" --argjson id "$id" 'map(if .id == $id then .body = $b.body else . end)' "$db" > "$db.n" && mv "$db.n" "$db"; echo '{}' > "$o"; printf 200 ;;
esac
SH
chmod +x "$fake/curl"
export FAKE=$fake PATH="$fake:$PATH" GITHUB_API_URL=https://api.example GITHUB_REPOSITORY=o/r PR=5 TOKEN=x
echo '[{"id": 3, "body": "a reviewer'"'"'s comment"}]' > "$fake/comments.json"
calls() { grep -c "^$1 " "$fake/log" || true; }
: > "$fake/log"; post_comment "$comment" >/dev/null
check "comment: posted once" test "$(calls POST)$(jq length "$fake/comments.json")" = "12"
: > "$fake/log"; run_url="https://github.com/o/r/actions/runs/43"; post_comment "$(render_comment)" >/dev/null
check "comment: same numbers, a new run: left alone" test "$(calls POST)$(calls PATCH)" = "00"
sel='{"tests": {"t/a.py::test_1": ["covers f"]}, "run_all": [], "uncovered": [], "known_tests": 300}'
all=false why="" selected=1 total=300
: > "$fake/log"; post_comment "$(render_comment)" >/dev/null
check "comment: new numbers: updated in place" test "$(calls POST)$(calls PATCH)$(jq length "$fake/comments.json")" = "012"
check "comment: updated body" has "$(jq -r '.[1].body' "$fake/comments.json")" "1 / 300 tests selected"
selected=2
: > "$fake/log"; out=$(FAKE_WRITE_CODE=403 post_comment "$(render_comment)")
check "comment: no write access: a notice, not a failure" has "$out" "::notice::"

[ "$fails" -eq 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }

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
check "no time estimate in the summary" hasnt "$summary" "saved"
check "uncovered counted" has "$summary" "2 changed functions run by no known test."
check "uncovered listed" has "$summary" '- `pkg/c.py::k`'
check "reasons grouped" has "$summary" "- 2: run the changed code"
check "tests folded" has "$summary" "<details><summary>The tests</summary>"
check "comment: marker first" test "$(head -1 <<<"$comment")" = "$COMMENT_MARKER"
check "comment: headline" test "$(sed -n 2p <<<"$comment")" = "**Auryn test impact:** 186 / 1,240 tests selected"
check "comment: confidence line" has "$comment" "2 changed functions run by no known test."
check "comment: link" has "$comment" "[Details →]($run_url)"
check "comment: no test list" hasnt "$comment" "t/a.py::test_1"
check "comment: short" test "$(grep -c . <<<"$comment")" -le 5
# The selected count: by case with Auryn 1.9.11+ (selected_tests), else the tests file's lines
tf=$(mktemp); printf 't/m.py::test_model\nt/a.py::test_1\n' > "$tf"
check "count: by case (selected_tests)" test "$(count_selected '{"tests": {"t/m.py::test_model": [], "t/a.py::test_1": []}, "selected_tests": 7, "known_tests": 10}' "$tf")" = 7
check "count: older Auryn counts lines" test "$(count_selected '{"tests": {"t/m.py::test_model": [], "t/a.py::test_1": []}, "known_tests": 10}' "$tf")" = 2
check "picked: by case" test "$(picked '{"tests": {"a": []}, "selected_tests": 3}')" = 3
check "picked: older Auryn" test "$(picked '{"tests": ["a", "b"]}')" = 2
rm -f "$tf"
if $show; then printf '\n----- summary -----\n%s\n\n----- comment -----\n%s\n\n' "$summary" "$comment"; fi

# Everything covered, part of the tests timed
sel='{"tests": {"t/a.py::test_1": ["covers pkg/a.py::f"]}, "run_all": [], "uncovered": [],
  "changed": ["pkg/a.py::f"], "known_tests": 300, "time": {"timed_tests": 200, "all_s": 30, "selected_timed": 1, "selected_s": 2}}'
selected=1 total=300
summary=$(render_summary); comment=$(render_comment)
check "covered: stated plainly" has "$summary" "every changed function is run by a known test, and those tests are selected."
check "covered: no confidence line in the comment" test "$(grep -c . <<<"$comment")" -eq 3

# An older Auryn: no time field
sel='{"tests": {"t/a.py::test_1": ["covers pkg/a.py::f"]}, "run_all": [], "uncovered": [], "known_tests": 300}'
summary=$(render_summary); comment=$(render_comment)
check "no time: nothing about time" hasnt "$summary" "time"
check "no time: no time in the comment" hasnt "$comment" "saved"

# The whole suite
sel='{"tests": {}, "run_all": ["pom.xml"], "uncovered": [], "changed": [], "known_tests": 1240,
  "time": {"timed_tests": 1240, "all_s": 2900, "selected_timed": 1240, "selected_s": 2900}}'
all=true why="pom.xml changed" selected=1240 total=1240
summary=$(render_summary); comment=$(render_comment)
check "whole suite: headline" has "$summary" "**1,240 / 1,240 tests selected (whole suite: \`pom.xml changed\`)**"
check "whole suite: no time saved" hasnt "$comment" "saved"
sel='{"tests": {}, "run_all": ["pom.xml"], "uncovered": [], "known_tests": 1240}'  # no timings
check "whole suite, untimed: nothing about time" hasnt "$(render_summary)" "time"
# a changed file's name is the PR's: in the comment it is a code span, never Markdown
why='[x](https://example.com) `b` changed'
comment=$(render_comment)
check "PR text: a code span" has "$comment" "(whole suite: \`[x](https://example.com) 'b' changed\`)"
why="pom.xml changed"
check "whole suite: no test list" hasnt "$summary" "The tests"

# No coverage recorded yet
sel="" all=true why="no coverage recorded yet" selected="" total="" detail="A push to main builds it."
summary=$(render_summary); comment=$(render_comment)
check "no coverage: headline" has "$summary" "**All tests selected (whole suite: \`no coverage recorded yet\`)**"
check "no coverage: detail" has "$summary" "A push to main builds it."
check "no coverage: comment" has "$comment" "All tests selected (whole suite: \`no coverage recorded yet\`)"

# A graph whose coverage knows no test yet, and nothing selected: not the whole suite
sel='{"tests": {}, "run_all": [], "uncovered": [], "changed": [], "known_tests": 0}'
all=false why="" selected=0 total=0 detail=""
summary=$(render_summary)
check "zero known: not the whole suite" hasnt "$summary" "whole suite"
check "zero known: said so" has "$summary" "**0 tests selected (no test coverage recorded yet)**"

check "commas" test "$(commas 7)|$(commas 1240)|$(commas 1234567)" = "7|1,240|1,234,567"

# The sticky comment against a fake GitHub API
fake=$(mktemp -d); trap 'rm -rf "$fake"' EXIT
cat > "$fake/curl" <<'SH'
#!/usr/bin/env bash
# A fake GitHub issue-comments API, 100 per page. State: $FAKE/comments.json; $FAKE/log gets
# "METHOD url". GET /user answers with $FAKE_LOGIN, or 403 (GITHUB_TOKEN's answer) when unset.
case " $* " in *" --max-time "*) echo timed ;; *) echo untimed ;; esac >> "$FAKE/argv"
o="" method=GET data="" url=""
while [ $# -gt 0 ]; do
  case "$1" in -o) o=$2; shift ;; -X) method=$2; shift ;; --data) data=$2; shift ;; -w|-H|--connect-timeout|--max-time) shift ;; -sS) ;; *) url=$1 ;; esac
  shift
done
echo "$method $url" >> "$FAKE/log"
db="$FAKE/comments.json"; [ -f "$db" ] || echo '[]' > "$db"
if [ "$method" != GET ] && [ -n "${FAKE_WRITE_CODE:-}" ]; then echo '{}' > "$o"; printf %s "$FAKE_WRITE_CODE"; exit 0; fi
me=${FAKE_LOGIN:-github-actions[bot]}
case "$method:$url" in
  GET:*/pulls/*)
    if [ -n "${FAKE_PULL_CODE:-}" ]; then echo '{}' > "$o"; printf %s "$FAKE_PULL_CODE"; exit 0; fi
    h=${FAKE_HEAD:-abc}
    if [ -n "${FAKE_HEAD_SEQ:-}" ]; then  # one head per read: a push between two reads
      i=$(grep -c '/pulls/' "$FAKE/log"); set -- $FAKE_HEAD_SEQ; shift $((i - 1)); h=${1:-abc}
    fi
    jq -n --arg h "$h" '{head: {sha: $h}}' > "$o"; printf 200 ;;
  GET:*/user)
    if [ -n "${FAKE_LOGIN:-}" ]; then jq -n --arg l "$FAKE_LOGIN" '{login: $l}' > "$o"; printf 200
    else echo '{"message": "Resource not accessible by integration"}' > "$o"; printf 403; fi ;;
  GET:*)
    page=${url##*page=}; jq --argjson p "$page" '.[($p - 1) * 100:$p * 100]' "$db" > "$o"; printf 200 ;;
  POST:*) jq --argjson b "$data" --arg me "$me" '. + [{id: 7, body: $b.body, user: {login: $me}}]' "$db" > "$db.n" && mv "$db.n" "$db"; echo '{}' > "$o"; printf 201 ;;
  PATCH:*) id=${url##*/}; jq --argjson b "$data" --argjson id "$id" 'map(if .id == $id then .body = $b.body else . end)' "$db" > "$db.n" && mv "$db.n" "$db"; echo '{}' > "$o"; printf 200 ;;
esac
SH
chmod +x "$fake/curl"
export FAKE=$fake PATH="$fake:$PATH" GITHUB_API_URL=https://api.example GITHUB_REPOSITORY=o/r PR=5 TOKEN=x PR_HEAD_SHA=abc
# a reviewer's comment, and one quoting the marker
jq -n --arg m "$COMMENT_MARKER" '[{id: 3, body: "a reviewer'"'"'s comment", user: {login: "rev"}},
  {id: 4, body: ($m + " quoted"), user: {login: "rev"}}]' > "$fake/comments.json"
calls() { grep -c "^$1 " "$fake/log" || true; }
: > "$fake/log"; post_comment "$(render_comment)" >/dev/null
check "comment: another's marker comment is not ours: posted once" test "$(calls POST)$(calls PATCH)$(jq length "$fake/comments.json")" = "103"
: > "$fake/log"; run_url="https://github.com/o/r/actions/runs/43"; post_comment "$(render_comment)" >/dev/null
check "comment: same numbers, a new run: its link updated" test "$(calls POST)$(calls PATCH)" = "01"
check "comment: the link is the new run's" has "$(jq -r '.[2].body' "$fake/comments.json")" "runs/43"
: > "$fake/log"; post_comment "$(render_comment)" >/dev/null
check "comment: the same run again: left alone" test "$(calls POST)$(calls PATCH)" = "00"
sel='{"tests": {"t/a.py::test_1": ["covers f"]}, "run_all": [], "uncovered": [], "known_tests": 300}'
all=false why="" selected=1 total=300
: > "$fake/log"; post_comment "$(render_comment)" >/dev/null
check "comment: new numbers: updated in place" test "$(calls POST)$(calls PATCH)$(jq length "$fake/comments.json")" = "013"
check "comment: updated body" has "$(jq -r '.[2].body' "$fake/comments.json")" "1 / 300 tests selected"
check "comment: the quoting comment untouched" test "$(jq -r '.[1].body' "$fake/comments.json")" = "$COMMENT_MARKER quoted"
selected=2
: > "$fake/log"; out=$(FAKE_WRITE_CODE=403 post_comment "$(render_comment)")
check "comment: no write access: a notice, not a failure" has "$out" "::notice::"

# Ours past the 2,500th comment, by a personal token's user (GET /user answers)
jq -n --arg m "$COMMENT_MARKER" '[range(2600) | {id: (100 + .), body: "chatter", user: {login: "rev"}}]
  | .[2550] = {id: 9, body: ($m + "\nold numbers"), user: {login: "bot-user"}}' > "$fake/comments.json"
: > "$fake/log"; FAKE_LOGIN=bot-user post_comment "$(render_comment)" >/dev/null
check "comment: found on a late page: updated, not posted again" test "$(calls POST)$(calls PATCH)$(jq length "$fake/comments.json")" = "012600"
check "comment: every API call has a time limit" test "$(sort -u "$fake/argv")" = timed
check "comment: read up to its page" test "$(grep -c 'page=' "$fake/log")" -eq 26
# a rerun of an older commit: the PR has moved on, its comment stays the newer run's
selected=3
: > "$fake/log"; out=$(FAKE_HEAD=def post_comment "$(render_comment)")
check "comment: an older commit's run leaves it alone" test "$(calls POST)$(calls PATCH)" = "00"
check "comment: and says why" has "$out" "moved past abc"
# a push while the comments are listed: the head checked again just before writing
: > "$fake/log"; out=$(FAKE_HEAD_SEQ="abc def" post_comment "$(render_comment)")
check "comment: a push during the listing: left alone" test "$(calls POST)$(calls PATCH)" = "00"
check "comment: the head read twice" test "$(grep -c '/pulls/' "$fake/log")" = 2
# the head can't be read (an API error, a timeout): unverified, so no comment
: > "$fake/log"; out=$(FAKE_PULL_CODE=500 post_comment "$(render_comment)")
check "comment: unreadable head: left alone" test "$(calls POST)$(calls PATCH)" = "00"
check "comment: unreadable head: a notice" has "$out" "can't read the pull request's head"

# report(): the step summary always; the comment on a pull request only, never on a merge queue group
export GITHUB_STEP_SUMMARY="$fake/summary.md" GITHUB_OUTPUT="$fake/output" RUNNER_TEMP="$fake/tmp"
outputs() { cat "$GITHUB_OUTPUT"; }
echo '[]' > "$fake/comments.json"; : > "$GITHUB_STEP_SUMMARY"
: > "$fake/log"; EVENT=merge_group COMMENT=true report >/dev/null
check "merge group: the step summary written" has "$(cat "$GITHUB_STEP_SUMMARY")" "### Auryn test impact"
check "merge group: no comment, no API call" test "$(wc -l < "$fake/log" | tr -d ' ')$(jq length "$fake/comments.json")" = "00"
: > "$fake/log"; EVENT=push COMMENT=true report >/dev/null
check "another event: no comment either" test "$(wc -l < "$fake/log" | tr -d ' ')" = 0
: > "$fake/log"; EVENT=pull_request COMMENT=false report >/dev/null
check "pull request, comment off: no comment" test "$(wc -l < "$fake/log" | tr -d ' ')" = 0
: > "$fake/log"; : > "$GITHUB_OUTPUT"; EVENT=pull_request COMMENT=true report >/dev/null
check "pull request: the comment posted" test "$(calls POST)$(jq length "$fake/comments.json")" = "11"
check "pull request: comment-posted true" has "$(outputs)" "comment-posted=true"
check "pull request: comment-file output" has "$(outputs)" "comment-file=$RUNNER_TEMP/auryn-test-impact-comment/comment.md"
check "comment-file: the posted body" test "$(cat "$RUNNER_TEMP/auryn-test-impact-comment/comment.md")" = "$(jq -r '.[0].body' "$fake/comments.json")"
check "comment-file: the pr beside it" test "$(cat "$RUNNER_TEMP/auryn-test-impact-comment/pr")" = 5
: > "$GITHUB_OUTPUT"; EVENT=pull_request COMMENT=true report >/dev/null
check "pull request, unchanged: comment-posted true" has "$(outputs)" "comment-posted=true"
selected=4
: > "$GITHUB_OUTPUT"; out=$(FAKE_WRITE_CODE=403 EVENT=pull_request COMMENT=true report)
check "fork pull request: comment-posted false" has "$(outputs)" "comment-posted=false"
check "fork pull request: the file still written" has "$(cat "$RUNNER_TEMP/auryn-test-impact-comment/comment.md")" "4 / 300 tests selected"
: > "$fake/log"; : > "$GITHUB_OUTPUT"; EVENT=pull_request COMMENT=false report >/dev/null
check "comment off: the file written, nothing posted" test "$(wc -l < "$fake/log" | tr -d ' ')|$(grep -c 'comment-file=' "$GITHUB_OUTPUT")" = "0|1"
check "comment off: comment-posted false" has "$(outputs)" "comment-posted=false"
: > "$GITHUB_OUTPUT"; EVENT=merge_group COMMENT=true report >/dev/null
check "merge group: no comment outputs" test ! -s "$GITHUB_OUTPUT"
# a changed file's name with a newline: the headline stays one line
sel="" all=true why=$'a\nb changed' selected="" total=""
check "comment: the headline one line" test "$(render_comment | grep -c .)" -eq 3
sel='{"tests": {"t/a.py::test_1": ["covers f"]}, "run_all": [], "uncovered": [], "known_tests": 300}'
all=false why="" selected=1 total=300

# The coverage-gate note: once a repository uploads to Codecov or Coveralls and carries nothing forward
repo=$(mktemp -d); mkdir -p "$repo/.github/workflows"
check "gate: no coverage service: no note" test -z "$(coverage_gate_note "$repo")"
echo 'coverage: {status: {project: {default: {threshold: 1%}}}}' > "$repo/codecov.yml"
check "gate: codecov.yml without carryforward: a note" has "$(coverage_gate_note "$repo")" "uploads coverage to Codecov"
check "gate: the note links the page" has "$(coverage_gate_note "$repo")" "docs/coverage-gates.md"
printf 'flag_management:\n  individual_flags:\n    - name: tests\n      carryforward: true\n' >> "$repo/codecov.yml"
check "gate: codecov.yml with carryforward: no note" test -z "$(coverage_gate_note "$repo")"
sed -i.b 's/carryforward: true/carryforward: false/' "$repo/codecov.yml"
check "gate: codecov.yml with carryforward false: a note" has "$(coverage_gate_note "$repo")" "Codecov"
sed -i.b 's/carryforward: false/# carryforward: true/' "$repo/codecov.yml"
check "gate: codecov.yml with carryforward commented out: a note" has "$(coverage_gate_note "$repo")" "Codecov"
rm "$repo/codecov.yml"; echo '      - uses: codecov/codecov-action@v5' > "$repo/.github/workflows/ci.yml"
check "gate: the Codecov action, no config: a note" has "$(coverage_gate_note "$repo")" "Codecov"
echo 'flag_management: {default_rules: {carryforward: true}}' > "$repo/.github/codecov.yml"
check "gate: .github/codecov.yml with carryforward: no note" test -z "$(coverage_gate_note "$repo")"
rm "$repo/.github/codecov.yml"; echo '      - uses: coverallsapp/github-action@v2' > "$repo/.github/workflows/ci.yml"
check "gate: Coveralls without carryforward: a note" has "$(coverage_gate_note "$repo")" "Coveralls"
printf '        with:\n          parallel-finished: true\n          carryforward: "unit"\n' >> "$repo/.github/workflows/ci.yml"
check "gate: Coveralls with carryforward: no note" test -z "$(coverage_gate_note "$repo")"
sed -i.b 's/carryforward: "unit"/carryforward: ""/' "$repo/.github/workflows/ci.yml"
check "gate: Coveralls with an empty carryforward: a note" has "$(coverage_gate_note "$repo")" "Coveralls"
sed -i.b 's/carryforward: ""/# carryforward: unit/' "$repo/.github/workflows/ci.yml"
check "gate: Coveralls with carryforward commented out: a note" has "$(coverage_gate_note "$repo")" "Coveralls"
sed -i.b 's/# carryforward: unit/carryforward: ${{ vars.FLAGS }}/' "$repo/.github/workflows/ci.yml"
check "gate: Coveralls carryforward from an expression: no note" test -z "$(coverage_gate_note "$repo")"
# comments: a commented-out upload is no upload; a trailing comment is no setting
echo '      # - uses: codecov/codecov-action@v5' > "$repo/.github/workflows/ci.yml"
check "gate: a commented-out Codecov step: no note" test -z "$(coverage_gate_note "$repo")"
printf 'flag_management:\n  default_rules:\n    carryforward: false # set carryforward: true to enable\n' > "$repo/codecov.yml"
check "gate: carryforward false, true only in a comment: a note" has "$(coverage_gate_note "$repo")" "uploads coverage to Codecov."
# both services: each checked on its own, one note
printf 'flag_management:\n  default_rules:\n    carryforward: true\n' > "$repo/codecov.yml"
echo '      - uses: coverallsapp/github-action@v2' > "$repo/.github/workflows/ci.yml"
check "gate: Codecov carried, Coveralls not: a note for Coveralls" has "$(coverage_gate_note "$repo")" "uploads coverage to Coveralls. "
printf 'coverage: {}\n' > "$repo/codecov.yml"
check "gate: neither carried: one note for both" has "$(coverage_gate_note "$repo")" "to Codecov and Coveralls. A pull request"
check "gate: neither carried: they read" has "$(coverage_gate_note "$repo")" "which they read as a drop"
check "gate: one line" test "$(coverage_gate_note "$repo" | wc -l | tr -d ' ')" = 1
rm "$repo/codecov.yml"
check "gate: no .github at all: no note" test -z "$(coverage_gate_note "$(mktemp -d)")"
rm -rf "$repo"

# The summary's footer (run.sh's EXIT trap): last, once, the exit code kept; none without a summary
foot() {  # $1 = the summary before, $2 = the exit code; prints "<code>|<summary>"
  local f; f=$(mktemp); printf '%s' "$1" > "$f"
  local rc=0; GITHUB_STEP_SUMMARY="$f" AURYN_VERSION=1.2.3 AURYN_ACTION_VERSION=v9 bash -c \
    '. "$1"; trap summary_footer EXIT; exit "$2"' _ "$here/../scripts/report.sh" "$2" || rc=$?
  printf '%s|%s' "$rc" "$(cat "$f")"; rm -f "$f"
}
out=$(foot $'### Auryn test impact\nRecorded.\n' 0)
check "footer: last line" test "$(tail -1 <<<"$out")" = "<sub>Auryn 1.2.3 · FalkorDB/auryn-test-impact@v9</sub>"
check "footer: once" test "$(grep -c 'Auryn 1.2.3' <<<"$out")" = 1
check "footer: exit 0 kept" test "${out%%|*}" = 0
out=$(foot $'### Auryn test impact\n**The recording failed**\n' 4)
check "footer: a failure's exit code kept" test "${out%%|*}" = 4
check "footer: on a failure's summary too" has "$out" "<sub>Auryn 1.2.3"
check "footer: no summary, no footer" test "$(foot "" 0)" = "0|"

[ "$fails" -eq 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }

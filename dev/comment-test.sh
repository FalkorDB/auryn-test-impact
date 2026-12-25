#!/usr/bin/env bash
# Offline checks of scripts/comment.sh, the workflow_run comment poster (comment/action.yml),
# against a fake GitHub API (a `curl` on PATH): it posts a fork's pull request's comment, updates
# it in place, and refuses an artifact that names another pull request, holds anything but the
# comment, or links elsewhere; a stale run posts nothing. No network.
#   dev/comment-test.sh
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
script="$here/../scripts/comment.sh"
# shellcheck source=scripts/report.sh
. "$here/../scripts/report.sh"   # for COMMENT_MARKER
fails=0
check() {  # name, then a command that must succeed
  local name=$1; shift
  if "$@"; then echo "ok   $name"; else echo "FAIL $name"; fails=$((fails + 1)); fi
}
has() { grep -qF -- "$2" <<<"$1"; }

fake=$(mktemp -d); trap 'rm -rf "$fake"' EXIT
cat > "$fake/curl" <<'SH'
#!/usr/bin/env bash
# The fake API. State in $FAKE: comments.json (the PR's comments), pulls.json (every pull
# request), artifact.zip (the run's artifact; absent = none); $FAKE/log gets "METHOD url".
o="" method=GET data="" url=""
while [ $# -gt 0 ]; do
  case "$1" in -o) o=$2; shift ;; -X) method=$2; shift ;; --data) data=$2; shift ;; -w|-H|--connect-timeout|--max-time) shift ;; -sS|-L) ;; *) url=$1 ;; esac
  shift
done
echo "$method $url" >> "$FAKE/log"
db="$FAKE/comments.json"
case "$method:$url" in
  GET:*/actions/runs/*/artifacts*)
    if [ -f "$FAKE/artifact.zip" ]; then
      jq -n --argjson s "$(wc -c < "$FAKE/artifact.zip")" '{artifacts: [{name: "auryn-test-impact-comment", expired: false,
        size_in_bytes: $s, archive_download_url: "https://api.example/zip/1"}]}' > "$o"
    else echo '{"artifacts": []}' > "$o"; fi; printf 200 ;;
  GET:*/zip/1) cp "$FAKE/artifact.zip" "$o"; printf 200 ;;
  GET:*/pulls\?*)
    head=${url##*head=}; head=$(printf '%b' "${head//%/\\x}")
    jq --arg h "$head" '[.[] | select(.state == "open" and "\(.head.repo.owner.login):\(.head.ref)" == $h)]' "$FAKE/pulls.json" > "$o"; printf 200 ;;
  GET:*/pulls/*) n=${url##*/}; jq --argjson n "$n" '.[] | select(.number == $n)' "$FAKE/pulls.json" > "$o"; printf 200 ;;
  GET:*/user) echo '{}' > "$o"; printf 403 ;;
  GET:*/comments*) page=${url##*page=}; jq --argjson p "$page" '.[($p - 1) * 100:$p * 100]' "$db" > "$o"; printf 200 ;;
  POST:*) jq --argjson b "$data" '. + [{id: (length + 10), body: $b.body, user: {login: "github-actions[bot]"}}]' "$db" > "$db.n" && mv "$db.n" "$db"; echo '{}' > "$o"; printf 201 ;;
  PATCH:*) id=${url##*/}; jq --argjson b "$data" --argjson id "$id" 'map(if .id == $id then .body = $b.body else . end)' "$db" > "$db.n" && mv "$db.n" "$db"; echo '{}' > "$o"; printf 200 ;;
  *) echo '{}' > "$o"; printf 404 ;;
esac
SH
chmod +x "$fake/curl"
export FAKE=$fake PATH="$fake:$PATH" GITHUB_API_URL=https://api.example GITHUB_SERVER_URL=https://github.example \
  GITHUB_REPOSITORY=o/r GITHUB_EVENT_NAME=workflow_run GITHUB_EVENT_PATH="$fake/event.json" TOKEN=x \
  ARTIFACT=auryn-test-impact-comment

# Pull request #5 from a fork (alice/r, branch fix) at commit abc; #6, someone else's, at def
pulls() {  # $1 = #5's head commit
  jq -n --arg h "$1" '[{number: 5, state: "open", head: {sha: $h, ref: "fix", repo: {owner: {login: "alice"}}}},
    {number: 6, state: "open", head: {sha: "def", ref: "main", repo: {owner: {login: "bob"}}}}]' > "$fake/pulls.json"
}
event() {  # $1 = the run's head commit, $2 = its id; a fork's run lists no pull requests
  jq -n --arg s "$1" --argjson id "$2" '{workflow_run: {id: $id, event: "pull_request", head_sha: $s, head_branch: "fix",
    head_repository: {owner: {login: "alice"}}, repository: {id: 1}, pull_requests: []}}' > "$GITHUB_EVENT_PATH"
}
artifact() {  # $1 = comment.md's text, $2 = pr; more name=text pairs add files
  python3 -I - "$fake/artifact.zip" "comment.md=$1" "pr=$2" "${@:3}" <<'PY'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w") as z:
    for kv in sys.argv[2:]:
        k, v = kv.split("=", 1); z.writestr(k, v)
PY
}
body() {  # $1 = headline, $2 = run id
  printf '%s\n**Auryn test impact:** %s\n\n[Details →](https://github.example/o/r/actions/runs/%s)\n' "$COMMENT_MARKER" "$1" "$2"
}
run() { : > "$fake/log"; "$script" 2>&1; }
calls() { grep -c "^$1 " "$fake/log" || true; }
comments() { jq length "$fake/comments.json"; }

echo '[{"id": 1, "body": "a review", "user": {"login": "rev"}}]' > "$fake/comments.json"
pulls abc; event abc 42; artifact "$(body "3 / 300 tests selected" 42)" 5
out=$(run)
check "fork PR: the comment posted" test "$(calls POST)$(comments)" = "12"
check "fork PR: the body as written" test "$(jq -r '.[1].body' "$fake/comments.json")" = "$(body "3 / 300 tests selected" 42)"
check "fork PR: found by its head branch" test "$(grep -c 'pulls?state=open' "$fake/log")" = 1

pulls abd; event abd 43; artifact "$(body "4 / 300 tests selected" 43)" 5
out=$(run)
check "a second push: updated in place" test "$(calls POST)$(calls PATCH)$(comments)" = "012"
check "a second push: the new numbers" has "$(jq -r '.[1].body' "$fake/comments.json")" "4 / 300 tests selected"

out=$(run)
check "the same run again: left alone" test "$(calls POST)$(calls PATCH)" = "00"

# the first push's run, late: #5 has moved on to abd
event abc 42; artifact "$(body "3 / 300 tests selected" 42)" 5
out=$(run)
check "a stale run: nothing posted" test "$(calls POST)$(calls PATCH)" = "00"
check "a stale run: said so" has "$out" "no open pull request is at abc"
check "a stale run: the newer comment kept" has "$(jq -r '.[1].body' "$fake/comments.json")" "4 / 300 tests selected"

event abd 43
artifact "$(body "1 / 300 tests selected" 43)" 6
out=$(run) && st=0 || st=$?
check "another PR's number: refused" test "$st|$(calls POST)$(calls PATCH)" = "1|00"
check "another PR's number: said so" has "$out" "names pull request #6, but run 43 was for #5"

artifact "$(body "1 / 300 tests selected" 43)" "5; rm -rf /"
out=$(run) && st=0 || st=$?
check "a pr that isn't a number: refused" test "$st|$(calls POST)$(calls PATCH)" = "1|00"

artifact "$(body "1 / 300 tests selected" 43)" 5 "run.sh=echo pwned"
out=$(run) && st=0 || st=$?
check "an extra file: refused" test "$st|$(calls POST)$(calls PATCH)" = "1|00"

artifact "$(body "1 / 300 tests selected" 99)" 5
out=$(run) && st=0 || st=$?
check "a link to another run: refused" test "$st|$(calls POST)$(calls PATCH)" = "1|00"

artifact "$(body "1 / 300 tests selected" 43)
[click me](https://evil.example)" 5
out=$(run) && st=0 || st=$?
check "an extra line: refused" test "$st|$(calls POST)$(calls PATCH)" = "1|00"

for h in "[click](https://evil.example) 1 / 2 tests selected" "1 / 2 tests selected @someone" \
         "1 / 2 tests selected ![x](https://evil.example/x.png)" "1 / 2 tests selected (whole suite: \`a\` [x](https://e))"; do
  artifact "$(body "$h" 43)" 5
  out=$(run) && st=0 || st=$?
  check "headline with Markdown of its own: refused ($h)" test "$st|$(calls POST)$(calls PATCH)" = "1|00"
done
for h in "1,240 / 31,000 tests selected" "All tests selected (whole suite: \`no coverage recorded yet\`)" \
         "0 tests selected (no test coverage recorded yet)" "2 / 2 tests selected (whole suite: \`[x](https://e) @a changed\`)" \
         "2 / 2 tests selected (whole suite: \`pom.xml, a/b/c/d...\`"; do
  artifact "$(body "$h" 43)" 5
  out=$(run) && st=0 || st=$?
  check "the renderer's headlines: accepted ($h)" test "$st|$(jq -r '.[1].body' "$fake/comments.json" | sed -n 2p)" = "0|**Auryn test impact:** $h"
done

artifact "$COMMENT_MARKER
**Auryn test impact:** 1 / 2 tests selected" 5
out=$(run) && st=0 || st=$?
check "no link to the run: refused" test "$st|$(calls POST)$(calls PATCH)" = "1|00"
artifact "$(body "1 / 2 tests selected" 43)

1 changed function run by no known test." 5
out=$(run) && st=0 || st=$?
check "a line after the link: refused" test "$st|$(calls POST)$(calls PATCH)" = "1|00"

for c in $'\r' $'\e' $'\x7f'; do
  artifact "$(body "1 / 2 tests selected (whole suite: \`a${c}[x](https://evil.example)\`)" 43)" 5
  out=$(run) && st=0 || st=$?
  check "a control character ($(printf %q "$c")): refused" test "$st|$(calls POST)$(calls PATCH)" = "1|00"
done

# whatever render_comment writes passes (the two must not drift apart)
run_url="https://github.example/o/r/actions/runs/43"
renders() {  # sel all why selected total
  sel=$1 all=$2 why=$3 selected=$4 total=$5
  artifact "$(render_comment)" 5
  out=$(run) && st=0 || st=$?
  check "render_comment's comment accepted: $all $why $selected/$total" test "$st|$(jq -r '.[1].body' "$fake/comments.json")" = "0|$(render_comment)"
}
renders '{"tests": {}, "uncovered": ["a", "b"]}' false "" 1240 31000
renders '{"tests": {}, "uncovered": ["a"]}' false "" 1 2
renders '{"tests": {}}' true "pom.xml changed" 9 9
renders "" true "no coverage recorded yet" "" ""
renders '{"tests": {}}' false "" 0 0
renders "" true "$(printf 'build/file-%03d.gradle, ' $(seq 60)) changed" "" ""   # no coverage, cut too
renders '{"tests": {}}' true $'a\r\e\x7f\tb\nc changed' 9 9   # control characters in a file name
renders '{"tests": {}}' true "$(printf 'build/file-%03d.gradle, ' $(seq 60)) changed" 9 9   # cut at 300 characters

artifact "hello
$(body "1 / 300 tests selected" 43)" 5
out=$(run) && st=0 || st=$?
check "no marker first: refused" test "$st|$(calls POST)$(calls PATCH)" = "1|00"

artifact "$(body "$(head -c 5000 /dev/zero | tr '\0' x)" 43)" 5
out=$(run) && st=0 || st=$?
check "too long: refused" test "$st|$(calls POST)$(calls PATCH)" = "1|00"

artifact "$COMMENT_MARKER
**Auryn test impact:** 2 / 300 tests selected

2 changed functions run by no known test.

[Details →](https://github.example/o/r/actions/runs/43)" 5
out=$(run)
check "the uncovered line: posted" has "$(jq -r '.[1].body' "$fake/comments.json")" "2 changed functions run by no known test."

rm "$fake/artifact.zip"
out=$(run)
check "no artifact (the run posted it): nothing to do" test "$(calls POST)$(calls PATCH)" = "00"
check "no artifact: no pull request read" test "$(grep -c '/pulls' "$fake/log" || true)" = 0

# the fork's branch heads two pull requests at the run's commit: which one is unknown, so neither
jq '. + [.[0] | .number = 7]' "$fake/pulls.json" > "$fake/p" && mv "$fake/p" "$fake/pulls.json"
artifact "$(body "5 / 300 tests selected" 43)" 5
out=$(run)
check "two pull requests at the commit: nothing posted" test "$(calls POST)$(calls PATCH)" = "00"
check "two pull requests at the commit: said so" has "$out" "#5 7 are all at abd"
pulls abd

# a same-repository pull request: the run lists it
artifact "$(body "5 / 300 tests selected" 43)" 5
jq '.workflow_run.pull_requests = [{number: 5, base: {repo: {id: 1}}, head: {sha: "abd"}}]' "$GITHUB_EVENT_PATH" > "$fake/e" && mv "$fake/e" "$GITHUB_EVENT_PATH"
out=$(run)
check "listed PR: updated" test "$(calls PATCH)$(grep -c 'pulls?state' "$fake/log" || true)" = "10"

jq '.workflow_run.event = "push"' "$GITHUB_EVENT_PATH" > "$fake/e" && mv "$fake/e" "$GITHUB_EVENT_PATH"
out=$(run)
check "a push's run: nothing to do" test "$(wc -l < "$fake/log" | tr -d ' ')" = 0

out=$(GITHUB_EVENT_NAME=pull_request_target run) && st=0 || st=$?
check "not workflow_run: refused" test "$st" = 1

if [ "$fails" -eq 0 ]; then echo "all passed"; else echo "$fails failed"; exit 1; fi

# shellcheck shell=bash disable=SC2154  # sourced: run.sh (or dev/report-test.sh) sets the variables below
# The pull request report, sourced by run.sh: the step summary (the full report) and the sticky PR
# comment (the short one). The render_* functions only print, so dev/report-test.sh can run them
# offline on a sample `auryn tests-for --json`.
#
# They read these variables:
#   sel       the tests-for JSON ("" when there is none: no coverage recorded yet)
#   all       true when the whole suite runs; why = the reason
#   selected, total   the two counts (empty when there is no coverage to count from)
#   run_url   the run's page, whose summary holds the full report
# report() also reads EVENT, COMMENT and PR, and writes GITHUB_OUTPUT: only a pull request gets
# the comment (a merge queue group has no pull request of its own to comment on).

COMMENT_MARKER='<!-- auryn-test-impact -->'

md_code() {  # PR-derived text (changed file names) as a Markdown code span: no formatting, links or HTML
  printf '`%s`' "$(tr '`' "'" <<<"$1")"
}

commas() {  # 1240 -> 1,240
  local n=$1 out=""
  while [ ${#n} -gt 3 ]; do out=",${n: -3}$out"; n=${n:0:${#n}-3}; done
  echo "$n$out"
}

headline() {  # "186 / 1,240 tests selected (85% not run)", or "(whole suite: why)"; $1 = short: no percentage
  if $all && { [ -z "$total" ] || [ "$total" = 0 ]; }; then  # no coverage: no count of the tests
    echo "All tests selected (whole suite: $(md_code "$why"))"
  elif [ -z "$total" ] || [ "$total" = 0 ]; then  # a graph whose coverage knows no test yet
    echo "$(commas "${selected:-0}") tests selected (no test coverage recorded yet)"
  elif $all; then
    echo "$(commas "$selected") / $(commas "$total") tests selected (whole suite: $(md_code "$why"))"
  elif [ "${1:-}" = short ]; then
    echo "$(commas "$selected") / $(commas "$total") tests selected"
  else
    echo "$(commas "$selected") / $(commas "$total") tests selected ($(( (total - selected) * 100 / total ))% not run)"
  fi
}

uncovered_count() { [ -n "$sel" ] && jq '(.uncovered // []) | length' <<<"$sel" || echo 0; }

# The last line of every step summary run.sh writes (an EXIT trap: the step ends on many paths, a
# failure's too): the Auryn that wrote it, the one this release of the action pins (AURYN_VERSION).
# Nothing when the step wrote no summary. Keeps the step's exit code.
summary_footer() {
  if [ -n "${AURYN_VERSION:-}" ] && [ -s "${GITHUB_STEP_SUMMARY:-/dev/null}" ]; then
    printf '\n<sub>Auryn %s · FalkorDB/auryn-test-impact@%s</sub>\n' "$AURYN_VERSION" "${AURYN_ACTION_VERSION:-dev}" \
      >> "$GITHUB_STEP_SUMMARY" 2>/dev/null || true
  fi
}

render_summary() {
  local n
  echo "### Auryn test impact"
  echo
  echo "**$(headline)**"
  echo
  if [ -z "$sel" ]; then
    [ -z "${detail:-}" ] || echo "$detail"
    return 0
  fi
  n=$(uncovered_count)
  if [ "$n" -gt 0 ]; then
    echo "- Coverage: $n changed function$([ "$n" = 1 ] || echo s) run by no known test."
    echo
    echo "<details><summary>Changed functions no test runs</summary>"
    echo
    jq -r '.uncovered[:100][] | "- `\(.)`"' <<<"$sel"
    jq -r '.uncovered | length | if . > 100 then "- … and \(. - 100) more" else empty end' <<<"$sel"
    echo "</details>"
  elif jq -e '(.changed // [1]) | length > 0' <<<"$sel" >/dev/null; then
    echo "- Coverage: every changed function is run by a known test$($all || echo ", and those tests are selected")."
  fi
  $all && return 0
  echo
  if ! jq -e '.tests | length > 0' <<<"$sel" >/dev/null; then
    echo "No test runs the code this change touches."
    return 0
  fi
  # Why, grouped; the list itself folded and capped (a summary holds 1 MiB at most).
  echo "Why these tests:"
  jq -r '[.tests[] | .[0] | if test("^covers ") then "run the changed code"
           elif test("outside any function") then "a change outside a function, in a file they run"
           elif test(" changed$") then "a changed file they run"
           else . end]
         | group_by(.) | map({r: .[0], n: length}) | sort_by(-.n)[] | "- \(.n): \(.r)"' <<<"$sel"
  echo
  echo "<details><summary>The tests</summary>"
  echo
  jq -r '.tests | to_entries | .[:500][] | "- `\(.key)`: \(.value | join("; "))"' <<<"$sel"
  jq -r '.tests | length | if . > 500 then "- … and \(. - 500) more (all of them are in the step log)" else empty end' <<<"$sel"
  echo "</details>"
}

# The step summary (in full); on a pull request, the comment, written to a file (the comment-file
# output; with the pull request's number beside it, as `pr`) and posted, if asked for. A token that
# can't write (a fork's pull request) leaves comment-posted false: a workflow_run workflow, which
# has a write token, can post the file (comment/action.yml).
report() {
  render_summary >> "$GITHUB_STEP_SUMMARY"
  [ "${EVENT:-}" = pull_request ] || return 0
  local dir="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/auryn-test-impact-comment" body
  body=$(render_comment)
  mkdir -p "$dir"
  printf '%s\n' "$body" > "$dir/comment.md"
  printf '%s\n' "$PR" > "$dir/pr"
  echo "comment-file=$dir/comment.md" >> "$GITHUB_OUTPUT"
  comment_posted=false
  if [ "${COMMENT:-false}" = true ]; then post_comment "$body"; fi
  echo "comment-posted=$comment_posted" >> "$GITHUB_OUTPUT"
}

# The sticky comment: a few lines, the numbers only. Its last line (the link) changes every run;
# post_comment leaves the comment alone when the rest is unchanged.
render_comment() {
  local head n
  # one line of printable text: a changed file's name may hold a newline or another control character
  head=$(printf %s "$(headline short)" | LC_ALL=C tr '\001-\010\012-\037\177' ' ')
  [ ${#head} -le 300 ] || head="${head:0:296}...\`"   # a long list of changed build files (the span closed)
  echo "$COMMENT_MARKER"
  echo "**Auryn test impact:** $head"
  n=$(uncovered_count)
  if [ "$n" -gt 0 ]; then
    echo
    echo "$n changed function$([ "$n" = 1 ] || echo s) run by no known test."
  fi
  echo
  echo "[Details →]($run_url)"
}

# Post the comment, or update the one posted before: the token's own comment that starts with the
# marker (anyone can paste the marker). Not from a run of an older commit (a rerun, a delayed run):
# its numbers would replace the newer ones. Never fails the job: a token that can't write (a fork's
# pull request) or an API that doesn't answer in time gets a notice. Sets comment_posted=true when
# the pull request's comment now holds $1 (posted, updated, or already the same).
post_comment() {
  local body=$1 api="$GITHUB_API_URL/repos/$GITHUB_REPOSITORY" tmp code id="" old="" page=1 found me
  tmp=$(mktemp)
  call() {  # method url [json] -> the HTTP status; the response in $tmp
    local data=(); [ $# -lt 3 ] || data=(--data "$3")
    curl -sS --connect-timeout 10 --max-time 30 -o "$tmp" -w '%{http_code}' -X "$1" -H "Authorization: Bearer $TOKEN" \
      -H "Accept: application/vnd.github+json" ${data[@]+"${data[@]}"} "$2" 2>/dev/null || echo 000
  }
  # the pull request's head now: a newer push makes this run's numbers old
  # (unverified -- an API error, a timeout -- counts as moved: never post on a head not confirmed)
  code=$(call GET "$api/pulls/$PR")
  if [ "$code" != 200 ]; then
    echo "::notice::Auryn test impact: can't read the pull request's head (HTTP $code); no comment posted."
    rm -f "$tmp"; return 0
  fi
  if [ "$(jq -r '.head.sha // empty' "$tmp")" != "${PR_HEAD_SHA:-}" ]; then
    echo "::notice::Auryn test impact: the pull request has moved past ${PR_HEAD_SHA:-this run}; its comment is left to the newer run."
    rm -f "$tmp"; return 0
  fi
  # who posts: GITHUB_TOKEN can't read /user, and posts as github-actions[bot]; a personal token can
  me="github-actions[bot]"
  if [ "$(call GET "$GITHUB_API_URL/user")" = 200 ]; then me=$(jq -r '.login // empty' "$tmp"); fi
  [ -n "$me" ] || me="github-actions[bot]"
  while :; do  # every page: an older comment may sit past the first thousands
    code=$(call GET "$api/issues/$PR/comments?per_page=100&page=$page")
    if [ "$code" != 200 ]; then
      echo "::notice::Auryn test impact: can't read this pull request's comments (HTTP $code); no comment posted."
      rm -f "$tmp"; return 0
    fi
    found=$(jq -c --arg m "$COMMENT_MARKER" --arg me "$me" \
      '[.[] | select(.user.login == $me and (.body // "" | startswith($m)))][0] // empty' "$tmp")
    if [ -n "$found" ]; then
      id=$(jq -r .id <<<"$found"); old=$(jq -r .body <<<"$found"); break
    fi
    [ "$(jq length "$tmp")" -lt 100 ] && break
    page=$((page + 1))
  done
  # word for word the same (a rerun of the same run): leave it. A new run with the same numbers still
  # updates it: its link is to this run's report, whose selection may differ (an edit notifies no one)
  if [ -n "$id" ] && [ "$old" = "$body" ]; then
    echo "The pull request's Auryn comment is up to date."
    comment_posted=true
    rm -f "$tmp"; return 0
  fi
  # the head once more, just before writing: listing the comments takes a while, and a push in that
  # time makes this run's numbers old (GitHub has no conditional write; this narrows the window)
  code=$(call GET "$api/pulls/$PR")
  if [ "$code" != 200 ] || [ "$(jq -r '.head.sha // empty' "$tmp")" != "${PR_HEAD_SHA:-}" ]; then
    echo "::notice::Auryn test impact: the pull request moved past ${PR_HEAD_SHA:-this run} (or its head can't be read); its comment is left to the newer run."
    rm -f "$tmp"; return 0
  fi
  local data; data=$(jq -n --arg b "$body" '{body: $b}')
  if [ -n "$id" ]; then code=$(call PATCH "$api/issues/comments/$id" "$data")
  else code=$(call POST "$api/issues/$PR/comments" "$data"); fi
  case "$code" in
    200|201) comment_posted=true
             if [ -n "$id" ]; then echo "Pull request comment updated."; else echo "Pull request comment posted."; fi ;;
    *) echo "::notice::Auryn test impact: can't write the pull request comment (HTTP $code: a fork's pull request, or no 'pull-requests: write'?)." ;;
  esac
  rm -f "$tmp"
  return 0
}

# A coverage gate that compares a pull request's coverage with the default branch's reads a run of
# a few tests as a drop. Codecov and Coveralls can carry the skipped tests' coverage forward from
# the base commit: say so once, when the repository uploads to one and carries nothing forward.
# Prints the note, or nothing. $1 = the checkout.
coverage_gate_note() {
  local root=${1:-.} cfg="" f flows=() cfgtext="" flowtext="" services=() reader
  for f in codecov.yml .codecov.yml codecov.yaml .codecov.yaml .github/codecov.yml .github/.codecov.yml \
           .github/codecov.yaml .github/.codecov.yaml dev/codecov.yml dev/.codecov.yml; do
    [ -f "$root/$f" ] && { cfg="$root/$f"; break; }
  done
  [ -d "$root/.github/workflows" ] && while IFS= read -r f; do flows+=("$f"); done \
    < <(find "$root/.github/workflows" -maxdepth 1 -type f \( -name '*.yml' -o -name '*.yaml' \))
  # the YAML without its comments, whole-line or trailing: a commented-out step or setting is off
  _gate_uncommented() { sed -E 's/(^|[[:space:]])#.*$//' "$@" 2>/dev/null || true; }
  [ -n "$cfg" ] && cfgtext=$(_gate_uncommented "$cfg")
  [ ${#flows[@]} -gt 0 ] && flowtext=$(_gate_uncommented "${flows[@]}")
  # Codecov: a config file or its upload action; carried forward by an active `carryforward: true`
  if [ -n "$cfg" ] || grep -q 'codecov/codecov-action' <<<"$flowtext"; then
    grep -qE '(^|[[:space:]{,])carryforward:[[:space:]]*true([[:space:],}]|$)' <<<"$cfgtext" || services+=(Codecov)
  fi
  # Coveralls: its upload action; carried forward by a `carryforward:` naming a flag (not empty or false)
  if grep -q 'coverallsapp/github-action' <<<"$flowtext"; then
    if ! grep -qE '^[[:space:]]*carryforward:[[:space:]]*["'"'"']?[A-Za-z0-9_$]' <<<"$flowtext" \
       || grep -qE '^[[:space:]]*carryforward:[[:space:]]*["'"'"']?false' <<<"$flowtext"; then
      services+=(Coveralls)
    fi
  fi
  [ ${#services[@]} -gt 0 ] || return 0
  local names=${services[0]} reader="${services[0]} reads"
  if [ ${#services[@]} -gt 1 ]; then names="${services[0]} and ${services[1]}" reader="they read"; fi
  echo "This repository uploads coverage to $names. A pull request that runs only its selected tests uploads less coverage than the default branch, which $reader as a drop. To carry the skipped tests' coverage forward, see https://github.com/FalkorDB/auryn-test-impact/blob/main/docs/coverage-gates.md"
}

picked() {  # $1 = tests-for JSON: how many tests it selects, counting a parametrized test by its cases
  jq '.selected_tests // (.tests | length)' <<<"$1"   # (selected_tests: Auryn 1.9.11+)
}
count_selected() {  # $1 = tests-for JSON, $2 = its tests file: the selected count for the summary
  if jq -e 'has("selected_tests")' <<<"$1" >/dev/null; then jq .selected_tests <<<"$1"  # by case (1.9.11+)
  else grep -c . "$2" || true; fi   # an older Auryn: one line per selected test
}

#!/usr/bin/env bash
# The flow, per event. Two homes for the graph:
#   embedded (default): a FalkorDB in this job; the graph comes from the Actions cache, and a push
#     to the default branch puts it back. A pull request (or a merge queue group) reads the default
#     branch's newest graph and saves none: its next run starts from the newest again.
#   a FalkorDB server (falkordb-host): the default branch's graph, and a copy per pull request,
#     copied afresh on every run of it (and one per merge queue group, named after its commit,
#     deleted once its tests are selected).
# push to the default branch -> move the graph to the pushed commit; re-record the coverage of the
#                               tests the push changed (all of them on a scheduled/manual run)
# pull_request opened/synced -> move the default branch's graph to the PR's commit, select tests
#                               (embedded: not saved; the next run starts from the newest again)
# merge_group                -> as a pull request, for the queue's commit (GITHUB_SHA, merge_group's
#                               head_sha) against the commit it was built on (base_sha): no PR
#                               comment (the step summary only), and the graph is never saved
# pull_request closed        -> server: delete the PR's graph (embedded: tidy.sh drops its entries)
# shard / merge inputs       -> the push run split across jobs (shard.sh): each shard decides and
#                               records as the push would, saving its part to an artifact; the merge
#                               job checks they agree, ingests them all and saves the graph
set -euo pipefail

export AURYN_HOME="$RUNNER_TEMP/auryn-home" AURYN_AUTO_INSTALL=0 AURYN_EMBED=0
out() { echo "$1=$2" >> "$GITHUB_OUTPUT"; }
# Every step summary this step writes ends with the Auryn that wrote it: the one this release of the
# action pins (AURYN_VERSION), so a report says which Auryn's selection it is. (An EXIT trap: the
# step ends on many paths, a failure's too. It keeps the step's exit code.)
summary_footer() {
  if [ -n "${AURYN_VERSION:-}" ] && [ -s "${GITHUB_STEP_SUMMARY:-/dev/null}" ]; then
    printf '\n<sub>Auryn %s · FalkorDB/auryn-test-impact@%s</sub>\n' "$AURYN_VERSION" "${AURYN_ACTION_VERSION:-dev}" \
      >> "$GITHUB_STEP_SUMMARY" 2>/dev/null || true
  fi
}
trap summary_footer EXIT
# Opt-in telemetry (ADR 0010; scripts/telemetry.py): one event per step, printed in the log first,
# 2 s to send and a wall-clock limit in all. It never changes the selection, the outputs or the exit
# code. Off (the default) does nothing at all: no file, no process, no token request, no network.
tlevel=off
case "${TELEMETRY:-off}" in
  counts|dashboard) tlevel=$TELEMETRY ;;
  off|false|'') ;;
  *) echo "::warning title=Auryn telemetry::telemetry: '$(tr -cd '[:alnum:]_-' <<<"$TELEMETRY")' is not off, counts or dashboard: nothing is sent." ;;
esac
# Our collector takes public repositories only, for now: from another, with our endpoint, nothing
# (one notice per job; telemetry.py keeps the same rule for the report step). Your own endpoint: any.
if [ "$tlevel" != off ] && [ "$(sed -E 's#^(https?://[^/]+).*#\1#' <<<"${TELEMETRY_ENDPOINT:-https://tia-telemetry.falkordb.com}")" = https://tia-telemetry.falkordb.com ]; then
  vis=$(jq -r '.repository.visibility // (if .repository.private == true then "private" elif .repository.private == false then "public" else "" end)' "${GITHUB_EVENT_PATH:-/dev/null}" 2>/dev/null || true)
  if [ -n "$vis" ] && [ "$vis" != public ]; then
    tlevel=off
    if [ ! -e "$RUNNER_TEMP/auryn-telemetry-public-only" ]; then
      echo "::notice title=Auryn telemetry::telemetry accepts public repositories only for now; skipped"
      : > "$RUNNER_TEMP/auryn-telemetry-public-only" 2>/dev/null || true
    fi
  fi
fi
telemetry() {  # $@ = the telemetry.py subcommand and its arguments
  [ "$tlevel" = off ] && return 0
  local py="$RUNNER_TEMP/auryn-venv/bin/python" rc=0; [ -x "$py" ] || py=python3
  "$py" "$GITHUB_ACTION_PATH/scripts/telemetry.py" --level "$tlevel" "$@" || rc=$?
  [ "$rc" = 0 ] || echo "::warning title=Auryn telemetry::telemetry skipped (exit $rc); CI is unaffected."
}
telemetry_sel() {  # $1 = the tests-for JSON, then the selection arguments
  [ "$tlevel" = off ] && return 0
  printf '%s' "$1" > "$RUNNER_TEMP/auryn-selection.json" 2>/dev/null || {
    echo "::warning title=Auryn telemetry::couldn't write the selection for telemetry; CI is unaffected."; return 0; }
  jq '.known_tests // 0' <<<"$1" > "$RUNNER_TEMP/auryn-telemetry-known" 2>/dev/null || true
  shift
  telemetry selection --selection "$RUNNER_TEMP/auryn-selection.json" "$@"
}
now() { date +%s.%N; }
# Run a command for at most SELECTION_TIMEOUT minutes (0 or empty: no limit). Exit 124 when it ran
# out of time: the caller falls back to the whole suite (a pull request) or a full recording (a push).
bounded() {
  local m=${SELECTION_TIMEOUT:-15}
  case "$m" in ''|*[!0-9]*) [ -z "$m" ] || { echo "::error::selection-timeout must be a number of minutes, not '$m'." >&2; exit 1; } ;; esac
  m=$((10#${m:-0}))   # (decimal: `08` isn't octal)
  [ "$m" = 0 ] && { "$@"; return; }
  local s=${_BOUNDED_SECONDS:-$((m * 60))}   # (dev/bounded-test.sh: seconds)
  if command -v timeout >/dev/null 2>&1; then timeout -k 30 "$s" "$@"; return; fi
  if command -v gtimeout >/dev/null 2>&1; then gtimeout -k 30 "$s" "$@"; return; fi
  local rc=0; perl -e 'alarm shift; exec @ARGV or die "exec: $!"' "$s" "$@" || rc=$?   # (macOS)
  [ "$rc" = 142 ] && return 124; return "$rc"
}
timed_out() { [ "$1" = 124 ] || [ "$1" = 137 ]; }   # (137: killed after the grace period)
since() { awk -v a="$1" -v b="$(now)" 'BEGIN { printf "%.1f", b - a }'; }
# One line: no newline may start another output in $GITHUB_OUTPUT, or another ::command::.
oneline() { tr '\r\n' '  ' <<<"$1" | sed 's/ *$//'; }
embedded=false; [ -z "$FDB_HOST" ] && embedded=true
# shellcheck source=scripts/report.sh
. "$(dirname "$0")/report.sh"
# shellcheck source=scripts/shard.sh
. "$(dirname "$0")/shard.sh"
SHARD=${SHARD:-} SHARD_ARGS=${SHARD_ARGS:-} MERGE=${MERGE:-false} SHARDS=${SHARDS:-} JOBS=${JOBS:-}
if [ -n "$JOBS" ] && ! [[ "$JOBS" =~ ^[1-9][0-9]*$ ]]; then echo "::error title=Auryn test impact::jobs '$JOBS': a number of tests at a time"; exit 1; fi
if problem=$(shard_inputs_error); then echo "::error title=Auryn test impact::$problem"; exit 1; fi
if [ -n "$SHARD" ] || [ "$MERGE" = true ]; then
  case "$EVENT" in push|schedule|workflow_dispatch) ;;
    *) echo "Shard and merge jobs record on the default branch; nothing to do on $EVENT."; exit 0 ;; esac
  case "$(auryn coverage collect --help 2>/dev/null || true)" in *--merge*) ;;
    *) echo "::error title=Auryn test impact::Recording in shards needs Auryn 1.9.11 or newer (the auryn-wheels given)."; exit 1 ;; esac
fi
# Set up Auryn for this job only: its agents' configs on the runner are left alone (1.2.0+;
# an older Auryn, from auryn-wheels, has no --no-agents and registers them, harmlessly, in the job)
agents=(); case "$(auryn install --help 2>/dev/null || true)" in *--no-agents*) agents=(--no-agents) ;; esac
# Embedded: whether the cached graph loads. One the embedded FalkorDB refuses (an RDB a newer
# FalkorDB wrote, read by an older release of the action, which pins an older Auryn; a truncated save) would fail every
# run, and the cache would hand the same entry to the next one: each restore keeps it from expiring.
# "This graph can't be loaded" is told from any other failure by starting again without it: when an
# empty database starts, the graph was the problem. Then a push records every test into a new graph
# and saves it (the next pull request selects from that), and a pull request runs every test. When
# the empty one fails too, the step fails (the quick start runs every test), as any failure does.
unloadable=false
load_cached() {
  [ -f "$AURYN_HOME/store.db" ] || return 0
  local err="$RUNNER_TEMP/auryn-load.log"
  auryn list >/dev/null 2>"$err" && return 0
  auryn stop >/dev/null 2>&1 || true   # (one that started but then failed: it holds the file)
  mv "$AURYN_HOME/store.db" "$RUNNER_TEMP/auryn-unloadable.db"
  if ! auryn list >/dev/null 2>>"$err"; then
    echo "::error title=Auryn test impact::The embedded FalkorDB doesn't start, even without the cached graph:"
    tail -n 20 "$err"; tail -n 20 "$AURYN_HOME/run/serve.log" 2>/dev/null || true
    exit 1
  fi
  unloadable=true
  local then="every test runs"
  case "$EVENT" in push|schedule|workflow_dispatch) then="this run records every test into a new graph" ;; esac
  echo "::warning title=Auryn test impact::The cached graph couldn't be loaded (an older Auryn or FalkorDB reading a newer one's, or a damaged save); it is set aside: $then."
  tail -n 20 "$AURYN_HOME/run/serve.log" 2>/dev/null || true
}
if $embedded; then
  [ "$EVENT_ACTION" = closed ] && exit 0
  mkdir -p "$AURYN_HOME"
  # The cached graph becomes the embedded FalkorDB's database before it starts.
  [ -f "$GRAPH_DIR/store.db" ] && cp "$GRAPH_DIR/store.db" "$AURYN_HOME/store.db"
  auryn install -y ${agents[@]+"${agents[@]}"} --backend local --trigger manual >/dev/null
  load_cached
  # No automatic background saves in this job (keep() saves once, at the end): they cost a fork and
  # a write each, and the one running when keep() comes refuses its SAVE. (keep() still waits one out.)
  auryn list >/dev/null 2>&1 || true   # (starts the server when there was no cached graph)
  "$RUNNER_TEMP/auryn-venv/bin/python" "$(dirname "$0")/save.py" off </dev/null 2>/dev/null \
    || echo "::notice title=Auryn test impact::Couldn't turn off the embedded FalkorDB's automatic saves; the save at the end waits for one that's running."
else
  conn=(--host "$FDB_HOST" --port "$FDB_PORT")
  [ -n "$FDB_USER" ] && conn+=(--username "$FDB_USER")
  [ -n "$FDB_PASS" ] && conn+=(--password "$FDB_PASS")
  [ "$FDB_SSL" = true ] && conn+=(--ssl)
  auryn install -y ${agents[@]+"${agents[@]}"} --backend remote "${conn[@]}" --trigger manual >/dev/null
fi

# Flush the embedded graph to disk and hand it to the save step.
keep() {
  $embedded || return 0
  # SAVE writes the database and returns when it's on disk; the server dies with the job.
  # (Stopping it takes seconds, and a stop that times out is a kill, which saves nothing.)
  # save.py first waits out a background save the server is running: SAVE is refused meanwhile.
  if ! "$RUNNER_TEMP/auryn-venv/bin/python" "$(dirname "$0")/save.py" save </dev/null; then
    echo "::error title=Auryn test impact::The graph couldn't be saved; $DEFAULT_BRANCH's graph stays at its previous commit."
    exit 1
  fi
  mkdir -p "$GRAPH_DIR"; cp "$AURYN_HOME/store.db" "$GRAPH_DIR/store.db"
  out save true
}

main_graph="${GRAPH//\//__}"
pr_graph="${main_graph}__pr-${PR}"
# A merge queue group's copy is deleted once its tests are selected (no later run reuses it); the
# hour's expiry only cleans up after a run that dies first.
graph_ttl=$TTL
# one per invocation: two jobs (or workflows) selecting for the same group must not delete each other's
if [ "$EVENT" = merge_group ]; then
  pr_graph="${main_graph}__mq-${GITHUB_SHA}-${GITHUB_RUN_ID}-${GITHUB_RUN_ATTEMPT}-$(od -An -N4 -tx4 /dev/urandom | tr -d ' ')"
  graph_ttl=1h
fi
$embedded && pr_graph="$main_graph"   # the cache keeps them apart
project="$(basename "$GITHUB_REPOSITORY")"
exists() { auryn graph info "$1" >/dev/null 2>&1; }

# `ingest repo . --ref SHA` builds a graph, or moves an existing one to SHA by delta sync, and
# records the commit (`ingest dir`/`sync` record a content hash, which git can't compare).
# It reads the commit's git tree, where a submodule is only a pointer to a commit: dependencies
# pulled in as submodules never enter the graph (a submodule bump still selects every test).
# The checkout may be shallow (fetch-depth 1): the commits the action diffs against are fetched by
# id, one commit each, without file contents (a diff reads the few files it needs).
# Whether this clone has commit $1. Never ask git to fetch it: once a --filter fetch made the
# clone partial, git fetches a missing object on the spot, with no --depth -- the commit's whole
# history (12 s on Backstage) -- where fetch() below takes only it (~2 s).
have() { GIT_NO_LAZY_FETCH=1 git cat-file -e "$1^{commit}" 2>/dev/null; }
# Three tries: a brief network failure would otherwise cost the PR its selection (the whole suite runs).
fetch() {
  local try
  for try in 1 2 3; do
    have "$1" && return 0
    git fetch -q --depth=1 --filter=blob:none origin "$1" 2>/dev/null
    have "$1" && return 0  # a fetch can fail after it got the commit
    [ "$try" = 3 ] || sleep "${FETCH_RETRY_SECS:-5}"
  done
  return 1
}
# The commit GitHub merged the pull request onto: the first parent of the merge commit checked out.
# Not always the event's base commit ($BASE_SHA): once the base branch has moved on, that one can be
# older, and a diff from it also holds what other pull requests merged since. Read from the commit
# itself, which a shallow checkout has (its parents it hasn't, so `HEAD^1` wouldn't resolve). Any
# other commit checked out (not the merge of $PR_HEAD_SHA): the event's.
merged_onto() {
  if is_pr_merge; then parents | head -1; else echo "$BASE_SHA"; fi
}
parents() {  # HEAD's parents, one a line
  git cat-file commit HEAD | sed -n '1,/^$/s/^parent //p'
}
is_pr_merge() {  # HEAD is GitHub's merge of $PR_HEAD_SHA: its second parent
  local second; second=$(parents | sed -n 2p)
  [ -n "$second" ] && [ "$second" = "$PR_HEAD_SHA" ]
}
synced() {  # the commit graph $1 was last updated to (empty if none)
  auryn graph info "$1" --json 2>/dev/null | jq -r --arg p "$project" '.projects[] | select(.name == $p) | .commit // empty' | head -1 || true
}
covered() {  # the commit graph $1's coverage was recorded at (Auryn 1.4.0+; empty if unknown)
  auryn graph info "$1" --json 2>/dev/null | jq -r --arg p "$project" '.projects[] | select(.name == $p) | .coverage_commit // empty' | head -1 || true
}
# Auryn 1.4.0+ remembers the commit graph $1's coverage is of, and selects by the changes since
# then: fetch it (a shallow checkout lacks it). Not found, it runs every test rather than guess.
fetch_covered() {
  local c; c=$(covered "$1")
  [ -z "$c" ] || fetch "$c" || true
}
# Where a pull request's changes are counted from: merged_onto(), unless the default branch's graph
# is behind it. $1 = the commit the graph's coverage was recorded at (else the one it was synced to;
# empty: unknown). A test the default branch gained after that recording has no coverage in the
# graph and no line in the diff from merged_onto: it would go unselected even when it runs the pull
# request's code. Behind (a push still recording, or one whose recording failed), the diff is from
# the graph's commit: it also holds the default branch's changes since, so their tests run too.
# More tests while the recording catches up, never fewer. At merged_onto or ahead of it: the narrow
# diff. Ancestry: git when it has the history, else GitHub's compare API (a depth-1 checkout).
# Unknown, unfetchable or a failed API call: the wider choice, never the narrow one. Any other
# commit checked out (not the merge of $PR_HEAD_SHA): the event's base. (Auryn 1.4.0+ diffs from
# the coverage's commit itself when it knows it; this also covers a graph without one, and the
# files the action reads from the diff.) With Auryn's --own-changes ($own_changes: 1.15.0+, and only
# when the graph knows its coverage's commit: Auryn counts the lag from that one): merged_onto.
# Auryn then counts the pull request's own changes, and of the tests the default branch's changes
# since the recording select, runs those that can reach them: a lockfile or a workflow another pull
# request changed no longer runs the whole suite here. Nothing known of the graph's commit (none, or
# one that can't be fetched): nothing (the caller runs every test), never the narrow diff.
pr_base() {
  local onto graph=$1 status
  is_pr_merge || { echo "$BASE_SHA"; return 0; }
  onto=$(merged_onto)
  if [ -z "$graph" ] || ! fetch "$graph"; then
    echo "The graph's commit is unknown or can't be fetched: running every test, as the graph may be behind $onto." >&2
    return 0
  fi
  if [ "${own_changes:-false}" = true ]; then echo "$onto"; return 0; fi
  if [ "$graph" = "$onto" ] || GIT_NO_LAZY_FETCH=1 git merge-base --is-ancestor "$onto" "$graph" 2>/dev/null; then
    echo "$onto"; return 0
  fi
  status=$(curl -fsS -H "Authorization: Bearer $TOKEN" \
    "$GITHUB_API_URL/repos/$GITHUB_REPOSITORY/compare/$graph...$onto" 2>/dev/null | jq -r '.status // empty' 2>/dev/null || true)
  case "$status" in
    identical|behind) echo "$onto" ;;   # merged_onto is the graph's commit, or one before it
    *) echo "The graph is of $graph, not of $onto (${status:-the compare API failed}): comparing with the graph's commit, which also counts $DEFAULT_BRANCH's changes since." >&2
       echo "$graph" ;;
  esac
}
# Whether to pass Auryn's --own-changes (1.15.0+). $1 = the commit the graph's coverage is of (empty:
# unknown). Only when it is known: Auryn counts the graph's lag from it, and with none it would count
# no lag at all (pr_base then compares with the graph's commit instead).
own_changes_ok() {
  case "$(auryn tests-for --help 2>/dev/null || true)" in *--own-changes*) ;; *) return 1 ;; esac
  [ -n "$1" ] && return 0
  echo "The graph doesn't know its coverage's commit: comparing with the graph's commit, not counting the pull request's own changes alone." >&2
  return 1
}
# Whether to pass Auryn's --coverage-ancestor (1.15.5+): the commit the graph's coverage is of ($1) is
# the base ($2) or an ancestor of it. Auryn checks that with git, which a depth-1 checkout can't
# show: without the flag it counts the coverage as newer than the code under test and runs more
# tests (every test when the change touches code no test runs). Here: git when it has the history,
# else GitHub's compare API ("ahead": the base is after the graph's commit). Unknown, a failed call
# or any other answer (behind, diverged): no flag, never the narrower choice.
coverage_ancestor() {
  local at=$1 base=$2 status="" rc body
  case "$(auryn tests-for --help 2>/dev/null || true)" in *--coverage-ancestor*) ;; *) return 1 ;; esac
  [ -n "$at" ] && [ -n "$base" ] || return 1
  [ "$at" = "$base" ] && return 0
  if [ "$(git rev-parse --is-shallow-repository 2>/dev/null)" = false ]; then
    # the whole history: git's answer is final (0 yes, 1 no); only an error asks the API
    rc=0; GIT_NO_LAZY_FETCH=1 git merge-base --is-ancestor "$at" "$base" 2>/dev/null || rc=$?
    case "$rc" in 0) return 0 ;; 1) echo "The graph's coverage is of $at, which isn't $base or before it: Auryn counts it as newer than the code under test." >&2; return 1 ;; esac
  fi
  # (a failed or cut-short call answers nothing, whatever it printed)
  if body=$(curl -fsS --connect-timeout 10 --max-time 60 -H "Authorization: Bearer $TOKEN" \
      "$GITHUB_API_URL/repos/$GITHUB_REPOSITORY/compare/$at...$base" 2>/dev/null); then
    status=$(jq -r '.status // empty' <<<"$body" 2>/dev/null || true)
  fi
  case "$status" in identical|ahead) return 0 ;; esac
  echo "The graph's coverage is of $at, which isn't known to be $base or before it (${status:-the compare API failed}): Auryn counts it as newer than the code under test." >&2
  return 1
}
why_all() {  # $1 = tests-for JSON with a non-empty run_all
  jq -r '.run_all_reason // ((.run_all | join(", ")) + " changed")' <<<"$1"
}

at_head() {  # $1 = graph
  local at; at=$(synced "$1")
  # Delta sync diffs the graph's commit against HEAD. If that commit can't be had (force-pushed
  # away), the graph is dropped and rebuilt from the default branch's, rather than synced blind.
  if [ -n "$at" ] && ! fetch "$at"; then
    echo "::notice::$1 was at $at, which is gone; starting it again."
    if [ "$EVENT" != push ] && $embedded; then
      gone=true; return 0   # the cache holds no other graph for this run: the caller runs everything
    elif [ "$1" != "$main_graph" ] && exists "$main_graph"; then
      auryn graph copy "$main_graph" "$1" --replace --expire "$graph_ttl"
      at=$(synced "$1"); [ -z "$at" ] || fetch "$at" || auryn graph delete "$1" --missing-ok
    else
      auryn graph delete "$1" --missing-ok
    fi
  fi
  AURYN_GRAPH="$1" auryn ingest repo . --ref "$(git rev-parse HEAD)" --project-name "$project" \
    --trigger manual --deep off
}

list="$RUNNER_TEMP/auryn-tests.txt"   # the selected test ids, one per line
durations="$RUNNER_TEMP/auryn-durations.json"   # {test id: seconds}, as the coverage recording timed them
plugin_dir="$RUNNER_TEMP/auryn-pytest"   # tests-for --pytest-plugin: auryn_select.py and its lists
big() {  # $1 = tests-for JSON: true when it selects run-all-above percent of the known tests or more
  jq -e --argjson p "$RUN_ALL_ABOVE" '.known_tests > 0 and ((.selected_tests // (.tests | length)) * 100 >= .known_tests * $p)' <<<"$1" >/dev/null
}

# A push run whose commit is older than the graph's: "Re-run all jobs" on an older push after a
# newer one saved. Recording would move the newest graph back to the older commit, save it as the
# newest entry, and the tidy step would delete the newer one. Such a run records nothing (its tests
# still run). $1 = the commit the graph is at (empty: none). True when HEAD is an ancestor of it.
# Ancestry: git when it has the history, else GitHub's compare API (a depth-1 checkout). Anything
# else -- the API fails, the graph's commit can't be fetched (gone after a force-push, or a network
# error), or the histories diverged (a re-run from a history a force-push replaced) -- only the
# branch's tip records: never a run that might move the graph back.
behind_graph() {
  local at=$1 head status tip
  head=$(git rev-parse HEAD)
  [ -n "$at" ] && [ "$at" != "$head" ] || return 1
  if fetch "$at"; then
    GIT_NO_LAZY_FETCH=1 git merge-base --is-ancestor "$at" "$head" 2>/dev/null && return 1
    GIT_NO_LAZY_FETCH=1 git merge-base --is-ancestor "$head" "$at" 2>/dev/null && return 0
  fi
  status=$(curl -fsS -H "Authorization: Bearer $TOKEN" \
    "$GITHUB_API_URL/repos/$GITHUB_REPOSITORY/compare/$at...$head" 2>/dev/null | jq -r '.status // empty' 2>/dev/null || true)
  case "$status" in
    behind) return 0 ;;  # HEAD is a commit before the graph's
    ahead) return 1 ;;   # after it: the sync moves the graph on
  esac
  at_tip && return 1
  echo "Can't tell whether $head comes after the graph's commit $at (${status:-the compare API failed}), and it isn't $DEFAULT_BRANCH's tip." >&2
  return 0
}
at_tip() {  # HEAD is the default branch's tip now
  local tip; tip=$(git ls-remote origin "refs/heads/$DEFAULT_BRANCH" 2>/dev/null | cut -f1 || true)
  [ -n "$tip" ] && [ "$tip" = "$(git rev-parse HEAD)" ]
}

# Coverage on the default branch: which tests to record. $1 = the graph, $2 = the commit it was at
# before this run's sync. Only the tests the push changed run again; every other test's coverage
# still holds (nothing it ran changed). Everything runs for a new graph, a build-file change, a big
# selection, and on a scheduled or manual run: the backstop for what coverage can't see.
# Sets why (non-empty: record every test), and otherwise sel, the tests in $list and since. Shard
# jobs decide here too, each from the same graph and diff: the same decision (shard.sh checks it).
# full-recording: code (Auryn 1.15.0+, which reports run_all_code and run_all_rest): a push whose
# files needing the whole suite are none of them code (a lockfile, a workflow, a manifest) keeps the
# coverage of the tests the rest of it doesn't select. Those files change how the suite runs, not
# which functions a test runs; the scheduled run records every test. Sets not_code to them, and sel
# to the rest of the selection: its own count and time (run_all_rest), not the whole suite's.
# $1 = tests-for JSON.
coverage_holds() {
  [ "${FULL_RECORDING:-any}" = code ] || return 1
  jq -e '(.run_all_code | length) == 0 and (.run_all_rest | type) == "object"' <<<"$1" >/dev/null 2>&1 || return 1
  not_code=$(why_all "$1")
  sel=$(jq -c '.selected_tests = .run_all_rest.selected_tests | .known_tests = (.run_all_rest.known_tests // .known_tests)
               | .time = .run_all_rest.time | .run_all = []
               | .run_all_reason = null' <<<"$1")
}

decide() {
  local g=$1 prev=$2 from
  why="" sel="" since=() not_code=""
  if [ "$EVENT" != push ]; then why="a $EVENT run records every test"
  elif ${unloadable:-false}; then why="the cached graph couldn't be loaded"
  elif [ -z "$prev" ] || ! fetch "$prev"; then why="a new graph"
  else
    fetch_covered "$g"
    local rc=0
    sel=$(AURYN_GRAPH="$g" bounded auryn tests-for --base "$prev" --head "$(git rev-parse HEAD)" --json) || rc=$?
    if timed_out "$rc"; then why="the test selection took longer than ${SELECTION_TIMEOUT:-15} minutes (selection-timeout)"; sel=""
    elif [ "$rc" != 0 ]; then exit "$rc"
    elif jq -e '(.run_all | length) > 0' <<<"$sel" >/dev/null && ! coverage_holds "$sel"; then why="$(why_all "$sel")"
    elif jq -e '.known_tests == 0' <<<"$sel" >/dev/null; then why="no coverage recorded yet"
    # (with full-recording: code and only non-code files needing every test, sel is the rest of the
    # selection: coverage_holds)
    elif big "$sel"; then why="$(picked "$sel") of $(jq .known_tests <<<"$sel") tests changed"
    fi
  fi
  [ -n "$why" ] && return 0
  jq -r '.tests | keys[]' <<<"$sel" > "$list"
  # --since: these are the tests the changes since that commit need, so the coverage is now of
  # HEAD (1.4.0+, which reports diffed_from)
  from=$(jq -r '.diffed_from // empty' <<<"$sel"); [ -z "$from" ] || since=(--since "$from")
}

# A recording that fails fails this step, which the quick start's `continue-on-error` hides: the job
# stays green, and every pull request then runs the whole suite, saying only "no coverage recorded
# yet". So it says so where it shows: an error annotation on the run's page, and the step summary,
# each naming the fix. The step still fails (the test step then runs every test).
# $1 = the graph, $2 = its commit before this run's sync (empty: none yet), then coverage collect's
# arguments. Auryn's messages still stream to the log; its stderr is also kept for the diagnosis.
collect() {
  local g=$1 prev=$2 err="$RUNNER_TEMP/auryn-collect.err" rc=0; shift 2
  { AURYN_GRAPH="$g" auryn coverage collect "$@" 2>&1 1>&3 3>&- | tee "$err" >&2; } 3>&1 || rc=$?
  [ "$rc" = 0 ] && return 0
  recording_failed "$err" "$prev"
  exit "$rc"
}
recording_failed() {  # $1 = Auryn's stderr, $2 = the graph's commit before (empty: none yet)
  local first fix after cfg=".auryn/tests.toml" doc="https://github.com/FalkorDB/auryn-test-impact/blob/v1/docs/custom-runners.md"
  # its first error (`error: <runner>: ...`, then click's `Error: ...`), colours stripped
  first=$(awk '{ gsub(/\033\[[0-9;]*m/, "") } sub(/^(error|Error): /, "") { print; exit }' "$1" 2>/dev/null || true)
  case "$first" in
    *"no test runner found"*)
      fix="Auryn found no test runner in this checkout: name yours in $cfg (\`[[runner]]\` with \`kind = \"pytest\"\`, or a \`command\` runner for any other suite); see $doc" ;;
    *"tests failed -- is this the environment"*)
      fix="most tests failed under the recording, which runs the runner's plain command in this job (\`pytest\`, \`jest\`, \`go test\`...). Install what the tests need before the Auryn step; if your suite needs flags or a config (\`jest --config ...\`), give the same command in $cfg (\`command = \"npx jest --config ...\"\` under \`[[runner]]\`, \`kind = \"jest\"\`); see $doc" ;;
    *"lists no tests"*|*"no runner lists any test"*)
      fix="the runner listed no tests: check its \`root\`, \`list\` or \`command\` in $cfg, and that the job installed the test dependencies before the Auryn step; see $doc" ;;
    *)
      fix="see the Auryn step's log above the error" ;;
  esac
  if [ -n "$2" ]; then after="$DEFAULT_BRANCH's graph stays at ${2:0:12}, and pull requests keep selecting from it"
  else after="there is no graph yet, so every pull request runs the whole suite until a push records one"; fi
  first=$(oneline "$first"); first=${first%:}   # ("exited with code 4:", its output on the next lines)
  local line="No coverage recorded${first:+: $first}"; [[ $line == *[.?!] ]] || line="$line."
  line=$(oneline "$line Fix: $fix. Until then, $after.")
  echo "::error title=Auryn test impact: the recording failed::${line//%/%25}"
  { printf '### Auryn test impact\n**The recording failed: no coverage was recorded.**'
    [ -z "$first" ] || printf ' `%s`' "$(oneline "$first" | tr '`' "'")"
    printf '\n\n- **Fix:** %s\n- Until then, %s.\n- This step failed; with `continue-on-error: true` the job stays green and the test step runs every test.\n' "$fix" "$after"
  } >> "$GITHUB_STEP_SUMMARY"
}

record() {  # $1 = the graph, $2 = the commit it was at before this run's sync
  local g=$1
  only=(); for r in $RUNNERS; do only+=(--runner "$r"); done
  [ -z "$JOBS" ] || only+=(--jobs "$JOBS")   # tests run at a time (memory: fewer)
  decide "$g" "$2"
  local t0; t0=$(now)
  if [ -n "$why" ]; then
    echo "Recording every test's coverage: $why."
    collect "$g" "$2" --path . ${only[@]+"${only[@]}"}
    printf '### Auryn test impact\nRecorded the coverage of every test: %s.\n' "$why" >> "$GITHUB_STEP_SUMMARY"
  else
    [ -z "${not_code:-}" ] || echo "Not re-recording every test: $not_code, none of it code (full-recording: code)."
    collect "$g" "$2" --path . ${only[@]+"${only[@]}"} --tests "$list" ${since[@]+"${since[@]}"}
    # (after the recording: one that fails reports only its failure)
    printf '### Auryn test impact\nRe-recorded the coverage of %s tests this push changed, of %s.\n' \
      "$(wc -l < "$list" | tr -d ' ')" "$(jq .known_tests <<<"$sel")" >> "$GITHUB_STEP_SUMMARY"
    [ -z "${not_code:-}" ] ||
      printf 'Every other test keeps its coverage: %s, none of it code (`full-recording: code`).\n' "$not_code" >> "$GITHUB_STEP_SUMMARY"
  fi
  # a push's recording is Auryn's own cost; whole = a full recording
  if [ -n "$why" ]; then
    if [ -n "$sel" ]; then  # a build file or the threshold: the selection's counts and estimates still hold
      telemetry_sel "$sel" --run-all true --reason-kind full_recording --recording-seconds "$(since "$t0")"
    else
      telemetry selection --run-all true --reason-kind full_recording --recording-seconds "$(since "$t0")"
    fi
  else
    telemetry_sel "$sel" --run-all false --recording-seconds "$(since "$t0")"
  fi
}

# Shard mode: this job's part of the suite (shard-args, runners), recorded as record() would, to
# $SHARD_DIR for the merge job instead of into the graph. $1 = the graph, $2 = its commit before.
record_shard() {
  local g=$1 prev=$2 head
  unset TOKEN   # the shard's tests need no GitHub token (the upload step has its own)
  head=$(git rev-parse HEAD)
  only=(); for r in $RUNNERS; do only+=(--runner "$r"); done
  [ -z "$JOBS" ] || only+=(--jobs "$JOBS")   # tests run at a time (memory: fewer)
  decide "$g" "$prev"
  # pytest reads its extra arguments from PYTEST_ADDOPTS, in the listing and in the run alike
  local addopts="${PYTEST_ADDOPTS:-}"; [ -z "$SHARD_ARGS" ] || addopts="${addopts:+$addopts }$SHARD_ARGS"
  rm -rf "$SHARD_DIR"; mkdir -p "$SHARD_DIR"
  if [ -n "$why" ]; then
    echo "Shard $SHARD: recording every test's coverage: $why."
    PYTEST_ADDOPTS="$addopts" collect "$g" "$prev" --path . ${only[@]+"${only[@]}"} --save "$SHARD_DIR"
    printf '### Auryn test impact: shard %s\nRecorded the coverage of every test of this shard: %s.\n' "$SHARD" "$why" >> "$GITHUB_STEP_SUMMARY"
  else
    # every shard is given the push's whole selection: Auryn runs the part this shard lists (none: a
    # recording of no test, which the merge takes), and the merge refuses differing selections
    echo "Shard $SHARD: re-recording the coverage of this shard's tests of the $(wc -l < "$list" | tr -d ' ') this push changed."
    PYTEST_ADDOPTS="$addopts" collect "$g" "$prev" --path . ${only[@]+"${only[@]}"} --tests "$list" \
      ${since[@]+"${since[@]}"} --save "$SHARD_DIR"
    printf '### Auryn test impact: shard %s\nRe-recorded this shard'"'"'s part of the %s tests this push changed, of %s.\n' \
      "$SHARD" "$(wc -l < "$list" | tr -d ' ')" "$(jq .known_tests <<<"$sel")" >> "$GITHUB_STEP_SUMMARY"
  fi
  local from=""; [ ${#since[@]} -eq 0 ] || from=${since[1]}
  write_plan "$SHARD_DIR" "$SHARD" "$head" "$prev" "$why" "$from" "$list" "$( [ -n "$sel" ] && jq '.known_tests // 0' <<<"$sel" || echo 0)"
  out shard-saved true
}

# Merge mode: the shards' recordings ($SHARDS_DIR, one folder per shard) into the graph, as one
# recording job would. $1 = the graph, $2 = its commit before this run's sync.
merge_shards() {
  local g=$1 plan
  plan=$(check_shards "$SHARDS_DIR" "$SHARDS" "$(git rev-parse HEAD)" "$2") || {
    echo "::error title=Auryn test impact::Shards not merged: $(oneline "$plan")"; exit 1; }
  # the commit the shards' coverage was recorded from (--since): Auryn moves the coverage on from it
  # only when it has it, which a shallow checkout doesn't
  local from; from=$(jq -r '.since // empty' <<<"$plan"); [ -z "$from" ] || fetch "$from" || true
  # incremental: the starting graph must be synced from, not rebuilt (at_head's fallback when its
  # commit can't be had), or the tests no shard re-recorded would lose their coverage
  if [ "$(jq -r .mode <<<"$plan")" = incremental ] && ! fetch "$2"; then
    echo "::error title=Auryn test impact::Shards not merged: can't fetch the graph's commit $2."; exit 1
  fi
  at_head "$g"
  collect "$g" "$2" --path . --merge "$SHARDS_DIR"
  local n; n=$(find "$SHARDS_DIR" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ')
  if [ "$(jq -r .mode <<<"$plan")" = full ]; then
    printf '### Auryn test impact\nRecorded the coverage of every test, in %s shards: %s.\n' "$n" "$(jq -r .why <<<"$plan")" >> "$GITHUB_STEP_SUMMARY"
  else
    printf '### Auryn test impact\nRe-recorded the coverage of %s tests this push changed, of %s, in %s shards.\n' \
      "$(jq -r .selected <<<"$plan")" "$(jq -r .known_tests <<<"$plan")" "$n" >> "$GITHUB_STEP_SUMMARY"
  fi
}

case "$EVENT:$EVENT_ACTION" in
  push:*|schedule:*|workflow_dispatch:*)
    if [ "$GITHUB_REF" != "refs/heads/$DEFAULT_BRANCH" ]; then
      echo "Not the default branch; nothing to do."; exit 0
    fi
    out graph "$main_graph"
    graph_at=$(synced "$main_graph")
    # (a graph that couldn't be loaded: its commit is unknown, and only the tip may replace it -- an
    # older push re-run, whose Auryn can't read the newer graph, would otherwise save an older one)
    if { $unloadable && ! at_tip; } || behind_graph "$graph_at"; then
      at_was=${graph_at:-unknown, as the graph could not be loaded}   # (no quote inside ${...:-}: bash reads one as a quote)
      echo "::notice title=Auryn test impact::$GITHUB_SHA may be older than the commit $DEFAULT_BRANCH's graph is at ($at_was): a re-run of an older push? Its coverage isn't recorded, so the graph doesn't move back; run every test as usual."
      printf '### Auryn test impact\nNothing recorded: %s may be older than the commit the graph is at (%s), which keeps its coverage.\n' "$GITHUB_SHA" "${graph_at:-unknown}" >> "$GITHUB_STEP_SUMMARY"
      out run-all true
      exit 0
    fi
    if [ -n "$SHARD" ] && ! $embedded; then
      # a copy of its own: shard jobs run at once, and only the merge job updates the graph
      stage="${main_graph}__shard-${SHARD}-${GITHUB_RUN_ID}-${GITHUB_RUN_ATTEMPT}"
      if exists "$main_graph"; then
        auryn graph copy "$main_graph" "$stage" --replace --expire 1d
      else
        auryn graph delete "$stage" --missing-ok
      fi
      prev=$(synced "$stage")
      at_head "$stage"
      record_shard "$stage" "$prev"
      auryn graph delete "$stage" --missing-ok
    elif $embedded; then
      prev=$(synced "$main_graph")
      if [ "$MERGE" = true ]; then
        merge_shards "$main_graph" "$prev"
      else
        at_head "$main_graph"
        if [ -n "$SHARD" ]; then record_shard "$main_graph" "$prev"; else record "$main_graph" "$prev"; fi
      fi
      [ -n "$SHARD" ] || keep   # a shard job's graph goes nowhere: the merge job saves the graph
    else
      # A staging copy renamed over the graph at the end: a PR copying it never catches it half-updated.
      stage="${main_graph}__staging"
      if exists "$main_graph"; then
        auryn graph copy "$main_graph" "$stage" --replace --expire 1d  # a failed run leaves no litter
      else
        auryn graph delete "$stage" --missing-ok
      fi
      prev=$(synced "$stage")
      if [ "$MERGE" = true ]; then
        merge_shards "$stage" "$prev"
      else
        at_head "$stage"
        record "$stage" "$prev"
      fi
      exists "$main_graph" || auryn graph expire "$stage" 1d
      auryn graph rename "$stage" "$main_graph" --replace
    fi
    ;;
  pull_request:closed|pull_request_target:closed)
    # (embedded: the graph is the cache's; tidy.sh drops a pull request's entries, and pr_graph is
    # the default branch's name here)
    $embedded && exit 0
    auryn graph delete "$pr_graph" --missing-ok
    ;;
  pull_request:*|merge_group:*)   # report() (report.sh) comments on a pull request only
    out graph "$pr_graph"
    run_url="$GITHUB_SERVER_URL/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID"
    everything() {  # no selection to make: run the whole suite. $1 = why, $2 = the same, short, $3 = its kind
      local line; line=$(oneline "all tests selected (whole suite: $2)")   # no coverage: no count of the tests either
      echo "::notice title=Auryn test impact::${line//%/%25}"
      echo "::notice::$1"
      out run-all true; out tests ""; : > "$list"; out tests-file "$list"
      echo "{}" > "$durations"; out durations-file "$durations"
      out selected ""; out total ""; out summary "$line"
      sel="" all=true why="$2" selected="" total="" detail="$1"
      report
      telemetry selection --run-all true --reason-kind "${3:-no_recording}" --artifact-dir "$RUNNER_TEMP/auryn-tia-selection"
      exit 0
    }
    $unloadable && everything "the cached graph of $DEFAULT_BRANCH couldn't be loaded (an older Auryn or FalkorDB reading a newer one's, or a damaged save). The next push to $DEFAULT_BRANCH records a new one." \
      "the cached graph couldn't be loaded" graph_unloadable
    if ! exists "$pr_graph" && { $embedded || ! exists "$main_graph"; }; then
      everything "no graph for $DEFAULT_BRANCH yet, or its cache entry expired. A push to $DEFAULT_BRANCH builds it: if one already ran, its recording may have failed: see that run's summary for the cause and the fix." \
        "no coverage recorded yet" no_recording
    fi
    # A fresh copy every run: the default branch's coverage may have been recorded again since the
    # last one (its tests' "failed last run" flags too). GRAPH.COPY is atomic, and so is --replace's
    # rename into place. Auryn before 1.1.1 has no --replace: it keeps the PR's first copy; another
    # run of this PR may create it first then, and auryn refuses to overwrite it, which is fine.
    if ! $embedded && exists "$main_graph"; then
      if auryn graph copy --help 2>/dev/null | grep -q -- --replace; then
        auryn graph copy "$main_graph" "$pr_graph" --expire "$graph_ttl" --replace
      else
        exists "$pr_graph" || auryn graph copy "$main_graph" "$pr_graph" --expire "$graph_ttl" || exists "$pr_graph"
      fi
    fi
    # The commit of the graph this run selects from, before the sync below moves it: its coverage's
    # (copies carry it, syncs leave it). Without one, the commit it was synced to, only when the
    # default branch's graph is at the same one: a copy made before a push published a newer graph,
    # or an Auryn without --replace keeping the PR's first copy (synced to an earlier merge of the
    # PR), would name a commit this copy isn't of. Unsure: none (pr_base: every test runs).
    covered_at=$(covered "$pr_graph")
    graph_at=""
    if [ "$EVENT" != merge_group ] && [ "$(git rev-parse HEAD)" != "$PR_HEAD_SHA" ]; then
      graph_at=$covered_at
      if [ -z "$graph_at" ]; then
        graph_at=$(synced "$pr_graph")
        [ "$pr_graph" = "$main_graph" ] || [ "$graph_at" = "$(synced "$main_graph")" ] || graph_at=""
      fi
    fi
    # Auryn 1.15.0+: the change is the pull request's own, however far behind the graph is (pr_base).
    # Only when the graph knows its coverage's commit: Auryn counts the lag from there, and without
    # one (a recording that saw an untracked file, or a test it couldn't place) it would count none,
    # missing the tests the default branch gained since. Then the graph's commit, as before.
    own_changes=false; ! own_changes_ok "$covered_at" || own_changes=true
    gone=false; at_head "$pr_graph"   # (not `at_head || ...`: that would switch off set -e inside it)
    $gone && everything "the graph's commit is gone (a force-push?). The next push to $DEFAULT_BRANCH builds a fresh one." \
      "the graph's commit is gone" graph_commit_gone
    $embedded || auryn graph expire "$pr_graph" "$graph_ttl"
    head=$(git rev-parse HEAD)
    if [ "$EVENT" = merge_group ]; then
      # the queue's commit sits on the target branch's tip, which the event names: no history or API needed
      base=$BASE_SHA
    elif [ "$head" = "$PR_HEAD_SHA" ]; then
      # The workflow checked out the PR branch itself: its changes are those since it branched off.
      # git finds the merge base when the history is there; else GitHub's compare API does.
      # A merge queue group's commit (the checkout's default) is built on BASE_SHA: the merge base
      # is BASE_SHA itself, and the changes are what the group adds on top of it.
      base=$(git merge-base "$BASE_SHA" HEAD 2>/dev/null || curl -fsS -H "Authorization: Bearer $TOKEN" \
        "$GITHUB_API_URL/repos/$GITHUB_REPOSITORY/compare/$BASE_SHA...$head" | jq -r .merge_base_commit.sha)
    else
      # actions/checkout's default: GitHub's merge of the PR into the base branch, whose changes
      # are exactly what it adds to the commit it was merged onto -- or, while the default branch's
      # graph is behind that commit, what it adds to the graph's (pr_base).
      base=$(pr_base "$graph_at")
      [ -n "$base" ] || everything "the commit the default branch's graph is of is unknown, or can't be fetched: it may be behind the commit this pull request was merged onto, missing the tests added since." \
        "the graph's commit is unknown" graph_commit_unknown
    fi
    fetch "$base" || { echo "::error::Can't fetch the base commit $base."; exit 1; }
    # commit to commit: a diff against the working tree would look inside every submodule
    fetch_covered "$pr_graph"
    # The pytest selection plugin (Auryn 1.9.7+): a job's pytest collects only the selected files with
    # it and runs only the selected tests, so a module skipped at import there doesn't stop pytest
    plugin=(); case "$(auryn tests-for --help 2>/dev/null || true)" in
      *--pytest-plugin*) plugin=(--pytest-plugin "$plugin_dir") ;; esac
    sel_t0=$(now)
    own=(); ! $own_changes || own=(--own-changes)
    ! $own_changes || ! coverage_ancestor "$covered_at" "$base" || own+=(--coverage-ancestor)
    rc=0
    sel=$(AURYN_GRAPH="$pr_graph" bounded auryn tests-for --base "$base" --head "$head" --json ${plugin[@]+"${plugin[@]}"} ${own[@]+"${own[@]}"}) || rc=$?
    if timed_out "$rc"; then
      everything "Auryn's test selection took longer than ${SELECTION_TIMEOUT:-15} minutes (the selection-timeout input): every test runs rather than a selection cut short." \
        "the test selection timed out" selection_timeout
    fi
    [ "$rc" = 0 ] || exit "$rc"
    echo "$sel"
    if ! $embedded && [ "$EVENT" = merge_group ]; then  # selected: the group's copy is done with
      auryn graph delete "$pr_graph" --missing-ok ||
        echo "::notice::Couldn't delete $pr_graph; it expires in an hour."
    fi
    # tests: {runner id: [reasons]}; run_all: the build files that changed (empty = no)
    all=false; why=""; why_kind=""   # why_kind: the reason's category, for telemetry
    # A file that needs the whole suite may concern one job only (its lockfile): for the others,
    # the files and the rest of the selection, which they run instead (or all, when that is big)
    scoped="$RUNNER_TEMP/auryn-scoped-tests.txt"; : > "$scoped"; scoped_all=false
    if jq -e '(.run_all | length) > 0' <<<"$sel" >/dev/null; then
      all=true; why="$(why_all "$sel")"
      why_kind=""   # shared code or a build file: telemetry.py tells them apart by the files (run_all_kind)
      # only files the change touches: anything else (coverage it can't use) concerns every job
      if jq -r '.run_all[]' <<<"$sel" | grep -vxFf <(git diff --name-only --no-renames "$base" "$head") >/dev/null; then
        scoped_all=true
      else
        out run-all-files "$(oneline "$(jq -r '.run_all | join(" ")' <<<"$sel")")"
        jq -r '.tests | keys[]' <<<"$sel" > "$scoped"
        if big "$sel" || [ "$(wc -c < "$scoped")" -gt 900000 ]; then scoped_all=true; : > "$scoped"; fi
      fi
    elif big "$sel"; then  # little left to save: the project's own command is simpler, often faster
      all=true; why="$(picked "$sel") of $(jq .known_tests <<<"$sel") tests are affected"; why_kind=reach_threshold
    fi
    if $all; then : > "$list"; else jq -r '.tests | keys[]' <<<"$sel" > "$list"; fi
    if [ "$(wc -c < "$list")" -gt 900000 ]; then  # a job's outputs hold 1 MB in all
      all=true; why="the list of tests is too long to pass on"; why_kind=list_too_long; : > "$list"
    fi
    out run-all "$all"
    out tests "$(tr '\n' ' ' < "$list" | sed 's/ $//')"
    out tests-file "$list"
    if ! $all && [ -f "$plugin_dir/auryn_select.py" ]; then  # the plugin's lists: this run's final selection
      cp "$list" "$plugin_dir/auryn_tests.txt"
      "$RUNNER_TEMP/auryn-venv/bin/python" "$plugin_dir/auryn_select.py" --files "$list" > "$plugin_dir/auryn_test_files.txt"
      out pytest-plugin-dir "$plugin_dir"
      out test-files-file "$plugin_dir/auryn_test_files.txt"
    fi
    # each selected test's recorded time (every timed test on a whole-suite run), for a workflow that
    # splits the run across machines by time; {} from an Auryn without it (before 1.9.3)
    jq '.durations // {}' <<<"$sel" > "$durations"
    out durations-file "$durations"
    out scoped-run-all "$scoped_all"
    out scoped-tests-file "$scoped"
    # One line: the tests selected out of all the tests the coverage knows (the whole suite: all of them)
    total=$(jq '.known_tests // 0' <<<"$sel")
    if $all; then selected=$total; else selected=$(count_selected "$sel" "$list"); fi
    line="$selected/$total tests selected"
    if $all; then line="$line (whole suite: $why)"
    elif [ "$total" -gt 0 ]; then line="$line ($(( (total - selected) * 100 / total ))% not run)"; fi
    line=$(oneline "$line")   # $why holds the PR's file names: no newline may reach $GITHUB_OUTPUT
    out selected "$selected"
    out total "$total"
    out summary "$line"
    echo "::notice title=Auryn test impact::${line//%/%25}"
    why=$(oneline "$why")
    report
    # telemetry: the selection event, and the selection kept for the post-merge check (an artifact)
    telemetry_sel "$sel" --run-all "$all" \
      ${why_kind:+--reason-kind "$why_kind"} --selection-seconds "$(since "$sel_t0")" \
      --artifact-dir "$RUNNER_TEMP/auryn-tia-selection" --graph-commit "$base"
    if ! $all; then  # a selection: a coverage gate may read it as a drop
      gate=$(coverage_gate_note .)
      if [ -n "$gate" ]; then
        echo "::notice title=Auryn test impact: coverage gate::$gate"
        printf '\n> **Coverage gate.** %s\n' "$gate" >> "$GITHUB_STEP_SUMMARY"
      fi
    fi
    # The graph isn't kept: the PR's next run starts again from the default branch's newest graph,
    # with any coverage recorded there since (a delta sync to the PR's commit takes seconds).
    ;;
  *)
    echo "Event $EVENT is not handled."
    ;;
esac

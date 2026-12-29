#!/usr/bin/env bash
# The scenarios, one function each (s_<name>). Each drives the scratch repository through one GitHub
# situation and checks the expected outcome on four axes:
#   selection (no missed test, fail-closed), graph/cache integrity, the PR comment / summary, and
#   telemetry (what the run printed as sent).
# A check marked "(expected after fix)" documents a known bug: it fails on releases that have it.
# Each scenario starts from main as setup.sh left it, or as the previous scenario left it; they
# restore what they break.

selection_has_pr() { telemetry_events "$1" | jq -e --argjson n "$2" 'select(.event == "auryn.tia.selection") | select(.pr_number == $n)' >/dev/null; }
no_zero_tests_event() { ! telemetry_events "$1" | jq -e 'select(.event == "auryn.tia.tests" and .tests_run == 0)' >/dev/null; }
not_whole_suite() { ! grep -q 'whole suite' <<<"$(summary_line "$1")"; }
no_cache_on_ref() { ! api "repos/$E2E_REPO/actions/caches?per_page=100" --jq '.actions_caches[].ref' | grep -qx "$1"; }

# A pull request: opened, then synchronized.
s_pr_open_sync() {
  branch_from e2e-open
  sed -i.bak 's/upper() + "!"/upper() + "!!"/' "$CLONE/calc/strs.py"; rm -f "$CLONE/calc/strs.py.bak"
  sed -i.bak 's/"HI!"/"HI!!"/' "$CLONE/tests/test_strs.py"; rm -f "$CLONE/tests/test_strs.py.bak"
  local sha n id
  sha=$(commit_push e2e-open "change shout")
  n=$(open_pr e2e-open main "PR open and sync")
  id=$(wait_run "$sha" pull_request)
  note_run "$id"
  check "opened: the run succeeds" test "$(conclusion "$id")" = success
  check "opened: 1 test selected (test_shout)" grep -q '^1/[0-9]* tests selected' <<<"$(summary_line "$id")"
  check "opened: the comment shows the same count" grep -q '1 / [0-9]* tests selected' <<<"$(pr_comment "$n")"
  check "opened: pytest ran 1 test" log_has "$id" "1 passed"
  check "opened: telemetry sent a selection with the PR number" selection_has_pr "$id" "$n"
  sed -i.bak 's/return a - b/return a - b + 0/' "$CLONE/calc/ops.py"; rm -f "$CLONE/calc/ops.py.bak"
  sha=$(commit_push e2e-open "change sub too")
  id=$(wait_run "$sha" pull_request)
  note_run "$id"
  check "synchronize: 2 tests selected" grep -q '^2/[0-9]* tests selected' <<<"$(summary_line "$id")"
  check "synchronize: the comment is updated in place (one comment)" \
    test "$(api "repos/$E2E_REPO/issues/$n/comments" --jq '[.[] | select(.body | contains("<!-- auryn-test-impact -->"))] | length')" = 1
  check "synchronize: the comment links this run" grep -q "runs/$id" <<<"$(pr_comment "$n")"
  gh pr close "$n" -R "$E2E_REPO" >/dev/null
}

# A recording on main sees a failing test; a pull request that doesn't touch it selects it.
s_failing_recording() {
  branch_from main main
  sed -i.bak 's/lower() + "..."/lower() + ".."/' "$CLONE/calc/strs.py"; rm -f "$CLONE/calc/strs.py.bak"
  local bad sha n id before
  bad=$(commit_push main "break whisper on main")
  id=$(wait_run "$bad" push)
  note_run "$id"
  check "the push run fails (its full suite)" test "$(conclusion "$id")" = failure
  check "the recording names the failing test" log_has "$id" "failed: tests/test_strs.py::test_whisper"
  check "the graph is saved anyway, at the pushed commit" test "$(newest_graph_sha)" = "$bad"
  branch_from e2e-afterfail
  sed -i.bak 's/return a \* b/return b * a/' "$CLONE/calc/ops.py"; rm -f "$CLONE/calc/ops.py.bak"
  sha=$(commit_push e2e-afterfail "change mul only")
  n=$(open_pr e2e-afterfail main "after a failing recording")
  id=$(wait_run "$sha" pull_request)
  note_run "$id"
  check "the PR selects the test that failed last run" log_has "$id" '"failed last run"'
  gh pr close "$n" -R "$E2E_REPO" >/dev/null
  branch_from main main
  git_ revert --no-edit HEAD >/dev/null
  sha=$(git_ rev-parse HEAD); git_ push -q origin HEAD:main 2>/dev/null
  id=$(wait_run "$sha" push)
  note_run "$id"
  check "the revert's push succeeds" test "$(conclusion "$id")" = success
}

# Three merges in a few seconds: the concurrency group runs the first, drops the middle one's run,
# runs the last; the last one's recording catches up with the dropped one.
s_quick_merges() {
  local i shas=() ns=() n id last mods=(ops geo strs)
  for i in 1 2 3; do   # one module each: the three merge without conflicts
    local m=${mods[$((i - 1))]}
    branch_from "e2e-merge-$i"
    printf '\n\ndef f%s(x):\n    return x + %s\n' "$i" "$i" >> "$CLONE/calc/$m.py"
    printf '\n\ndef test_f%s():\n    from calc.%s import f%s\n    assert f%s(0) == %s\n' "$i" "$m" "$i" "$i" "$i" >> "$CLONE/tests/test_$m.py"
    commit_push "e2e-merge-$i" "add f$i" >/dev/null
    n=$(open_pr "e2e-merge-$i" main "merge $i") || { bad "couldn't open merge PR $i"; return 1; }
    ns+=("$n")
  done
  sleep 60   # let each PR's run start; their results don't matter here
  gh pr merge "${ns[0]}" -R "$E2E_REPO" --squash; sleep 5
  gh pr merge "${ns[1]}" -R "$E2E_REPO" --merge; sleep 5
  # the third needs a rebase onto the new main: GitHub's rebase merge does it
  gh pr merge "${ns[2]}" -R "$E2E_REPO" --rebase
  git_ fetch -q origin; last=$(git_ rev-parse origin/main)
  id=$(wait_run "$last" push)
  note_run "$id"
  check "the last merge's push run succeeds" test "$(conclusion "$id")" = success
  check "the last push re-records the tests of every merge since the graph (3 new tests at most)" \
    log_has "$id" "tests listed, [1-3] ran"
  check "the newest graph entry is the last merge's commit" test "$(newest_graph_sha)" = "$last"
  check "one graph entry is left on main" test "$(graph_entries | grep -c . || true)" = 1
}

# A cancel-in-progress (a new push to the PR) and a manual cancel: no tests event with 0 tests run.
s_cancelled_pr() {
  gh variable set TIA_SLOW -R "$E2E_REPO" --body 150
  branch_from e2e-cancel
  sed -i.bak 's/return secs$/return secs + 0/' "$CLONE/calc/slow.py"; rm -f "$CLONE/calc/slow.py.bak"
  local sha1 sha2 n id1 id2
  sha1=$(commit_push e2e-cancel "slow change")
  n=$(open_pr e2e-cancel main "cancel in progress")
  id1=$(started_run "$sha1" pull_request)
  # started_run waited ~50 s: the run is in its test step (test_wait sleeps 150 s)
  echo "# again" >> "$CLONE/calc/slow.py"
  sha2=$(commit_push e2e-cancel "second push")
  WAIT_MAX=1200 wait_run "$sha1" pull_request >/dev/null
  check "the first run was cancelled by the second push" test "$(conclusion "$id1")" = cancelled
  check "the cancelled run sent no tests event claiming 0 tests run (expected after fix)" no_zero_tests_event "$id1"
  id2=$(wait_run "$sha2" pull_request)
  note_run "$id2"
  check "the second run succeeds" test "$(conclusion "$id2")" = success
  gh variable set TIA_SLOW -R "$E2E_REPO" --body 0
  gh pr close "$n" -R "$E2E_REPO" >/dev/null
}

# A full recording cancelled mid-way, and one that hits the job timeout: the graph entry is unchanged.
s_cancelled_recording() {
  local before id
  before=$(graph_entries | head -1 | cut -f1)
  gh variable set TIA_SLOW -R "$E2E_REPO" --body 200
  gh workflow run tests.yml -R "$E2E_REPO" --ref main
  id=$(started_run "$(git_ ls-remote origin main | cut -f1)" workflow_dispatch 70)   # into the recording (test_wait sleeps 200 s)
  gh run cancel "$id" -R "$E2E_REPO" >/dev/null
  WAIT_MAX=900 wait_run "$(git_ ls-remote origin main | cut -f1)" workflow_dispatch >/dev/null || true
  check "cancelled: the run is cancelled" test "$(conclusion "$id")" = cancelled
  check "cancelled: the graph entry is unchanged" test "$(graph_entries | head -1 | cut -f1)" = "$before"
  gh variable set TIA_SLOW -R "$E2E_REPO" --body 0
}

# Re-running an older push run after a newer push saved must not move main's graph backward.
s_rerun_older_push() {
  local old new idold idnew
  branch_from main main
  echo "# a" >> "$CLONE/calc/geo.py"; old=$(commit_push main "push old")
  idold=$(wait_run "$old" push)
  note_run "$idold"
  echo "# b" >> "$CLONE/calc/geo.py"; new=$(commit_push main "push new")
  idnew=$(wait_run "$new" push)
  note_run "$idnew"
  check "the newer push saved its graph" test "$(newest_graph_sha)" = "$new"
  gh run rerun "$idold" -R "$E2E_REPO"
  wait_run "$old" push 2 >/dev/null; note_run "$idold" 2
  check "after re-running the older push run, main's newest graph is still the newer commit (expected after fix)" \
    test "$(newest_graph_sha)" = "$new"
  # heal for the next scenario: a push saves a graph at main's tip
  echo "# c" >> "$CLONE/calc/geo.py"; new=$(commit_push main "push heal"); wait_run "$new" push >/dev/null
}

# A cache entry that can't be loaded (a corrupt or incompatible store.db) must not stop main's
# recordings for good.
s_corrupt_entry() {
  local sha id n
  gh workflow run inject.yml -R "$E2E_REPO" --ref main -f key="auryn-graph-3-$E2E_REPO-python-b-zzz-e2e-corrupt" -f content=junk
  sleep "$POLL"
  branch_from main main
  echo "# corrupt 1" >> "$CLONE/calc/ops.py"; sha=$(commit_push main "push with a corrupt newest entry")
  id=$(wait_run "$sha" push)
  note_run "$id"
  check "the push run still runs every test and succeeds" test "$(conclusion "$id")" = success
  check "the push saves a fresh graph despite the corrupt entry (expected after fix)" test "$(newest_graph_sha)" = "$sha"
  branch_from e2e-corrupt
  sed -i.bak 's/return a - b/return a - (b)/' "$CLONE/calc/ops.py"; rm -f "$CLONE/calc/ops.py.bak"
  sha=$(commit_push e2e-corrupt "PR after the corrupt entry")
  n=$(open_pr e2e-corrupt main "after a corrupt entry")
  id=$(wait_run "$sha" pull_request)
  note_run "$id"
  check "the PR selects (not the whole suite) once main recovered (expected after fix)" not_whole_suite "$id"
  gh pr close "$n" -R "$E2E_REPO" >/dev/null
  # clean up: drop the planted entry, then a push records at the tip
  for c in $(api "repos/$E2E_REPO/actions/caches?per_page=100" --jq '.actions_caches[] | select(.key | contains("zzz-e2e-corrupt")) | .id'); do
    api -X DELETE "repos/$E2E_REPO/actions/caches/$c" >/dev/null
  done
}

# Eviction: every graph entry deleted. A PR runs the whole suite; the next push records again.
s_eviction() {
  local id sha n
  for c in $(api "repos/$E2E_REPO/actions/caches?per_page=100" --jq '.actions_caches[] | select(.key | startswith("auryn-graph-")) | .id'); do
    api -X DELETE "repos/$E2E_REPO/actions/caches/$c" >/dev/null
  done
  branch_from e2e-evicted
  sed -i.bak 's/return mul(x, x)/return mul(x, x) * 1/' "$CLONE/calc/geo.py"; rm -f "$CLONE/calc/geo.py.bak"
  sha=$(commit_push e2e-evicted "PR after eviction")
  n=$(open_pr e2e-evicted main "after eviction")
  id=$(wait_run "$sha" pull_request)
  note_run "$id"
  check "evicted: the PR runs the whole suite" grep -q 'whole suite' <<<"$(summary_line "$id")"
  check "evicted: the run succeeds" test "$(conclusion "$id")" = success
  gh pr close "$n" -R "$E2E_REPO" >/dev/null
  branch_from main main
  echo "# after eviction" >> "$CLONE/calc/geo.py"; sha=$(commit_push main "push after eviction")
  id=$(wait_run "$sha" push)
  note_run "$id"
  check "evicted: the next push records every test (a new graph)" log_has "$id" "a new graph"
  check "evicted: and saves it" test "$(newest_graph_sha)" = "$sha"
}

# A manual run on another branch: nothing recorded, every test runs.
s_dispatch_other_branch() {
  local sha id
  branch_from e2e-side
  sha=$(commit_push e2e-side "side branch")
  gh workflow run tests.yml -R "$E2E_REPO" --ref "$(br e2e-side)"
  id=$(wait_run "$sha" workflow_dispatch)
  note_run "$id"
  check "other branch: nothing to do" log_has "$id" "Not the default branch"
  check "other branch: every test ran" log_has "$id" "[0-9]+ passed"
  check "other branch: no graph saved for it" no_cache_on_ref "refs/heads/$(br e2e-side)"
}

# pull_request_target (setup.sh --prt, a private repository): a closing PR must not delete main's graph.
s_prt_close() {
  local sha n before id
  before=$(graph_entries | grep -c . || true)
  branch_from e2e-prt
  echo "# prt" >> "$CLONE/calc/strs.py"; sha=$(commit_push e2e-prt "prt")
  n=$(open_pr e2e-prt main "pull_request_target close")
  sleep "$POLL"
  gh pr close "$n" -R "$E2E_REPO" >/dev/null
  sleep "$POLL"; sleep "$POLL"
  check "main's graph entries survive a pull_request_target close (expected after fix: v1.16.1)" \
    test "$(graph_entries | grep -c . || true)" -ge "$before"
}

#!/usr/bin/env bash
# A push's recording that fails (scripts/run.sh collect()): the step fails, as before, and also says so
# where a green job still shows it -- an error annotation and the step summary, each naming the fix
# for the cause Auryn gave (no runner found, most tests failing, a runner listing nothing). A recording
# that works writes no such error. run.sh itself, with a fake auryn and FalkorDB; no network.
set -u
here=$(cd "$(dirname "$0")" && pwd); work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
fails=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1 (got $2, want $3)"; fails=$((fails+1)); fi; }
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t GIT_CONFIG_GLOBAL=/dev/null
commit() { echo "$1" > "$1"; git add "$1"; git commit -qm "$1"; git rev-parse HEAD; }

e2e=$work/e2e; mkdir -p "$e2e/bin" "$e2e/tmp/auryn-venv/bin"
printf '#!/bin/sh\ncat >/dev/null\n' > "$e2e/tmp/auryn-venv/bin/python"   # keep()'s SAVE
# The fake auryn: `coverage collect` prints $FAIL_ERR to stderr (in red, as Auryn's error lines are)
# and exits 1 when it is set; store.db is "at <commit>" (a graph synced to it)
cat > "$e2e/bin/auryn" <<'STUB'
#!/usr/bin/env bash
db="$AURYN_HOME/store.db"
case "$1" in
  list) exit 0 ;;
  graph) [ "$2" = info ] && [ -f "$db" ] && grep -q '^at ' "$db" || exit 1
         printf '{"projects": [{"name": "repo", "commit": "%s"}]}\n' "$(cut -d' ' -f2 "$db")" ;;
  ingest) echo "at $(git rev-parse HEAD)" > "$db" ;;
  tests-for) printf '{"tests": {"t.py::test_a": ["new test"]}, "run_all": [], "known_tests": 3, "diffed_from": "%s"}\n' "$4" ;;
  coverage)
    case " $* " in *" --help "*) echo "--save DIR  --merge DIR"; exit 0 ;; esac
    echo "pytest: listing tests" >&2
    if [ -n "${FAIL_ERR:-}" ]; then
      printf '\033[31merror: %s\033[0m\n' "$FAIL_ERR" >&2
      echo "Error: coverage not ingested: fix the errors above (wrong coverage is worse than none)" >&2
      exit 1
    fi
    echo "fake auryn: recorded" ;;
esac
exit 0
STUB
chmod +x "$e2e/bin/auryn" "$e2e/tmp/auryn-venv/bin/python"
run_e2e() {  # $1 = the restored store.db's content ("" = none); prints the exit code, the outputs, the summary, the log
  rm -rf "$e2e/tmp/auryn-home" "$e2e/graph"; mkdir -p "$e2e/graph"; : > "$e2e/out"; : > "$e2e/sum"
  [ -z "$1" ] || echo "$1" > "$e2e/graph/store.db"
  (cd "$work/repo" && PATH="$e2e/bin:$PATH" RUNNER_TEMP="$e2e/tmp" GRAPH_DIR="$e2e/graph" \
    GITHUB_OUTPUT="$e2e/out" GITHUB_STEP_SUMMARY="$e2e/sum" FDB_HOST= GRAPH=o/repo EVENT=push EVENT_ACTION= \
    GITHUB_REF=refs/heads/main DEFAULT_BRANCH=main GITHUB_REPOSITORY=o/repo GITHUB_SHA=$(git rev-parse HEAD) \
    TOKEN=x GITHUB_API_URL=http://127.0.0.1:9 RUN_ALL_ABOVE=90 PR= TTL=7d RUNNERS= JOBS= COMMENT=false \
    BASE_SHA= PR_HEAD_SHA= GITHUB_RUN_ID=1 GITHUB_RUN_ATTEMPT=1 GITHUB_SERVER_URL=https://github.com \
    SHARD_DIR="$e2e/shard" SHARDS_DIR="$e2e/shards" \
    "$here/../scripts/run.sh" >"$e2e/log" 2>&1); echo "exit $?"
  cat "$e2e/out" "$e2e/sum"
}
annotation() { grep -c '^::error title=Auryn test impact: the recording failed::' "$e2e/log"; }

git init -q -b main "$work/repo"; cd "$work/repo" || exit 1
first=$(commit one); commit two >/dev/null
git init -q --bare "$work/origin.git"; git push -q "$work/origin.git" main; git remote add origin "$work/origin.git"

got=$(run_e2e "")
check "a first recording that works: the run succeeds" "$(head -1 <<<"$got")" "exit 0"
check "  ... saves the graph" "$(grep -c '^save=true' <<<"$got")" 1
check "  ... and writes no recording error" "$(annotation)" 0

got=$(FAIL_ERR="no test runner found in /repo: add .auryn/tests.toml (see \`auryn coverage collect --help\`)" run_e2e "")
check "no test runner found: the step still fails" "$(head -1 <<<"$got")" "exit 1"
check "  ... saves nothing" "$(grep -c '^save=' <<<"$got")" 0
check "  ... an error annotation" "$(annotation)" 1
check "  ... naming the cause" "$(grep '^::error' "$e2e/log" | grep -c 'No coverage recorded: no test runner found')" 1
check "  ... and the fix: .auryn/tests.toml" "$(grep '^::error' "$e2e/log" | grep -c 'name yours in .auryn/tests.toml')" 1
check "  ... no graph yet: pull requests run every test" "$(grep '^::error' "$e2e/log" | grep -c 'every pull request runs the whole suite')" 1
check "  ... the summary says it failed" "$(grep -c 'The recording failed: no coverage was recorded' <<<"$got")" 1
check "  ... with the fix" "$(grep -c '^- \*\*Fix:\*\* Auryn found no test runner' <<<"$got")" 1
check "  ... and that a green job hides it" "$(grep -c 'continue-on-error: true' <<<"$got")" 1
check "  ... Auryn's own messages still reach the log" "$(grep -c '^pytest: listing tests' "$e2e/log")" 1
check "  ... the annotation is one line" "$(grep -c 'the recording failed' "$e2e/log")" 1

got=$(FAIL_ERR="jest: 178 of 178 tests failed -- is this the environment the tests run in?" run_e2e "")
check "most tests failed: the step fails" "$(head -1 <<<"$got")" "exit 1"
check "  ... the cause, colours stripped" "$(grep '^::error' "$e2e/log" | grep -c 'No coverage recorded: jest: 178 of 178 tests failed -- is this')" 1
check "  ... the fix: the same command in .auryn/tests.toml" "$(grep '^::error' "$e2e/log" | grep -c 'command = "npx jest --config')" 1
check "  ... in the summary too" "$(grep -c 'give the same command in .auryn/tests.toml' <<<"$got")" 1

got=$(FAIL_ERR="integration: the runner lists no tests" run_e2e "at $first")
check "an incremental recording whose runner lists nothing: the step fails" "$(head -1 <<<"$got")" "exit 1"
check "  ... the fix: the runner's root or command" "$(grep '^::error' "$e2e/log" | grep -c 'the runner listed no tests')" 1
check "  ... the summary claims no re-recording" "$(grep -c 'Re-recorded the coverage' <<<"$got")" 0
check "  ... the graph stays where it was" "$(grep '^::error' "$e2e/log" | grep -c "main's graph stays at ${first:0:12}")" 1

got=$(run_e2e "at $first")
check "an incremental recording that works: re-recorded, in the summary" "$(grep -c 'Re-recorded the coverage of 1 tests this push changed, of 3' <<<"$got")" 1
check "  ... no recording error" "$(annotation)" 0

got=$(FAIL_ERR="pytest0: pytest --collect-only exited with code 4:" run_e2e "")
check "an error ending in a colon: one full stop" "$(grep '^::error' "$e2e/log" | grep -c 'exited with code 4\. Fix: see the Auryn step.s log above the error\. Until then')" 1

got=$(FAIL_ERR="something else: 50% off" run_e2e "")
check "another error: the step fails" "$(head -1 <<<"$got")" "exit 1"
check "  ... points at the log" "$(grep '^::error' "$e2e/log" | grep -c "see the Auryn step's log")" 1
check "  ... no doubled punctuation" "$(grep '^::error' "$e2e/log" | grep -c '\.\.')" 0
check "  ... a % in it is escaped" "$(grep '^::error' "$e2e/log" | grep -c '50%25 off')" 1
# shards: a shard job's recording, and the merge job's ingest of them, report a failure the same way
got=$(SHARD=a FAIL_ERR="pytest: 9 of 10 tests failed -- is this the environment the tests run in?" run_e2e "")
check "a shard whose recording fails: the step fails" "$(head -1 <<<"$got")" "exit 1"
check "  ... the annotation, with the fix" "$(grep '^::error' "$e2e/log" | grep -c 'Fix: most tests failed under the recording')" 1
check "  ... no shard saved for the merge" "$(grep -c '^shard-saved=' <<<"$got")" 0
check "  ... the summary claims no recording" "$(grep -c 'Recorded the coverage of every test of this shard' <<<"$got")" 0
got=$(SHARD=a run_e2e "")
check "a shard whose recording works: saved for the merge" "$(grep -c '^shard-saved=true' <<<"$got")" 1
check "  ... no recording error" "$(annotation)" 0
rm -rf "$e2e/shards"; mkdir -p "$e2e/shards"; cp -R "$e2e/shard" "$e2e/shards/auryn-shard-a"
got=$(MERGE=true SHARDS=a FAIL_ERR="the shard a's recording can't be read" run_e2e "")
check "a merge whose ingest fails: the step fails" "$(head -1 <<<"$got")" "exit 1"
check "  ... the annotation, pointing at the log" "$(grep '^::error' "$e2e/log" | grep -c "No coverage recorded: the shard a's recording can't be read. Fix: see the Auryn step's log")" 1
check "  ... saves nothing" "$(grep -c '^save=' <<<"$got")" 0
check "  ... the summary claims no merge" "$(grep -c 'Recorded the coverage of every test, in' <<<"$got")" 0
got=$(MERGE=true SHARDS=a run_e2e "")
check "a merge that works: saves the graph" "$(grep -c '^save=true' <<<"$got")" 1
check "  ... no recording error" "$(annotation)" 0
exit $fails

#!/usr/bin/env bash
# shellcheck disable=SC2034  # the variables the functions under test read
# Two ways the default branch's graph could go wrong for good, in scripts/run.sh:
#   load_cached(): a cached graph the embedded FalkorDB can't load (an RDB a newer FalkorDB wrote, a
#     truncated save) is set aside, so a push records a new graph and a pull request runs every test,
#     instead of failing every run on the same entry; told from a FalkorDB that doesn't start at all.
#   behind_graph(): a push run whose commit is older than the graph's (a re-run of an older push after
#     a newer one saved) records nothing, so the graph never moves back.
# A fake `auryn` and GitHub compare API; no network.
set -u
here=$(cd "$(dirname "$0")" && pwd); work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
for f in load_cached behind_graph at_tip decide; do
  eval "$(awk -v f="$f() {" 'index($0, f) == 1 {on=1} on {print} on && $0 == "}" {exit}' "$here/../scripts/run.sh")"
  type "$f" >/dev/null 2>&1 || { echo "FAIL: $f() not found in run.sh"; exit 1; }
done
fails=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1 (got $2, want $3)"; fails=$((fails+1)); fi; }

# -- load_cached ------------------------------------------------------------------------------
# the fake auryn: `list` starts the embedded FalkorDB, which fails on a store.db holding "junk", and
# on any store.db (or none) when $BROKEN is set (a FalkorDB that can't start at all)
auryn() {
  case "$1" in
    list) [ -z "${BROKEN:-}" ] || return 1
          [ -f "$AURYN_HOME/store.db" ] && grep -q junk "$AURYN_HOME/store.db" && return 1; return 0 ;;
    stop) return 0 ;;
  esac
}
load() {  # $1 = the restored store.db's content ("" = none); prints unloadable, then the exit code
  rm -rf "$work/home" "$work/tmp"; mkdir -p "$work/home" "$work/tmp"
  [ -z "$1" ] || echo "$1" > "$work/home/store.db"
  (AURYN_HOME="$work/home" RUNNER_TEMP="$work/tmp" EVENT=${EVENT:-push}; unloadable=false
   load_cached >/dev/null 2>&1; echo "$unloadable") ; echo "exit $?"
}
check "a graph that loads: used" "$(load good | paste -sd' ' -)" "false exit 0"
check "  ... still there" "$(cat "$work/home/store.db")" good
check "no cached graph: nothing to check" "$(load "" | paste -sd' ' -)" "false exit 0"
check "a graph that can't be loaded: set aside, the run goes on" "$(load junk | paste -sd' ' -)" "true exit 0"
check "  ... not the database any more (a push records a new one)" "$([ -e "$work/home/store.db" ] && echo there || echo gone)" gone
check "  ... kept beside it" "$(cat "$work/tmp/auryn-unloadable.db")" junk
check "a FalkorDB that doesn't start even without it: the step fails" "$(BROKEN=1 load junk | tail -1)" "exit 1"

# decide(): a push after an unloadable graph records every test, and says why
fetch() { git cat-file -e "$1^{commit}" 2>/dev/null; }
reason() { (EVENT=push; unloadable=$1; decide g ""; echo "$why"); }
check "decide: an unloadable graph, the reason given" "$(reason true)" "the cached graph couldn't be loaded"
check "decide: no graph at all" "$(reason false)" "a new graph"

# -- behind_graph -----------------------------------------------------------------------------
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t GIT_CONFIG_GLOBAL=/dev/null
commit() { echo "$1" > "$1"; git add "$1"; git commit -qm "$1"; git rev-parse HEAD; }
TOKEN=t GITHUB_API_URL=https://api.example GITHUB_REPOSITORY=o/r DEFAULT_BRANCH=main
curl() { echo "${*: -1}" > "$work/asked"; [ "$API" = fail ] && return 22; printf '{"status": "%s"}' "$API"; }
behind() {  # $1 = the graph's commit, checked out at $2: "behind" (records nothing) or "records"
  rm -f "$work/asked"; git checkout -q --detach "$2"
  if behind_graph "$1" 2>/dev/null; then echo behind; else echo records; fi
}
git init -q -b main "$work/repo"; cd "$work/repo" || exit 1
git config uploadpack.allowAnySHA1InWant true
old=$(commit old); new=$(commit new); git checkout -q main
git init -q --bare "$work/origin.git"; git push -q "$work/origin.git" main; git remote add origin "$work/origin.git"
API=fail
check "with the history: the graph's commit before HEAD (a push): records" "$(behind "$old" "$new")" records
check "with the history: HEAD before the graph's commit (an older push re-run): records nothing" "$(behind "$new" "$old")" behind
check "  ... no API call" "$(cat "$work/asked" 2>/dev/null || echo none)" none
check "the graph at HEAD (a re-run of the newest push): records" "$(behind "$new" "$new")" records
check "no graph: records" "$(behind "" "$new")" records
# a depth-1 checkout: no history, the API answers
git init -q "$work/shallow"; cd "$work/shallow" || exit 1
for c in "$old" "$new"; do git fetch -q --depth=1 "file://$work/repo" "$c"; done
git remote add origin "$work/origin.git"
API=behind; check "depth-1, the API: HEAD behind the graph's commit: records nothing" "$(behind "$new" "$old")" behind
check "  ... asked compare/graph...HEAD" "$(cat "$work/asked")" "https://api.example/repos/o/r/compare/$new...$old"
API=ahead;    check "depth-1, the API: ahead: records" "$(behind "$old" "$new")" records
API=diverged; check "depth-1, the API: diverged, HEAD is the tip (a force-push): records" "$(behind "$old" "$new")" records
API=diverged; check "depth-1, the API: diverged, HEAD isn't the tip (a replaced history re-run): records nothing" "$(behind "$new" "$old")" behind
gone=0123456789012345678901234567890123456789
API=ahead;    check "the graph's commit can't be fetched, the API: ahead: records" "$(behind "$gone" "$new")" records
API=behind;   check "the graph's commit can't be fetched, the API: behind: records nothing" "$(behind "$gone" "$old")" behind
API=fail;     check "the graph's commit can't be fetched, the API fails, HEAD isn't the tip: records nothing" "$(behind "$gone" "$old")" behind
API=fail;     check "the graph's commit can't be fetched, the API fails, HEAD is the tip: records" "$(behind "$gone" "$new")" records
API=fail;     check "depth-1, the API fails, HEAD is the branch's tip: records" "$(behind "$old" "$new")" records
API=fail;     check "depth-1, the API fails, HEAD isn't the tip: records nothing" "$(behind "$new" "$old")" behind
# the push path's guard for a graph that couldn't be loaded (its commit unknown): only the tip records
guard=$(awk '/^    if \{ \$unloadable && ! at_tip; \} \|\| behind_graph/ {print "found"}' "$here/../scripts/run.sh")
check "the push path guards an unloadable graph with the tip" "$guard" found
API=fail; unloadable=true
git checkout -q --detach "$old"; check "an unloadable graph, HEAD isn't the tip: records nothing" "$(at_tip && echo records || echo skip)" skip
git checkout -q --detach "$new"; check "an unloadable graph, HEAD is the tip: records" "$(at_tip && echo records || echo skip)" records
# -- end to end: run.sh itself, with a fake auryn and FalkorDB ----------------------------------
# (catches what the functions alone can't: a push or pull request run that dies on its way)
e2e=$work/e2e; mkdir -p "$e2e/bin" "$e2e/tmp/auryn-venv/bin"
printf '#!/bin/sh\ncat >/dev/null\n' > "$e2e/tmp/auryn-venv/bin/python"   # keep()'s SAVE
cat > "$e2e/bin/auryn" <<'STUB'
#!/usr/bin/env bash
# store.db: "junk" (can't be loaded) or "at <commit>" (a graph synced to it)
db="$AURYN_HOME/store.db"
case "$1" in
  list) [ -f "$db" ] && grep -q junk "$db" && exit 1; exit 0 ;;
  graph) [ "$2" = info ] && [ -f "$db" ] && grep -q '^at ' "$db" || exit 1
         printf '{"projects": [{"name": "repo", "commit": "%s"}]}\n' "$(cut -d' ' -f2 "$db")" ;;
  ingest) echo "at $(git rev-parse HEAD)" > "$db" ;;
  coverage) echo "fake auryn: recorded" ;;
esac
exit 0
STUB
chmod +x "$e2e/bin/auryn" "$e2e/tmp/auryn-venv/bin/python"
run_e2e() {  # $1 = event, $2 = the restored store.db's content; prints the outputs and the summary
  rm -rf "$e2e/tmp/auryn-home" "$e2e/graph"; mkdir -p "$e2e/graph"; : > "$e2e/out"; : > "$e2e/sum"
  echo "$2" > "$e2e/graph/store.db"
  (cd "$work/e2e-repo" && PATH="$e2e/bin:$PATH" RUNNER_TEMP="$e2e/tmp" GRAPH_DIR="$e2e/graph" \
    GITHUB_OUTPUT="$e2e/out" GITHUB_STEP_SUMMARY="$e2e/sum" FDB_HOST= GRAPH=o/repo EVENT=$1 EVENT_ACTION= \
    GITHUB_REF=refs/heads/main DEFAULT_BRANCH=main GITHUB_REPOSITORY=o/repo GITHUB_SHA=$(git rev-parse HEAD) \
    TOKEN=x GITHUB_API_URL=http://127.0.0.1:9 RUN_ALL_ABOVE=90 PR=7 TTL=7d RUNNERS= JOBS= COMMENT=false \
    BASE_SHA= PR_HEAD_SHA= GITHUB_RUN_ID=1 GITHUB_RUN_ATTEMPT=1 GITHUB_SERVER_URL=https://github.com \
    "$here/../scripts/run.sh" >"$e2e/log" 2>&1); echo "exit $?"
  cat "$e2e/out" "$e2e/sum"
}
git init -q -b main "$work/e2e-repo"; cd "$work/e2e-repo" || exit 1
e_old=$(commit one); e_new=$(commit two)
git init -q --bare "$work/e2e-origin.git"; git push -q "$work/e2e-origin.git" main; git remote add origin "$work/e2e-origin.git"
got=$(run_e2e push junk)
check "e2e push, a graph that can't be loaded: the run succeeds" "$(head -1 <<<"$got")" "exit 0"
check "  ... records every test, saying why" "$(grep -c "Recorded the coverage of every test: the cached graph couldn't be loaded" <<<"$got")" 1
check "  ... and saves the new graph" "$(grep -c '^save=true' <<<"$got")" 1
got=$(run_e2e pull_request junk)
check "e2e pull request, a graph that can't be loaded: the whole suite" "$(grep -c '^run-all=true' <<<"$got")" 1
check "  ... saying why" "$(grep -c "whole suite: the cached graph couldn't be loaded" <<<"$got")" 1
git checkout -q --detach "$e_old"
got=$(run_e2e push "at $e_new")
check "e2e re-run of an older push: the run succeeds" "$(head -1 <<<"$got")" "exit 0"
check "  ... saves nothing" "$(grep -c '^save=' <<<"$got")" 0
check "  ... and runs every test" "$(grep -c '^run-all=true' <<<"$got")" 1
git checkout -q main
got=$(run_e2e push "at $e_old")
check "e2e push after the graph's commit: records and saves" "$(grep -c '^save=true' <<<"$got")" 1
exit $fails

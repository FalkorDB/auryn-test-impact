#!/usr/bin/env bash
# shellcheck disable=SC2034  # the variables the functions under test read
# The commit a pull request's changes are counted from, in scripts/run.sh: merged_onto() (the commit
# GitHub merged it onto) and pr_base() (that one, or the default branch's graph's commit while the
# graph is behind it). A fake GitHub compare API (a `curl` function); no network.
set -u
here=$(cd "$(dirname "$0")" && pwd); work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
for f in merged_onto parents is_pr_merge pr_base own_changes_ok coverage_ancestor synced covered fetch_covered; do  # (the last three: run.sh calls them)
  eval "$(awk -v f="$f() {" 'index($0, f) == 1 {on=1} on {print} on && $0 == "}" {exit}' "$here/../scripts/run.sh")"
  type "$f" >/dev/null 2>&1 || { echo "FAIL: $f() not found in run.sh"; exit 1; }
done
fails=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1 (got $2, want $3)"; fails=$((fails+1)); fi; }
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t GIT_CONFIG_GLOBAL=/dev/null
commit() { echo "$1" > "$1"; git add "$1"; git commit -qm "$1"; git rev-parse HEAD; }
fetch() { git cat-file -e "$1^{commit}" 2>/dev/null; }   # what the clone has: no network here
# the compare API: $API = its answer's status ("fail": the call fails); the URL asked goes to $work/asked
TOKEN=t GITHUB_API_URL=https://api.example GITHUB_REPOSITORY=o/r DEFAULT_BRANCH=main
curl() { echo "${*: -1}" > "$work/asked"; [ "$API" = fail ] && return 22; printf '{"status": "%s"}' "$API"; }
base() { rm -f "$work/asked"; pr_base "$1" 2>/dev/null; }   # pr_base $1, quietly
asked() { cat "$work/asked" 2>/dev/null || echo none; }

git init -q -b main "$work/repo"; cd "$work/repo" || exit 1
git config uploadpack.allowAnySHA1InWant true
opened=$(commit base)                          # main when the pull request was opened
git checkout -qb pr; PR_HEAD_SHA=$(commit mine)
git checkout -q main; tip=$(commit theirs)     # another pull request merged since
later=$(commit later)                          # main after the merge below was made
git checkout -q --detach "$tip"; git merge -q --no-ff -m $'merge\n\nparent of all' pr; merge=$(git rev-parse HEAD)
side=$(git commit-tree -p "$opened" -m side "$opened^{tree}")   # on no branch: main was force-pushed

BASE_SHA=$tip;    check "main hasn't moved: the event's base" "$(merged_onto)" "$tip"
BASE_SHA=$opened; check "main moved on: the commit it was merged onto" "$(merged_onto)" "$tip"
check "  ... so only its own files" "$(git diff --name-only "$(merged_onto)" HEAD)" mine

# pr_base, with the history: git answers, the API isn't asked
API=fail
check "graph fresh (at merged_onto): the narrow diff" "$(base "$tip")" "$tip"
check "  ... no API call" "$(asked)" none
check "graph ahead (merged_onto is before it): the narrow diff" "$(base "$later")" "$tip"
check "  ... no API call" "$(asked)" none
API=ahead
check "graph behind (main moved on since its recording): the graph's commit" "$(base "$opened")" "$opened"
check "  ... asked compare/graph...merged_onto" "$(asked)" "https://api.example/repos/o/r/compare/$opened...$tip"
check "  ... so main's changes since count too" "$(git diff --name-only "$(base "$opened")" HEAD | tr '\n' ' ')" "mine theirs "
API=fail
check "graph behind, the API fails: the graph's commit" "$(base "$opened")" "$opened"
API=diverged
check "graph on no branch of merged_onto's: the graph's commit" "$(base "$side")" "$side"
check "graph's commit unknown: nothing (every test runs)" "$(base "")" ""
check "graph's commit not fetchable: nothing (every test runs)" "$(base 0123456789012345678901234567890123456789)" ""

# a depth-1 checkout: no parents, no history; the graph's commits fetched by id, one each
git init -q "$work/shallow"; cd "$work/shallow" || exit 1
for c in "$opened" "$tip" "$later" "$merge"; do git fetch -q --depth=1 "file://$work/repo" "$c"; done
git checkout -q "$merge"
check "a depth-1 checkout (no parents there)" "$(merged_onto)" "$tip"
API=fail;      check "depth-1, graph fresh: the narrow diff" "$(base "$tip")" "$tip"
check "  ... no API call" "$(asked)" none
API=behind;    check "depth-1, graph ahead (API: behind): the narrow diff" "$(base "$later")" "$tip"
API=ahead;     check "depth-1, graph behind (API: ahead): the graph's commit" "$(base "$opened")" "$opened"
API=fail;      check "depth-1, graph behind, the API fails: the graph's commit" "$(base "$opened")" "$opened"
API=nonsense;  check "depth-1, an unknown API answer: the graph's commit" "$(base "$opened")" "$opened"
API=behind;    check "depth-1, graph ahead but its commit not here: nothing (every test runs)" "$(base 0123456789012345678901234567890123456789)" ""

# Auryn's --own-changes: the commit it was merged onto, however far behind the graph is; no API call
own_changes=true
API=ahead
check "own changes, depth-1, graph behind: merged_onto" "$(base "$opened")" "$tip"
check "  ... no API call" "$(asked)" none
check "own changes, depth-1, graph ahead: merged_onto" "$(base "$later")" "$tip"
check "own changes, graph's commit unknown: nothing, never merged_onto" "$(base "")" ""
check "own changes, graph's commit not fetchable: nothing" "$(base 0123456789012345678901234567890123456789)" ""
own_changes=false

# own_changes_ok: --own-changes only with an Auryn that has it and a known coverage commit. Unknown,
# the graph behind: never merged_onto (the tests main gained since the graph's commit would be missed)
auryn() { echo "  --own-changes  ..."; }
own() { own_changes=false; ! own_changes_ok "$1" 2>/dev/null || own_changes=true; echo "$own_changes"; }
check "own_changes_ok: coverage commit known" "$(own "$opened")" true
check "own_changes_ok: coverage commit unknown" "$(own "")" false
own_changes=$(own "")   # as run.sh sets it
API=ahead; check "  ... unknown coverage commit, graph (synced) behind: the graph's commit" "$(base "$opened")" "$opened"
auryn() { echo "  --merge-base  ..."; }
check "own_changes_ok: an Auryn without --own-changes" "$(own "$opened")" false
unset -f auryn

# coverage_ancestor: --coverage-ancestor only with an Auryn that has it, and only when the graph's
# coverage commit is known to be the base or before it (git with the history, else the compare API)
auryn() { echo "  --own-changes  --coverage-ancestor  ..."; }
anc() { rm -f "$work/asked"; if coverage_ancestor "$1" "$2" 2>/dev/null; then echo yes; else echo no; fi; }
API=ahead;  check "coverage_ancestor, depth-1, the base after it (API: ahead)" "$(anc "$opened" "$tip")" yes
check "  ... asked compare/coverage...base" "$(asked)" "https://api.example/repos/o/r/compare/$opened...$tip"
API=behind; check "coverage_ancestor, depth-1, the coverage newer (API: behind)" "$(anc "$later" "$tip")" no
API=diverged; check "coverage_ancestor, depth-1, diverged" "$(anc "$side" "$tip")" no
API=fail;   check "coverage_ancestor, depth-1, the API fails" "$(anc "$opened" "$tip")" no
API=nonsense; check "coverage_ancestor, depth-1, an unknown answer" "$(anc "$opened" "$tip")" no
curl() { echo "${*: -1}" > "$work/asked"; printf '{"status": "ahead"}'; return 28; }
check "coverage_ancestor, depth-1, a call cut short after printing ahead" "$(anc "$opened" "$tip")" no
curl() { echo "${*: -1}" > "$work/asked"; [ "$API" = fail ] && return 22; printf '{"status": "%s"}' "$API"; }
API=fail;   check "coverage_ancestor, the same commit: no API needed" "$(anc "$tip" "$tip")$(asked)" yesnone
check "coverage_ancestor, coverage commit unknown" "$(anc "" "$tip")" no
auryn() { echo "  --own-changes  ..."; }
API=ahead;  check "coverage_ancestor, an Auryn without --coverage-ancestor" "$(anc "$opened" "$tip")$(asked)" nonone
auryn() { echo "  --own-changes  --coverage-ancestor  ..."; }
cd "$work/repo" || exit 1
API=fail;   check "coverage_ancestor, with the history: git says so, no API call" "$(anc "$opened" "$tip")$(asked)" yesnone
API=ahead; check "coverage_ancestor, with the history, the coverage newer: git's no is final, no API call" "$(anc "$later" "$tip")$(asked)" nonone
unset -f auryn

cd "$work/repo" || exit 1
own_changes=true
API=ahead; check "own changes, with the history, graph behind: merged_onto" "$(base "$opened")" "$tip"
check "  ... so only its own files" "$(git diff --name-only "$(base "$opened")" HEAD)" mine
own_changes=false
git checkout -q main; git merge -q --no-ff -m other "$(git commit-tree -p "$opened" -m x "$opened^{tree}")"
check "a merge of something else: the event's base" "$(merged_onto)" "$opened"
API=ahead; check "  ... pr_base too, the graph behind or not" "$(base "$side")$(asked)" "${opened}none"
git checkout -q --detach "$opened"; check "a commit without parents: the event's base" "$(merged_onto)" "$opened"
[ $fails = 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }

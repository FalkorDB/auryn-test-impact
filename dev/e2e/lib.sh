#!/usr/bin/env bash
# Helpers for the end-to-end scenarios: a scratch repository on GitHub, driven with `gh`.
# The GitHub API token is often shared: every wait polls at most once per $POLL seconds (180 by
# default) and backs off on 403/429. No search API.
set -euo pipefail

: "${E2E_REPO:?set E2E_REPO=owner/name (a scratch repository you own; it is reset)}"
POLL=${POLL:-180}
WORK=${WORK:-${TMPDIR:-/tmp}/auryn-e2e}
CLONE="$WORK/clone"
LOGS="$WORK/logs"
GIT_NAME=${GIT_NAME:-"$(git config user.name || echo e2e)"}
GIT_EMAIL=${GIT_EMAIL:-"$(git config user.email || echo e2e@example.com)"}
mkdir -p "$WORK" "$LOGS"

PASS=0 FAIL=0 RESULTS=()
say() { printf '%s %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
ok() { PASS=$((PASS + 1)); RESULTS+=("PASS  $SCENARIO: $*"); say "PASS $*"; }
bad() { FAIL=$((FAIL + 1)); RESULTS+=("FAIL  $SCENARIO: $*"); say "FAIL $*"; }
note_run() { say "run $1 (attempt ${2:-1}): action $(action_sha "$1" "${2:-1}")https://github.com/$E2E_REPO/actions/runs/$1"; }
check() {  # check "<what>" <command...>: PASS when the command succeeds
  local what=$1; shift
  if "$@"; then ok "$what"; else bad "$what"; fi
}

# gh api with back-off on rate limits (403/429): 1, 2, 4, 8 minutes
api() {
  local try out
  for try in 1 2 3 4 5; do
    if out=$(gh api "$@" 2>&1); then printf '%s\n' "$out"; return 0; fi
    case "$out" in
      *"rate limit"*|*"HTTP 403"*|*"HTTP 429"*) say "rate limited; backing off $((2 ** (try - 1))) min"; sleep $((60 * 2 ** (try - 1))) ;;
      *) printf '%s\n' "$out" >&2; return 1 ;;
    esac
  done
  return 1
}

# Branch names get this run's tag, so a run never reuses a branch (or a merged PR) of an earlier one
TAG=${TAG:-$(date +%m%d%H%M%S)}
br() { if [ "$1" = main ]; then echo main; else echo "$1-$TAG"; fi; }
git_() { git -C "$CLONE" -c user.name="$GIT_NAME" -c user.email="$GIT_EMAIL" "$@"; }
commit_push() {  # commit_push <branch> <message> [--force]: commit everything in the clone and push
  local b; b=$(br "$1"); local msg=$2 force=${3:-}
  git_ add -A
  git_ commit -qm "$msg" --allow-empty
  git_ push -q ${force:+-f} origin "HEAD:refs/heads/$b" 2>&1 | grep -v '^remote:' >&2 || true
  git_ rev-parse HEAD
}
branch_from() { git_ fetch -q origin; git_ checkout -q -B "$(br "$1")" "origin/$(br "${2:-main}")"; }
open_pr() {  # open_pr <branch> <base> <title> [gh flags]: prints the PR number
  local b base t=$3; b=$(br "$1"); base=$(br "$2"); shift 3
  local url; url=$(gh pr create -R "$E2E_REPO" -H "$b" -B "$base" -t "$t" -b "e2e: $t" "$@") || return 1
  [ -n "$url" ] || return 1
  echo "${url##*/}"
}

# The workflow run of `tests` for a commit (and event), waiting until it exists and is completed.
# Prints the run id. $1 = head sha, $2 = event (push, pull_request, workflow_dispatch), $3 = attempt
wait_run() {
  local sha=$1 ev=$2 attempt=${3:-1} row waited=0
  while :; do
    row=$(api "repos/$E2E_REPO/actions/runs?head_sha=$sha&event=$ev&per_page=20" \
      --jq '[.workflow_runs[] | select(.name == "tests")][0] | "\(.id) \(.status) \(.run_attempt)"' || echo "null x 0")
    set -- $row
    if [ "$1" != null ] && [ "$2" = completed ] && [ "$3" -ge "$attempt" ]; then echo "$1"; return 0; fi
    [ "$waited" -lt "${WAIT_MAX:-2400}" ] || { say "timed out waiting for the $ev run of $sha"; return 1; }
    sleep "$POLL"; waited=$((waited + POLL))
  done
}
# A run in flight (in_progress), for cancelling it: a fixed wait, then a few spaced looks (not a
# tight poll: the token is shared). Prints its id. $1 = head sha, $2 = event, $3 = first wait (s)
started_run() {
  local sha=$1 ev=$2 id try
  sleep "${3:-50}"
  for try in 1 2 3 4; do
    id=$(api "repos/$E2E_REPO/actions/runs?head_sha=$sha&event=$ev&per_page=20" \
      --jq '[.workflow_runs[] | select(.name == "tests" and .status == "in_progress")][0].id // empty' || true)
    [ -z "$id" ] || { echo "$id"; return 0; }
    sleep 60
  done
  return 1
}
conclusion() { api "repos/$E2E_REPO/actions/runs/$1" --jq .conclusion; }
run_log() {  # run_log <run id> [attempt]: the run's whole log, one file, cached under $LOGS
  local f="$LOGS/$1-${2:-1}.log"
  if [ ! -s "$f" ]; then
    gh api "repos/$E2E_REPO/actions/runs/$1/attempts/${2:-1}/logs" > "$f.zip"
    rm -rf "$f.d"; mkdir -p "$f.d"; unzip -qo "$f.zip" -d "$f.d"
    find "$f.d" -name '*.txt' -print0 | sort -z | xargs -0 cat > "$f"
  fi
  cat "$f"
}
log_has() { run_log "$1" "${3:-1}" | grep -Eq -- "$2"; }
summary_line() { run_log "$1" "${2:-1}" | grep -Eo '(##\[notice\]|::notice[^:]*::)[0-9a-z ]*/?[0-9]* ?tests selected.*' | head -1 | sed -E 's/^(##\[notice\]|::notice[^:]*::)//'; }
graph_entries() {  # the graph's cache entries on main: key<TAB>created_at, newest first
  api "repos/$E2E_REPO/actions/caches?ref=refs/heads/main&per_page=100" \
    --jq '[.actions_caches[] | select(.key | startswith("auryn-graph-"))] | sort_by(.created_at) | reverse | .[] | "\(.key)\t\(.created_at)"'
}
newest_graph_sha() { graph_entries | head -1 | sed -E 's/.*-b-([0-9a-f]{40})-.*/\1/'; }
pr_comment() { api "repos/$E2E_REPO/issues/$1/comments" --jq '[.[] | select(.body | contains("<!-- auryn-test-impact -->"))][0].body // ""'; }
telemetry_events() {  # the events a run printed as sent ("Auryn telemetry: what is sent"), as JSON lines
  run_log "$1" "${2:-1}" | awk '/##\[group\]Auryn telemetry: what is sent/{on=1; buf=""; next} /##\[endgroup\]/{if(on){print buf}; on=0} on{sub(/^[^\t]*\t[^\t]*\t/,""); sub(/^[0-9T:.\-]+Z /,""); buf=buf $0}' |
    while IFS= read -r j; do jq -c '.events[]' <<<"$j" 2>/dev/null || true; done
}
# The action commit a run's `tests` job used (the tag can move between jobs of one run, so per job)
action_sha() { run_log "$1" "${2:-1}" | grep -o "auryn-test-impact@[^']*' (SHA:[0-9a-f]\{7\}" | sed 's/.*SHA://' | sort -u | tr '\n' ' '; }

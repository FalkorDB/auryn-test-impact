#!/usr/bin/env bash
# DRAFT of the agreed flow -- enough to exercise the dev environment end to end.
#   push to the default branch  -> update a staging copy of its graph (delta sync to the pushed
#                                  commit, coverage), then rename it over the graph: atomic, so a PR
#                                  copying it never catches it half-updated
#   pull_request opened/synced  -> copy the default branch's graph if the PR has none, move it
#                                  to the PR's head, refresh its expiry, select tests
#   pull_request closed         -> delete the PR's graph
# Not yet: re-copy when the merge base moves, carrying failure marks across a re-copy,
# shadow mode, the first-run build of the default branch.
set -euo pipefail

export AURYN_HOME="$RUNNER_TEMP/auryn-home" AURYN_AUTO_INSTALL=0 AURYN_EMBED=0
conn=(--host "$FDB_HOST" --port "$FDB_PORT")
[ -n "$FDB_USER" ] && conn+=(--username "$FDB_USER")
[ -n "$FDB_PASS" ] && conn+=(--password "$FDB_PASS")
[ "$FDB_SSL" = true ] && conn+=(--ssl)
auryn install -y --backend remote "${conn[@]}" --trigger manual >/dev/null

main_graph="${GRAPH//\//__}"
pr_graph="${main_graph}__pr-${PR}"
project="$(basename "$GITHUB_REPOSITORY")"
exists() { auryn graph info "$1" >/dev/null 2>&1; }
out() { echo "$1=$2" >> "$GITHUB_OUTPUT"; }

# `ingest repo . --ref SHA` builds a graph, or moves an existing one to SHA by delta sync, and
# records the commit (`ingest dir`/`sync` record a content hash, which git can't compare).
# It reads the commit's git tree, where a submodule is only a pointer to a commit: dependencies
# pulled in as submodules never enter the graph (a submodule bump still selects every test).
# The checkout may be shallow (fetch-depth 1): the commits the action diffs against are fetched by
# id, one commit each, without file contents (a diff reads the few files it needs).
have() { git cat-file -e "$1^{commit}" 2>/dev/null; }
fetch() { have "$1" || git fetch -q --depth=1 --filter=blob:none origin "$1" 2>/dev/null || have "$1"; }
synced() {  # the commit graph $1 was last updated to (empty if none)
  auryn graph info "$1" --json 2>/dev/null | jq -r --arg p "$project" '.projects[] | select(.name == $p) | .commit // empty' | head -1 || true
}

at_head() {  # $1 = graph
  local at; at=$(synced "$1")
  # Delta sync diffs the graph's commit against HEAD. If that commit can't be had (force-pushed
  # away), the graph is dropped and rebuilt from the default branch's, rather than synced blind.
  if [ -n "$at" ] && ! fetch "$at"; then
    echo "::notice::$1 was at $at, which is gone; starting it again from $main_graph."
    if [ "$1" != "$main_graph" ] && exists "$main_graph"; then
      auryn graph copy "$main_graph" "$1" --replace --expire "$TTL"
      at=$(synced "$1"); [ -z "$at" ] || fetch "$at" || auryn graph delete "$1" --missing-ok
    else
      auryn graph delete "$1" --missing-ok
    fi
  fi
  AURYN_GRAPH="$1" auryn ingest repo . --ref "$(git rev-parse HEAD)" --project-name "$project" \
    --trigger manual --deep off
}

case "$EVENT:$EVENT_ACTION" in
  push:*)
    if [ "$GITHUB_REF" != "refs/heads/$DEFAULT_BRANCH" ]; then
      echo "Not the default branch; nothing to do."; exit 0
    fi
    out graph "$main_graph"
    stage="${main_graph}__staging"
    if exists "$main_graph"; then
      auryn graph copy "$main_graph" "$stage" --replace --expire 1d  # a failed run leaves no litter
    else
      auryn graph delete "$stage" --missing-ok
    fi
    at_head "$stage"
    only=(); for r in $RUNNERS; do only+=(--runner "$r"); done
    AURYN_GRAPH="$stage" auryn coverage collect --path . ${only[@]+"${only[@]}"}
    exists "$main_graph" || auryn graph expire "$stage" 1d
    auryn graph rename "$stage" "$main_graph" --replace
    ;;
  pull_request:closed|pull_request_target:closed)
    auryn graph delete "$pr_graph" --missing-ok
    ;;
  pull_request:*)
    out graph "$pr_graph"
    if ! exists "$pr_graph"; then
      if ! exists "$main_graph"; then
        echo "::error::No graph for $DEFAULT_BRANCH yet. Run this action on a push to $DEFAULT_BRANCH first."
        exit 1
      fi
      auryn graph copy "$main_graph" "$pr_graph" --expire "$TTL"
    fi
    at_head "$pr_graph"
    auryn graph expire "$pr_graph" "$TTL"
    head=$(git rev-parse HEAD)
    if [ "$head" = "$PR_HEAD_SHA" ]; then
      # The workflow checked out the PR branch itself: its changes are those since it branched off.
      # git finds the merge base when the history is there; else GitHub's compare API does.
      base=$(git merge-base "$BASE_SHA" HEAD 2>/dev/null || curl -fsS -H "Authorization: Bearer $TOKEN" \
        "$GITHUB_API_URL/repos/$GITHUB_REPOSITORY/compare/$BASE_SHA...$head" | jq -r .merge_base_commit.sha)
    else
      # actions/checkout's default: GitHub's merge of the PR into the base branch, whose changes
      # are exactly what it adds to the base branch's tip. No history needed.
      base=$BASE_SHA
    fi
    fetch "$base" || { echo "::error::Can't fetch the base commit $base."; exit 1; }
    # commit to commit: a diff against the working tree would look inside every submodule
    sel=$(AURYN_GRAPH="$pr_graph" auryn tests-for --base "$base" --head "$head" --json)
    echo "$sel"
    # tests: {runner id: [reasons]}; run_all: the build files that changed (empty = no)
    all=$(jq -r 'if (.run_all | length) > 0 then "true" else "false" end' <<<"$sel")
    tests=$(jq -r 'if (.run_all | length) > 0 then "" else (.tests | keys | join(" ")) end' <<<"$sel")
    out run-all "$all"
    out tests "$tests"
    {
      echo "### Auryn test impact"
      if [ "$all" = true ]; then
        echo "The whole suite: $(jq -r '.run_all | join(", ")' <<<"$sel") changed."
      else
        # The count and why, grouped; the list itself folded and capped (a summary holds 1 MiB at most).
        echo "**$(jq '.tests | length' <<<"$sel") tests selected**"
        echo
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
      fi
    } >> "$GITHUB_STEP_SUMMARY"
    ;;
  *)
    echo "Event $EVENT is not handled."
    ;;
esac

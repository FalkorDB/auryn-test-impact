#!/usr/bin/env bash
# Delete this ref's graph entries in the Actions cache saved before $KEEP (empty: all of them, when
# a pull request closes). Only older ones: two runs that overlap (two quick merges) would otherwise
# delete each other's, and leave none. Needs `actions: write`; without it, entries expire after 7
# days unused.
set -euo pipefail
# Deleting every entry (no KEEP) is for a pull request's own ref only, never a branch's: on
# pull_request_target, github.ref is the base branch, and this deleted the default branch's graph.
if [ -z "${KEEP:-}" ] && [[ "$REF" != refs/pull/* ]]; then
  echo "::notice::Not deleting the graph entries of $REF: only a pull request's own are deleted when it closes."
  exit 0
fi
api="$GITHUB_API_URL/repos/$GITHUB_REPOSITORY/actions/caches"
hdr=(-H "Authorization: Bearer $TOKEN" -H "Accept: application/vnd.github+json")
rows=$(curl -fsS -G "${hdr[@]}" "$api" --data-urlencode "key=$PREFIX" --data-urlencode "ref=$REF" \
        --data-urlencode "per_page=100" |
      jq -r --arg keep "$KEEP" --arg pre "$PREFIX" '
        [.actions_caches[] | select(.key | startswith($pre))] as $all
        | ($all | map(select(.key == $keep)) | .[0].created_at) as $at   # null: not listed yet, keep all
        | $all[] | select(.key != $keep and ($keep == "" or ($at != null and .created_at < $at))) | "\(.id) \(.key)"') || {
  echo "::notice::Couldn't list the graph's cache entries (give the workflow 'actions: write' to keep one per branch); older ones expire after 7 days unused."
  exit 0
}
# An entry saved earlier may still hold a newer commit's graph (a re-run of an older push, saved
# after the newer one): never delete the graph of a commit that isn't proven older than this run's
# ($GITHUB_SHA, KEEP's). Each key ends in -b-<commit>-<run id>-<attempt>; GitHub's compare API says
# how that commit stands to this one: only "behind" (an ancestor) goes. Unknown: kept.
older() {  # $1 = an entry's key: true when its commit is this run's or an ancestor of it
  [ -n "${KEEP:-}" ] || return 0   # a closed pull request: all of its own
  [[ "$1" =~ -b-([0-9a-f]{40})-[0-9]+-[0-9]+$ ]] || return 0   # (an entry from before 1.3.1)
  local c=${BASH_REMATCH[1]} status
  [ "$c" = "${GITHUB_SHA:-}" ] && return 0
  status=$(curl -fsS "${hdr[@]}" "$GITHUB_API_URL/repos/$GITHUB_REPOSITORY/compare/$GITHUB_SHA...$c" 2>/dev/null |
    jq -r '.status // empty' 2>/dev/null || true)
  [ "$status" = behind ] && return 0
  echo "::notice::Kept the graph cache entry $1: its commit isn't older than $GITHUB_SHA (${status:-the compare API failed})."
  return 1
}
n=0
while read -r id key; do
  [ -n "$id" ] || continue
  older "$key" || continue
  if curl -fsS -X DELETE "${hdr[@]}" "$api/$id" >/dev/null 2>&1; then n=$((n + 1))
  else echo "::notice::Couldn't delete older graph cache entries (needs 'actions: write'); they expire after 7 days unused."; exit 0; fi
done <<<"$rows"
echo "Deleted $n older graph cache entr$([ "$n" = 1 ] && echo y || echo ies) for $REF."

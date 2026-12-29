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
ids=$(curl -fsS -G "${hdr[@]}" "$api" --data-urlencode "key=$PREFIX" --data-urlencode "ref=$REF" \
        --data-urlencode "per_page=100" |
      jq -r --arg keep "$KEEP" --arg pre "$PREFIX" '
        [.actions_caches[] | select(.key | startswith($pre))] as $all
        | ($all | map(select(.key == $keep)) | .[0].created_at) as $at   # null: not listed yet, keep all
        | $all[] | select(.key != $keep and ($keep == "" or ($at != null and .created_at < $at))) | .id') || {
  echo "::notice::Couldn't list the graph's cache entries (give the workflow 'actions: write' to keep one per branch); older ones expire after 7 days unused."
  exit 0
}
n=0
for id in $ids; do
  if curl -fsS -X DELETE "${hdr[@]}" "$api/$id" >/dev/null 2>&1; then n=$((n + 1))
  else echo "::notice::Couldn't delete older graph cache entries (needs 'actions: write'); they expire after 7 days unused."; exit 0; fi
done
echo "Deleted $n older graph cache entr$([ "$n" = 1 ] && echo y || echo ies) for $REF."

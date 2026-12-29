#!/usr/bin/env bash
# Reset the scratch repository to the fixture, with the action at $ACTION_REF, and wait for its
# first recording. Usage: E2E_REPO=owner/name ACTION_REF=v1 dev/e2e/setup.sh [--private] [--prt]
#   --private  create the repository private if it doesn't exist (telemetry then sends nothing)
#   --prt      also install fixture/prt.yml (pull_request_target; needs a private repository)
# It closes every open pull request, deletes every branch but main and every Actions cache entry,
# and force-pushes a new root commit to main. Only point it at a scratch repository.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
. "$here/lib.sh"
ACTION_REF=${ACTION_REF:-v1}
vis=--public prt=false
for a in "$@"; do case $a in --private) vis=--private ;; --prt) prt=true ;; *) echo "unknown: $a" >&2; exit 2 ;; esac; done

if ! gh repo view "$E2E_REPO" >/dev/null 2>&1; then
  gh repo create "$E2E_REPO" "$vis" -d "Scratch: Auryn test impact end-to-end scenarios" >/dev/null
fi
api -X PATCH "repos/$E2E_REPO" -F allow_squash_merge=true -F allow_merge_commit=true -F allow_rebase_merge=true >/dev/null
for n in $(api "repos/$E2E_REPO/pulls?state=open&per_page=100" --jq '.[].number'); do
  gh pr close "$n" -R "$E2E_REPO" >/dev/null
done
for b in $(api "repos/$E2E_REPO/branches?per_page=100" --jq '.[].name' 2>/dev/null || true); do
  [ "$b" = main ] || api -X DELETE "repos/$E2E_REPO/git/refs/heads/$b" >/dev/null || true
done
for id in $(api "repos/$E2E_REPO/actions/caches?per_page=100" --jq '.actions_caches[].id'); do
  api -X DELETE "repos/$E2E_REPO/actions/caches/$id" >/dev/null || true
done
gh variable set TIA_SLOW -R "$E2E_REPO" --body 0
gh variable set TIA_TIMEOUT -R "$E2E_REPO" --body 20

rm -rf "$CLONE"; mkdir -p "$CLONE"
cp -R "$here/fixture/." "$CLONE/"
$prt || rm -f "$CLONE/prt.yml"
! $prt || mv "$CLONE/prt.yml" "$CLONE/.github/workflows/prt.yml"
for f in "$CLONE"/.github/workflows/*.yml; do sed -i.bak "s#@__REF__#@$ACTION_REF#g" "$f"; rm -f "$f.bak"; done
git -C "$CLONE" init -q -b main
git -C "$CLONE" remote add origin "https://github.com/$E2E_REPO.git"
sha=$(commit_push main "e2e fixture, action at $ACTION_REF" --force)
echo "$sha" > "$WORK/root"
say "fixture pushed: $sha; waiting for the first recording"
SCENARIO=setup
id=$(wait_run "$sha" push)
check "first push succeeds ($id)" test "$(conclusion "$id")" = success
check "first push records every test: a new graph" log_has "$id" "Recording every test's coverage: a new graph"
check "first push saves the graph" log_has "$id" "Cache saved with key: auryn-graph-3-"
printf '%s\n' "${RESULTS[@]}"
[ "$FAIL" = 0 ]

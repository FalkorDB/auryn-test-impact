#!/usr/bin/env bash
# Run a project's workflow (dev/workflows/<project>.yml) under act, as GitHub would for one event:
#   dev/act.sh push     [project]   a push to main (builds main's graph + coverage)
#   dev/act.sh pr-open  [project]   PR #1 (feature -> main) opened
#   dev/act.sh pr-sync  [project]   a new push to PR #1 (a real project: the next upstream commit)
#   dev/act.sh pr-close [project]   PR #1 closed (deletes its graph)
#   dev/act.sh merge-group [project]  PR #1 in a merge queue: the queue's merge of feature into main
# project: sample (default), zap, networkx. Extra arguments go to act (e.g. -v).
# DEV_BACKEND=server uses the dev FalkorDB container; the default is the embedded FalkorDB, its
# graph kept in act's local Actions cache (dev/cache/actions).
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"; root="$(dirname "$here")"
kind="${1:?push|pr-open|pr-sync|pr-close|merge-group}"; shift
project=sample
if [ $# -gt 0 ] && [ "${1#-}" = "$1" ]; then project="$1"; shift; fi
repo="$here/work/$project"; ev="$here/work/$project.event.json"
[ -d "$repo/.git" ] || "$here/fixture.sh" "$project" >/dev/null
[ -n "$(ls "$here/wheels" 2>/dev/null)" ] || "$here/build-wheels.sh"
"$here/up.sh" >/dev/null
sha() { git -C "$repo" rev-parse "$1"; }
repojson="{\"full_name\":\"dev/$project\",\"name\":\"$project\",\"default_branch\":\"main\"}"
if [ "$kind" = pr-sync ] && git -C "$repo" rev-parse -q --verify refs/dev/tip >/dev/null; then
  next=$(git -C "$repo" rev-list --first-parent --reverse feature..refs/dev/tip | head -1)
  if [ -n "$next" ]; then git -C "$repo" checkout -q -B feature "$next"; echo "feature -> $(git -C "$repo" log --oneline -1 "$next")"; fi
fi
case "$kind" in
  push)
    git -C "$repo" checkout -q main; name=push
    echo "{\"ref\":\"refs/heads/main\",\"after\":\"$(sha main)\",\"repository\":$repojson}" > "$ev" ;;
  pr-open|pr-sync|pr-close)
    git -C "$repo" checkout -q feature; name=pull_request
    action=closed
    [ "$kind" = pr-open ] && action=opened
    [ "$kind" = pr-sync ] && action=synchronize
    cat > "$ev" <<J
{"action":"$action","number":1,"repository":$repojson,
 "pull_request":{"number":1,"merged":false,
   "head":{"ref":"feature","sha":"$(sha feature)"},
   "base":{"ref":"main","sha":"$(sha main)","repo":$repojson}}}
J
    ;;
  merge-group)
    # As GitHub builds it: feature merged into main's tip, on a gh-readonly-queue branch (a merge
    # commit even when it could fast-forward); act takes GITHUB_REF and GITHUB_SHA from the checkout.
    q="gh-readonly-queue/main/pr-1-$(sha feature)"
    git -C "$repo" checkout -q -B "$q" main
    git -C "$repo" merge -q --no-ff --no-edit feature
    name=merge_group
    cat > "$ev" <<J
{"action":"checks_requested","repository":$repojson,
 "merge_group":{"head_sha":"$(sha HEAD)","head_ref":"refs/heads/$q",
   "base_sha":"$(sha main)","base_ref":"refs/heads/main"}}
J
    ;;
  *) echo "unknown event $kind" >&2; exit 2 ;;
esac
# A project may bring its own runner image (dev/images/<project>.Dockerfile, built from the fixture's
# files it names): FalkorDB builds only in its own toolchain.
image=catthehacker/ubuntu:act-24.04
if [ -f "$here/images/$project.Dockerfile" ]; then
  image="auryn-dev/$project-runner"
  if ! docker image inspect "$image" >/dev/null 2>&1; then
    ctx=$(mktemp -d); cp "$repo/build/libomp.sh" "$ctx/" 2>/dev/null || true
    docker build -q -t "$image" -f "$here/images/$project.Dockerfile" "$ctx" >/dev/null; rm -rf "$ctx"
  fi
fi
cd "$repo"
rc=0
act "$name" -e "$ev" -W "$here/workflows/$project.yml" \
  -P "ubuntu-latest=$image" --pull=false \
  --network auryn-dev \
  --container-options "-v $here/wheels:/auryn-wheels:ro -v $here/cache:/dev-cache" \
  $( [ "${DEV_BACKEND:-embedded}" = server ] && echo --var FALKORDB_HOST=falkordb ) --var AURYN_WHEELS=/auryn-wheels \
  --cache-server-path "$here/cache/actions" \
  --local-repository "FalkorDB/auryn-test-impact@v1=$root" \
  "$@" || rc=$?
# a merge queue group's server graph is deleted once its tests are selected
if [ "$rc" = 0 ] && [ "$kind" = merge-group ] && [ "${DEV_BACKEND:-embedded}" = server ]; then
  g="dev__${project}__mq-$(sha HEAD)-"
  if ! graphs=$(docker exec auryn-dev-falkordb redis-cli GRAPH.LIST); then
    echo "FAIL: can't list the graphs to check" >&2; rc=1
  elif grep -qF "$g" <<<"$graphs"; then
    echo "FAIL: a ${g}* graph is still there after the run" >&2; rc=1
  else echo "ok   ${g}* deleted after the run"; fi
fi
exit "$rc"

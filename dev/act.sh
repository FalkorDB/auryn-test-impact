#!/usr/bin/env bash
# Run the sample repo's workflow under act, as GitHub would for one event:
#   dev/act.sh push        a push to main (builds main's graph + coverage)
#   dev/act.sh pr-open     PR #1 (feature -> main) opened
#   dev/act.sh pr-sync     a new push to PR #1
#   dev/act.sh pr-close    PR #1 closed (deletes its graph)
# Extra arguments go to act (e.g. -v).
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"; root="$(dirname "$here")"
repo="$here/work/sample"; ev="$here/work/event.json"
kind="${1:?push|pr-open|pr-sync|pr-close}"; shift
[ -d "$repo/.git" ] || "$here/fixture.sh" >/dev/null
[ -n "$(ls "$here/wheels" 2>/dev/null)" ] || "$here/build-wheels.sh"
"$here/up.sh" >/dev/null
sha() { git -C "$repo" rev-parse "$1"; }
repojson='{"full_name":"dev/sample","name":"sample","default_branch":"main"}'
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
  *) echo "unknown event $kind" >&2; exit 2 ;;
esac
cd "$repo"
exec act "$name" -e "$ev" \
  -P ubuntu-latest=catthehacker/ubuntu:act-24.04 \
  --network auryn-dev \
  --container-options "-v $here/wheels:/auryn-wheels:ro" \
  --var FALKORDB_HOST=falkordb --var AURYN_WHEELS=/auryn-wheels \
  --local-repository "FalkorDB/auryn-action@v1=$root" \
  "$@"

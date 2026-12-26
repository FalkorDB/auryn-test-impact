# shellcheck shell=bash
# Recording in shards, sourced by run.sh: the checks and the plan that keep a CI matrix's shard jobs
# and their merge job in step. They only read files and print, so dev/shard-test.sh runs them offline.
#
# Each shard job decides full or incremental as a single recording job would (run.sh's decide(),
# from the cached graph it restored and the push's diff), records its part of the suite with
# `coverage collect --save`, and writes that decision beside the recording: the plan (PLAN, below).
# The merge job runs nothing until every shard's plan is there and they all name the same commit,
# the same graph commit they started from, the same mode and the same tests; its own graph must
# start from that commit too, or the shards' incremental recordings would land on other coverage.
# Auryn's --merge checks the rest (the commit, --tests/--since alike, no failed shard).

PLAN=auryn-shard.json

# The shard inputs, checked before anything runs. Prints the problem; returns 1 on one.
shard_inputs_error() {  # reads SHARD, MERGE, SHARDS, SHARD_ARGS
  if [ -n "$SHARD" ] && [ "$MERGE" = true ]; then
    echo "shard and merge go in different jobs: a shard job records, the merge job (needs: every shard) ingests"
  elif [ -n "$SHARD" ] && ! [[ "$SHARD" =~ ^[A-Za-z0-9._-]+$ ]]; then
    echo "shard '$SHARD': use letters, digits, '.', '_' and '-' (it names the artifact auryn-shard-$SHARD)"
  elif [ "$MERGE" = true ] && [ -z "$SHARDS" ]; then
    echo "merge needs shards: the number of shard jobs, or their names, so a missing shard is caught"
  elif [ "$MERGE" = true ] && ! [[ "$SHARDS" =~ ^[1-9][0-9]*$ ]] && ! [[ "$SHARDS" =~ ^[A-Za-z0-9._\ -]+$ ]]; then
    echo "shards '$SHARDS': a number, or the shards' names, space-separated"
  elif [ -n "$SHARD_ARGS" ] && [ -z "$SHARD" ]; then
    echo "shard-args goes with shard"
  elif [ "$MERGE" != true ] && [ "$MERGE" != false ] && [ -n "$MERGE" ]; then
    echo "merge '$MERGE': true or false"
  else
    return 1
  fi
  return 0
}

# The shard's decision, beside its recording. $1 = the folder, then name, head, prev, why (empty:
# incremental), since (empty: none), the tests file (incremental), known tests.
write_plan() {
  local dir=$1 name=$2 head=$3 prev=$4 why=$5 since=$6 list=$7 known=$8 mode=full tests="" count=0
  if [ -z "$why" ]; then
    mode=incremental
    tests=$(sort "$list" | git hash-object --stdin)
    count=$(grep -c . "$list" || true)
  fi
  jq -n --arg shard "$name" --arg head "$head" --arg prev "$prev" --arg mode "$mode" --arg why "$why" \
    --arg since "$since" --arg tests "$tests" --argjson count "$count" --argjson known "${known:-0}" \
    '{version: 1, shard: $shard, head: $head, prev: $prev, mode: $mode, why: $why, since: $since,
      tests: $tests, selected: $count, known_tests: $known}' > "$dir/$PLAN"
}

# download-artifact puts a single matching artifact straight into the folder, not in a folder of its
# name: give it one (named from its plan), as several get. $1 = the folder.
one_shard_layout() {
  local dir=$1 name
  [ -f "$dir/$PLAN" ] || return 0
  name=$(jq -r '.shard // empty' "$dir/$PLAN" 2>/dev/null || true)
  [[ "$name" =~ ^[A-Za-z0-9._-]+$ ]] || name=unnamed
  mkdir "$dir/.auryn-shard-$name"
  find "$dir" -mindepth 1 -maxdepth 1 ! -name ".auryn-shard-$name" -exec mv {} "$dir/.auryn-shard-$name/" \;
  mv "$dir/.auryn-shard-$name" "$dir/auryn-shard-$name"
}

# The merge job's check of the downloaded shards. $1 = the folder holding one folder per shard,
# $2 = SHARDS (a count or names), $3 = this checkout's commit, $4 = the commit this job's graph
# was at before syncing. Prints the agreed plan (the first shard's) on success; the problem, and
# returns 1, on a refusal.
check_shards() {
  local dir=$1 want=$2 head=$3 prev=$4 d names=() missing=() extra=() n plans
  one_shard_layout "$dir"
  for d in "$dir"/*/; do
    [ -d "$d" ] || continue
    d=${d%/}; n=${d##*/}; names+=("${n#auryn-shard-}")
  done
  if [[ "$want" =~ ^[0-9]+$ ]]; then
    if [ "${#names[@]}" -ne "$want" ]; then
      echo "expected $want shards, found ${#names[@]}${names[0]+ (${names[*]})}: a shard job failed or was skipped"
      return 1
    fi
  else
    for n in $want; do [ -d "$dir/auryn-shard-$n" ] || missing+=("$n"); done
    for n in ${names[@]+"${names[@]}"}; do [[ " $want " == *" $n "* ]] || extra+=("$n"); done
    if [ ${#missing[@]} -gt 0 ]; then
      echo "missing shards: ${missing[*]} (a shard job failed or was skipped)"; return 1
    fi
    if [ ${#extra[@]} -gt 0 ]; then
      echo "shards not in the list: ${extra[*]} (add them to shards, or drop their jobs)"; return 1
    fi
  fi
  for n in "${names[@]}"; do
    if [ ! -f "$dir/auryn-shard-$n/$PLAN" ]; then
      echo "shard $n: no $PLAN in it (its recording didn't finish, or an older action saved it)"; return 1
    fi
  done
  plans=$(for n in "${names[@]}"; do cat "$dir/auryn-shard-$n/$PLAN"; done | jq -s .)
  # commits only: they reach git (a fetch), and the shards ran the project's code, which could write anything
  if ! jq -e 'all(.[]; (.head | test("^[0-9a-f]{40,64}$")) and (.prev | test("^([0-9a-f]{40,64})?$"))
              and (.since | test("^([0-9a-f]{40,64})?$")) and (.mode == "full" or .mode == "incremental"))' <<<"$plans" >/dev/null; then
    echo "a shard's $PLAN is malformed (its commits must be commit ids)"; return 1
  fi
  if [ "$(jq '[.[] | {head, prev, mode, since, tests}] | unique | length' <<<"$plans")" != 1 ]; then
    echo "the shards disagree:"
    jq -r '.[] | "  \(.shard): \(.mode) at \(.head), from \(.prev // "no graph")\(if .tests != "" then ", tests \(.tests[0:12])" else "" end)"' <<<"$plans"
    echo "(did they restore different graphs? run one recording at a time: a concurrency group)"
    return 1
  fi
  if [ "$(jq -r '.[0].head' <<<"$plans")" != "$head" ]; then
    echo "the shards recorded $(jq -r '.[0].head' <<<"$plans"), this checkout is at $head"; return 1
  fi
  # incremental: re-recorded tests on top of the coverage at prev, which must be this job's too
  if [ "$(jq -r '.[0].mode' <<<"$plans")" = incremental ] && [ "$(jq -r '.[0].prev' <<<"$plans")" != "$prev" ]; then
    echo "the shards started from the graph at $(jq -r '.[0].prev' <<<"$plans"), this job's is at ${prev:-no graph}: another recording saved in between (run one at a time: a concurrency group)"
    return 1
  fi
  jq '.[0]' <<<"$plans"
}

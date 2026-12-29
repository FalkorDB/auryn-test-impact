#!/usr/bin/env bash
# Run end-to-end scenarios against a scratch repository on real GitHub.
#   E2E_REPO=you/tia-e2e ACTION_REF=v1.16.1 dev/e2e/run.sh [--setup] [scenario ...]
# --setup resets the repository first (setup.sh). No scenario named: the default list below.
# Prints PASS/FAIL per check and exits non-zero on any FAIL. Checks marked "(expected after fix)"
# document known bugs and fail on releases that still have them.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
. "$here/lib.sh"
. "$here/scenarios.sh"
DEFAULT=(pr_open_sync failing_recording quick_merges cancelled_pr cancelled_recording rerun_older_push corrupt_entry eviction dispatch_other_branch)
if [ "${1:-}" = --setup ]; then shift; "$here/setup.sh"; fi
[ -d "$CLONE/.git" ] || { git clone -q "https://github.com/$E2E_REPO.git" "$CLONE"; }
list=("$@"); [ ${#list[@]} -gt 0 ] || list=("${DEFAULT[@]}")
for s in "${list[@]}"; do
  declare -F "s_$s" >/dev/null || { echo "no scenario: $s (have: ${DEFAULT[*]} prt_close)" >&2; exit 2; }
  SCENARIO=$s; say "=== $s"
  "s_$s" || bad "scenario stopped early (exit $?)"
done
echo; printf '%s\n' "${RESULTS[@]}"; echo "passed $PASS, failed $FAIL"
[ "$FAIL" = 0 ]

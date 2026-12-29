#!/usr/bin/env bash
# scripts/tidy.sh against a stubbed cache API: which entries it deletes.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd); t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
mkdir "$t/bin"
cat > "$t/bin/curl" <<'STUB'
#!/usr/bin/env bash
for a in "$@"; do [ "$a" = DELETE ] && { echo "${@: -1}" | sed 's|.*/||' >> "$STUB_LOG"; exit 0; }; done
case "${@: -1}" in  # the compare API: base...head -> head's status, from $STUB_COMPARE ("<sha> <status>" lines)
  */compare/*) c=${*: -1}; c=${c##*...}; s=$(awk -v c="$c" '$1 == c {print $2}' "$STUB_COMPARE")
               [ -n "$s" ] && [ "$s" != fail ] || exit 22; printf '{"status": "%s"}' "$s"; exit 0 ;;
esac
cat "$STUB_JSON"
STUB
chmod +x "$t/bin/curl"
cat > "$t/caches.json" <<'JSON'
{"actions_caches": [
  {"id": 1, "key": "auryn-graph-3-g-py-b-aaa-1-1", "created_at": "2026-12-21T10:00:00Z"},
  {"id": 2, "key": "auryn-graph-3-g-py-b-bbb-2-1", "created_at": "2026-12-21T10:05:00Z"},
  {"id": 3, "key": "auryn-graph-3-g-py-b-ccc-3-1", "created_at": "2026-12-21T10:09:00Z"},
  {"id": 9, "key": "other-cache", "created_at": "2026-12-21T09:00:00Z"}
]}
JSON
# entries named after real commits: A (the oldest) <- B <- C on main, D on no branch of theirs
A=$(printf 'a%.0s' {1..40}) B=$(printf 'b%.0s' {1..40}) C=$(printf 'c%.0s' {1..40}) D=$(printf 'd%.0s' {1..40})
cat > "$t/commits.json" <<JSON
{"actions_caches": [
  {"id": 11, "key": "auryn-graph-3-g-py-b-$A-11-1", "created_at": "2026-12-21T10:00:00Z"},
  {"id": 13, "key": "auryn-graph-3-g-py-b-$C-13-1", "created_at": "2026-12-21T10:05:00Z"},
  {"id": 14, "key": "auryn-graph-3-g-py-b-$D-14-1", "created_at": "2026-12-21T10:06:00Z"},
  {"id": 15, "key": "auryn-graph-3-g-py-b-$B-12-2", "created_at": "2026-12-21T10:09:00Z"},
  {"id": 16, "key": "auryn-graph-3-g-py-b-zzz-corrupt", "created_at": "2026-12-21T09:00:00Z"}
]}
JSON
printf '%s behind\n%s ahead\n%s diverged\n' "$A" "$C" "$D" > "$t/compare"   # as seen from B
fail=0
check() {  # name keep expected-deleted-ids [ref] [caches] [this run's commit]
  : > "$t/log"
  STUB_JSON="${5:-$t/caches.json}" STUB_LOG="$t/log" STUB_COMPARE="$t/compare" PATH="$t/bin:$PATH" GITHUB_API_URL=https://api GITHUB_REPOSITORY=o/r \
    GITHUB_SHA="${6:-}" TOKEN=x PREFIX=auryn-graph-3-g- REF="${4:-refs/heads/main}" KEEP="$2" "$here/../scripts/tidy.sh" >/dev/null
  got=$(sort -n "$t/log" | paste -sd' ' -)
  if [ "$got" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: deleted [$got], expected [$3]"; fail=1; fi
}
check "the newest run deletes the older entries"           auryn-graph-3-g-py-b-ccc-3-1 "1 2"
check "an overlapping run that saved first keeps the newer" auryn-graph-3-g-py-b-bbb-2-1 "1"
check "its own entry not listed yet: deletes nothing"       auryn-graph-3-g-py-b-zzz-4-1 ""
check "a closed pull request deletes all of them"           "" "1 2 3" refs/pull/7/merge
check "no KEEP on a branch (pull_request_target closed): none" "" ""
# A re-run of B's push (attempt 2) saved after C's run: C's graph is newer, whatever was saved when
check "a re-run of an older push never deletes a newer commit's entry" auryn-graph-3-g-py-b-$B-12-2 "11 16" refs/heads/main "$t/commits.json" "$B"
: > "$t/compare"
check "  ... nor any it can't place (the compare API fails)" auryn-graph-3-g-py-b-$B-12-2 "16" refs/heads/main "$t/commits.json" "$B"
exit $fail

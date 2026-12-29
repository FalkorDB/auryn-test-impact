#!/usr/bin/env bash
# scripts/tidy.sh against a stubbed cache API: which entries it deletes.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd); t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
mkdir "$t/bin"
cat > "$t/bin/curl" <<'STUB'
#!/usr/bin/env bash
for a in "$@"; do [ "$a" = DELETE ] && { echo "${@: -1}" | sed 's|.*/||' >> "$STUB_LOG"; exit 0; }; done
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
fail=0
check() {  # name keep expected-deleted-ids [ref]
  : > "$t/log"
  STUB_JSON="$t/caches.json" STUB_LOG="$t/log" PATH="$t/bin:$PATH" GITHUB_API_URL=https://api GITHUB_REPOSITORY=o/r \
    TOKEN=x PREFIX=auryn-graph-3-g- REF="${4:-refs/heads/main}" KEEP="$2" "$here/../scripts/tidy.sh" >/dev/null
  got=$(sort -n "$t/log" | paste -sd' ' -)
  if [ "$got" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: deleted [$got], expected [$3]"; fail=1; fi
}
check "the newest run deletes the older entries"           auryn-graph-3-g-py-b-ccc-3-1 "1 2"
check "an overlapping run that saved first keeps the newer" auryn-graph-3-g-py-b-bbb-2-1 "1"
check "its own entry not listed yet: deletes nothing"       auryn-graph-3-g-py-b-zzz-4-1 ""
check "a closed pull request deletes all of them"           "" "1 2 3" refs/pull/7/merge
check "no KEEP on a branch (pull_request_target closed): none" "" ""
exit $fail

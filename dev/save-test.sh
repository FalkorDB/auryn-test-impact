#!/usr/bin/env bash
# scripts/save.py against a fake FalkorDB (a stand-in `redis` module): keep()'s SAVE waits out a
# background save in progress and then saves, gives up loudly past its bound, and `off` clears the
# automatic save schedule. Needs python3 only.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd); t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
mkdir -p "$t/fake" "$t/home/run"; echo '{"port": 1}' > "$t/home/run/server.json"
cat > "$t/fake/redis.py" <<'PY'
# The server: SAVE is refused while a background save runs; $BUSY = how many INFO polls it runs for
# (-1: forever); $AGAIN: another one starts just as SAVE comes after the first ended.
import json, os
class ResponseError(Exception): pass
log = os.environ["FAKE_LOG"]
def note(s):
    with open(log, "a") as f: f.write(s + "\n")
class Redis:
    busy = int(os.environ.get("BUSY", "0")); again = os.environ.get("AGAIN") == "1"
    def __init__(self, host, port): assert (host, port) == ("127.0.0.1", 1)
    def save(self):
        if not Redis.busy and Redis.again: Redis.again = False; Redis.busy = 2
        if Redis.busy:
            note("SAVE refused"); raise ResponseError("Background save already in progress")
        note("SAVE ok"); return True
    def info(self, section):
        assert section == "persistence"
        if Redis.busy > 0:
            Redis.busy -= 1
        return {"rdb_bgsave_in_progress": 1 if Redis.busy else 0}
    def config_set(self, key, value): note(f"CONFIG SET {key} {value!r}")
PY
pass=0 fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); printf 'FAIL %s\n  got:  %s\n  want: %s\n' "$1" "$2" "$3"; fi; }
run() {  # env... -> "<exit code>|<log lines joined by ;>"
  : > "$t/log"; local rc=0
  env FAKE_LOG="$t/log" AURYN_HOME="$t/home" PYTHONPATH="$t/fake" "$@" \
    python3 -c 'import runpy, sys, time; time.sleep = lambda s: None; sys.argv = sys.argv[1:]; runpy.run_path(sys.argv[0], run_name="__main__")' \
    "$here/../scripts/save.py" "${ARGS[@]}" >"$t/out" 2>&1 || rc=$?
  echo "$rc|$(paste -sd';' "$t/log")"
}
ARGS=(save)
check "no background save: one SAVE" "$(run)" "0|SAVE ok"
check "a background save in progress: waits for it, then saves" "$(run BUSY=3)" "0|SAVE refused;SAVE ok"
grep -q "Waited for the server's background save to end (1x)" "$t/out"; check "  ... and says so" $? 0
check "another one starts as the first ends: waits again, then saves" "$(run BUSY=2 AGAIN=1)" "0|SAVE refused;SAVE refused;SAVE ok"
r=$(AURYN_SAVE_WAIT=0 run BUSY=-1)
check "still running past the bound: fails, nothing saved" "$r" "1|SAVE refused"
grep -q "TimeoutError: a background save was still running after 0s; nothing saved" "$t/out"; check "  ... with the reason" $? 0
ARGS=(off)
check "off: clears the save schedule" "$(run)" "0|CONFIG SET save ''"
ARGS=(bogus)
check "an unknown command: usage, exit 2" "$(run)" "2|"
# keep() in run.sh: a save that fails stops the step before the graph is handed on
body=$(awk '/^keep\(\) \{/,/^\}/' "$here/../scripts/run.sh")
grep -q 'save.py" save </dev/null; then' <<<"$body"; check "keep() calls save.py save and checks it" $? 0
[ "$(grep -n 'exit 1' <<<"$body" | cut -d: -f1)" -lt "$(grep -n 'out save true' <<<"$body" | cut -d: -f1)" ]
check "keep() exits before 'save=true' when the save fails" $? 0
echo "save-test: $pass passed, $fail failed"; [ "$fail" = 0 ]

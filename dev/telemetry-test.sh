#!/usr/bin/env bash
# shellcheck disable=SC2034  # the variables the functions under test read
# Opt-in telemetry (scripts/telemetry.py, run.sh's telemetry(), report/action.yml): off does nothing
# at all (no process, no file, no token request, no network), and no failure ever fails the job: a
# collector that is down, slow or refusing, no OIDC token, bad arguments or a slow GitHub API end
# in a warning and exit code 0, in bounded time. A local fake OIDC issuer + collector; no network.
set -u
here=$(cd "$(dirname "$0")" && pwd); work=$(mktemp -d)
emitter="$here/../scripts/telemetry.py"
fails=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1 (got $2, want $3)"; fails=$((fails+1)); fi; }
has() { if grep -qF -- "$3" <<<"$2"; then echo "ok   $1"; else echo "FAIL $1 (no '$3' in: $2)"; fails=$((fails+1)); fi; }
hasnt() { if grep -qF -- "$3" <<<"$2"; then echo "FAIL $1 ('$3' in: $2)"; fails=$((fails+1)); else echo "ok   $1"; fi; }

# The fake: /token -> an OIDC token; /v1/logs -> accepted; /slow/... -> 10 s; /fail/... -> 500.
# Every request is one line in $work/requests ("METHOD path auth").
cat > "$work/server.py" <<'EOF'
import http.server, json, sys, time
log = open(sys.argv[1], "a", buffering=1)
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def answer(self, code, body):
        b = json.dumps(body).encode()
        self.send_response(code); self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def handle_one(self):
        n = int(self.headers.get("content-length") or 0)
        body = self.rfile.read(n) if n else b""
        log.write(f"{self.command} {self.path} {self.headers.get('authorization')}\n")
        if body:
            open(sys.argv[1] + ".body", "wb").write(body)
        if self.path.startswith("/slow"):
            time.sleep(10)
        if self.path.startswith("/fail"):
            return self.answer(500, {})
        if self.path.startswith("/token"):
            return self.answer(200, {"value": "tok"})
        if self.path.startswith("/deny"):
            return self.answer(403, {"message": "Resource not accessible by integration"})
        if self.path.startswith("/blob/"):   # where a job's log redirects: no token may follow
            if self.headers.get("authorization"):
                return self.answer(400, {"message": "a token sent to the blob store"})
            body = "2026-12-29T10:04:59.1234567Z \x1b[32m===== 17 passed, 2 skipped, 3 deselected in 1.20s =====\x1b[0m\n"
            b = body.encode(); self.send_response(200); self.send_header("content-length", str(len(b)))
            self.end_headers(); self.wfile.write(b); return
        if "/actions/jobs/" in self.path and self.path.endswith("/logs"):   # a job's log
            jid = int(self.path.split("/actions/jobs/")[1].split("/")[0])
            if jid == 40:
                self.send_response(302); self.send_header("location", self.path.split("/repos/")[0] + "/blob/40")
                self.send_header("content-length", "0"); self.end_headers(); return
            text = {42: "test result: ok. 4 passed; 1 failed; 2 ignored; 0 measured\n"
                        "5 passed in 0.10s\n"}.get(jid, "no summary here\n")
            b = text.encode(); self.send_response(200); self.send_header("content-length", str(len(b)))
            self.end_headers(); self.wfile.write(b); return
        if "/actions/runs/" in self.path and "/jobs" in self.path:   # GitHub's jobs API: two pages
            page = int(self.path.rsplit("page=", 1)[1])
            jobs = [{"name": "lint", "status": "completed", "conclusion": "success",
                     "started_at": "2026-12-29T10:00:00Z", "completed_at": "2026-12-29T10:01:00Z"},
                    {"id": 40, "name": "ci / run-tests (1)", "status": "completed", "conclusion": "success",
                     "started_at": "2026-12-29T10:01:00Z", "completed_at": "2026-12-29T10:05:00Z",
                     "labels": ["ubuntu-latest"], "runner_name": "r1"},
                    {"name": "flow tests/flow/test_x.py (arm64)", "status": "completed", "conclusion": "failure",
                     "started_at": "2026-12-29T10:01:00Z", "completed_at": "2026-12-29T10:02:00Z"}] if page == 1 else [
                    {"id": 41, "name": "ci / run-tests (2)", "status": "in_progress", "conclusion": None,
                     "started_at": "2026-12-29T10:01:00Z", "completed_at": None, "runner_name": "me"},
                    {"id": 42, "name": "run-tests-tests/unit/test_y.py", "status": "completed", "conclusion": "success",
                     "started_at": "2026-12-29T10:01:00Z", "completed_at": "2026-12-29T10:02:00Z"},
                    {"id": 43, "name": "report", "status": "in_progress", "conclusion": None,
                     "started_at": "2026-12-29T10:06:00Z", "completed_at": None, "runner_name": "me"},
                    {"id": 44, "name": "flow-queued (1)", "status": "queued", "conclusion": None,
                     "started_at": None, "completed_at": None},
                    {"id": 45, "name": "ci (amd64) / run-tests-checkout (arm64)", "status": "completed",
                     "conclusion": "success", "started_at": "2026-12-29T10:01:00Z",
                     "completed_at": "2026-12-29T10:02:00Z"}]
            return self.answer(200, {"total_count": 8, "jobs": jobs})
        return self.answer(200, {})
    do_GET = do_POST = handle_one
s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
open(sys.argv[2], "w").write(str(s.server_address[1]))
s.serve_forever()
EOF
: > "$work/requests"
python3 "$work/server.py" "$work/requests" "$work/port" & server=$!
trap 'kill $server 2>/dev/null; wait $server 2>/dev/null; rm -rf "$work"' EXIT
for _ in $(seq 50); do [ -s "$work/port" ] && break; sleep 0.1; done
url="http://127.0.0.1:$(cat "$work/port")"
requests() { wc -l < "$work/requests" | tr -d ' '; }
reset() { : > "$work/requests"; rm -f "$work/requests.body"; }

export RUNNER_TEMP="$work/tmp" GITHUB_ACTION_PATH="$here/.." GITHUB_EVENT_NAME=push GITHUB_EVENT_PATH=""
mkdir -p "$RUNNER_TEMP"
export ACTIONS_ID_TOKEN_REQUEST_URL="$url/token?api-version=2.0" ACTIONS_ID_TOKEN_REQUEST_TOKEN=req
echo '{"tests": {"t::a": []}, "known_tests": 10, "time": {"timed_tests": 10, "all_s": 60, "selected_timed": 1, "selected_s": 6}}' > "$work/sel.json"
emit() { python3 "$emitter" "$@" 2>&1; echo "exit=$?"; }

# ---- off: the emitter itself
reset
out=$(emit --level off --endpoint "$url" selection --selection "$work/sel.json")
check "off: exit 0, nothing printed" "$out" "exit=0"
check "off: no token request, no event" "$(requests)" 0
out=$(TELEMETRY=off emit --endpoint "$url" tests --no-such-flag)
check "off (env): bad arguments aren't even read" "$out" "exit=0"
check "off (env): no request" "$(requests)" 0

# ---- off: run.sh's telemetry() starts no process and writes no file
block=$(awk '/^tlevel=off$/ {on=1} on {print} on && /^telemetry_sel\(\)/ {f=1} f && $0 == "}" {exit}' "$here/../scripts/run.sh")
grep -q '^telemetry_sel()' <<<"$block" || { echo "FAIL: the telemetry block not found in run.sh"; exit 1; }
mkdir -p "$work/bin"; printf '#!/bin/sh\necho ran >> "%s/ran"\nexit 3\n' "$work" > "$work/bin/python3"; chmod +x "$work/bin/python3"
for level in off "" false; do
  rm -f "$work/ran"; rm -rf "$RUNNER_TEMP"; mkdir -p "$RUNNER_TEMP"
  out=$(TELEMETRY=$level PATH="$work/bin:$PATH" bash -euo pipefail -c "$block
    telemetry selection --run-all true; telemetry_sel '{\"known_tests\": 3}' --run-all false; echo done" 2>&1)
  check "run.sh, telemetry='$level': no warning, carries on" "$out" "done"
  check "run.sh, telemetry='$level': no process" "$([ -e "$work/ran" ] && echo ran || echo none)" none
  check "run.sh, telemetry='$level': no file" "$(find "$RUNNER_TEMP" -type f | wc -l | tr -d ' ')" 0
done
out=$(TELEMETRY=on PATH="$work/bin:$PATH" bash -euo pipefail -c "$block
  telemetry selection --run-all true; echo done" 2>&1)
has "run.sh, telemetry='on': a warning" "$out" "::warning title=Auryn telemetry::telemetry: 'on' is not off, counts or dashboard"
check "run.sh, telemetry='on': nothing run" "$([ -e "$work/ran" ] && echo ran || echo none)" none
out=$(TELEMETRY=counts PATH="$work/bin:$PATH" bash -euo pipefail -c "$block
  telemetry_sel '{\"known_tests\": 3}' --run-all false; echo done" 2>&1)
has "run.sh, the emitter fails (exit 3): a warning" "$out" "telemetry skipped (exit 3); CI is unaffected"
has "run.sh, the emitter fails: the step carries on under set -e" "$out" "done"
check "run.sh, counts: the known-tests count for the check" "$(cat "$RUNNER_TEMP/auryn-telemetry-known")" 3

# ---- public repositories only, for now: a private repository with our endpoint sends nothing
echo '{"repository": {"visibility": "private", "private": true}}' > "$work/private.json"
echo '{"repository": {"visibility": "public", "private": false}}' > "$work/public.json"
rm -f "$work/ran"; rm -rf "$RUNNER_TEMP"; mkdir -p "$RUNNER_TEMP"
out=$(TELEMETRY=counts GITHUB_EVENT_PATH="$work/private.json" PATH="$work/bin:$PATH" bash -euo pipefail -c "$block
  telemetry selection --run-all true; telemetry_sel '{}' --run-all false; echo done" 2>&1)
check "run.sh, a private repository: one notice, then carries on" "$out" \
  "::notice title=Auryn telemetry::telemetry accepts public repositories only for now; skipped
done"
check "run.sh, a private repository: no process" "$([ -e "$work/ran" ] && echo ran || echo none)" none
out=$(TELEMETRY=counts GITHUB_EVENT_PATH="$work/private.json" PATH="$work/bin:$PATH" bash -euo pipefail -c "$block
  echo done" 2>&1)
check "run.sh, a private repository: the notice once per job" "$out" "done"
out=$(TELEMETRY=counts TELEMETRY_ENDPOINT="$url" GITHUB_EVENT_PATH="$work/private.json" PATH="$work/bin:$PATH" \
  bash -euo pipefail -c "$block
  telemetry selection --run-all true" 2>&1)
check "run.sh, a private repository, its own endpoint: sends" "$([ -e "$work/ran" ] && echo ran || echo none)" ran
rm -f "$work/ran"
out=$(TELEMETRY=counts GITHUB_EVENT_PATH="$work/public.json" PATH="$work/bin:$PATH" bash -euo pipefail -c "$block
  telemetry selection --run-all true" 2>&1)
check "run.sh, a public repository, our endpoint: sends" "$([ -e "$work/ran" ] && echo ran || echo none)" ran
rm -rf "$RUNNER_TEMP"; mkdir -p "$RUNNER_TEMP"; reset
out=$(GITHUB_EVENT_PATH="$work/private.json" emit --level counts selection --selection "$work/sel.json")
check "emitter, a private repository, our endpoint: one notice, exit 0" "$out" \
  "::notice title=Auryn telemetry::telemetry accepts public repositories only for now; skipped
exit=0"
check "  ... no token request, no network" "$(requests)" 0
out=$(GITHUB_EVENT_PATH="$work/private.json" emit --level counts tests --junit "$work/none.xml")
check "  ... the next step: no second notice" "$out" "exit=0"
out=$(GITHUB_EVENT_PATH="$work/private.json" emit --level counts --endpoint "$url" selection --selection "$work/sel.json")
check "emitter, a private repository, its own endpoint: sent" "$(requests)" 2

# ---- counts: one token request for the collector's origin, one event, the payload printed first
reset
out=$(GITHUB_EVENT_PATH="" emit --level counts --endpoint "$url" selection --selection "$work/sel.json" --pr 7)
has "counts: exit 0" "$out" "exit=0"
has "counts: the payload is printed" "$out" '"tests_known": 10'
hasnt "counts: no PR number" "$(cat "$work/requests.body" 2>/dev/null)" "pr_number"
has "counts: the token's audience is the endpoint's origin" "$(head -1 "$work/requests")" \
  "GET /token?api-version=2.0&audience=http%3A%2F%2F127.0.0.1%3A$(cat "$work/port") bearer req"
has "counts: the event, with the token" "$(sed -n 2p "$work/requests")" "POST /v1/logs Bearer tok"
check "counts: two requests, no retry" "$(requests)" 2

# ---- the counts' scope: the tests the action's runners recorded, never the graph's whole list
# (a suite the runners input leaves out, or tests found by name only, would inflate the skipped)
payload() { python3 "$emitter" --level counts --endpoint "$url/fail" selection --selection "$1" "${@:2}" 2>&1 |
  sed -n '/^{/,/^}/p' | python3 -c 'import json, sys; e = json.load(sys.stdin)["events"][0]
print(e.get("tests_scope"), e.get("tests_known"), e.get("tests_selected"), e.get("est_full_s"), e.get("est_selected_s"))'; }
echo '{"tests": {"flow/a.py": [], "bench/b.py::t": [], "src/x.rs::t": []}, "known_tests": 500, "selected_tests": 3,
  "time": {"timed_tests": 40, "all_s": 400, "selected_timed": 1, "selected_s": 10}}' > "$work/sel-runners.json"
check "scope: the recorded tests, not the graph's 500" "$(payload "$work/sel-runners.json" --run-all false)" "recorded 40 1 400 10"
check "scope: run-all selects every recorded test" "$(payload "$work/sel-runners.json" --run-all true)" "recorded 40 40 400 400"
echo '{"tests": {"t::a": [], "t::b": []}, "known_tests": 3729, "selected_tests": 291}' > "$work/sel-old.json"
check "scope: no timed tests (Auryn < 1.9.3): unscoped, no total" "$(payload "$work/sel-old.json" --run-all false)" "unscoped None 291 None None"
check "scope: unscoped run-all: no counts" "$(payload "$work/sel-old.json" --run-all true)" "unscoped None None None None"
check "scope: no selection at all (no recording): nothing" "$(payload /nonexistent --run-all true)" "None None None None None"
# a selected test the recording never timed (a new test) is selected all the same, its time unknown
echo '{"tests": {"t.py::new_one": []}, "known_tests": 8, "selected_tests": 1, "durations": {},
  "time": {"timed_tests": 7, "all_s": 70, "selected_timed": 0, "selected_s": 0}}' > "$work/sel-new.json"
check "scope: only untimed tests selected: 1 of 8, time unknown (never 100% saved)" \
  "$(payload "$work/sel-new.json" --run-all false)" "recorded 8 1 None None"
echo '{"tests": {"t.py::old[1]": [], "t.py::old[2]": [], "t.py::new_one": []}, "known_tests": 8, "selected_tests": 3,
  "durations": {"t.py::old": 5}, "time": {"timed_tests": 7, "all_s": 70, "selected_timed": 1, "selected_s": 5}}' > "$work/sel-mix.json"
echo '{"tests": {"app/[id]/page.test.ts": [], "app/[id]/other.test.ts": []}, "known_tests": 8, "selected_tests": 2,
  "durations": {"app/[id]/page.test.ts": 5}, "time": {"timed_tests": 7, "all_s": 70, "selected_timed": 1, "selected_s": 5}}' > "$work/sel-br.json"
echo '{"tests": {"app/[id]/t.py::case[1]": [], "app/[id]/t.py::case[2]": []}, "known_tests": 8, "selected_tests": 2,
  "durations": {"app/[id]/t.py::case": 5}, "time": {"timed_tests": 7, "all_s": 70, "selected_timed": 1, "selected_s": 5}}' > "$work/sel-br2.json"
check "scope: a test's parameters, under a bracketed path: 1 of 7" "$(payload "$work/sel-br2.json" --run-all false)" "recorded 7 1 70 5"
echo '{"tests": {"t.py::C::kind[std::string]": []}, "known_tests": 8, "selected_tests": 1,
  "durations": {"t.py::C::kind": 5}, "time": {"timed_tests": 7, "all_s": 70, "selected_timed": 1, "selected_s": 5}}' > "$work/sel-cc.json"
check "scope: parameters holding '::': 1 of 7" "$(payload "$work/sel-cc.json" --run-all false)" "recorded 7 1 70 5"
check "scope: a path's own brackets are no parameters: 2 of 8" "$(payload "$work/sel-br.json" --run-all false)" "recorded 8 2 70 5"
check "scope: a timed test (two cases) and a new one: 2 of 8" "$(payload "$work/sel-mix.json" --run-all false)" "recorded 8 2 70 5"

# ---- the post-merge check moves on only from a run past its last checked commit (a re-run of an
# older push neither checks again nor moves "last checked" back)
g="$work/hist"; mkdir -p "$g"
git -C "$g" init -q && git -C "$g" -c user.name=t -c user.email=t@t commit -q --allow-empty -m one
c1=$(git -C "$g" rev-parse HEAD)
git -C "$g" -c user.name=t -c user.email=t@t commit -q --allow-empty -m two; c2=$(git -C "$g" rev-parse HEAD)
newer() { (cd "$g" && python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import telemetry as t; print(t.newer_than(sys.argv[2] or None, sys.argv[3]))' "$here/../scripts" "$1" "$2"); }
check "check: a newer push moves on" "$(newer "$c1" "$c2")" True
check "check: a re-run of an older push doesn't" "$(newer "$c2" "$c1")" False
check "check: the same commit again doesn't" "$(newer "$c2" "$c2")" False
check "check: no checkpoint yet: it does" "$(newer "" "$c1")" True
check "check: an unknown checkpoint (a replaced history): it doesn't" "$(newer 0123456789abcdef0123456789abcdef01234567 "$c2")" False
check "report/action.yml: the check's state saved only when the check moved it" \
  "$(grep -cF "if: steps.check.outputs.updated == 'true'" "$here/../report/action.yml")" 1

# ---- failures: a warning and exit 0, in bounded time
dead=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
out=$(emit --level counts --endpoint "http://127.0.0.1:$dead" selection --selection "$work/sel.json")
has "collector down: exit 0" "$out" "exit=0"
has "collector down: a warning" "$out" "::warning title=Auryn telemetry::not sent (URLError"
reset
out=$(emit --level counts --endpoint "$url/fail" selection --selection "$work/sel.json")
has "collector answers 500: a warning, exit 0" "$out" "the collector answered 500"
check "collector answers 500: no retry" "$(grep -c "POST" "$work/requests")" 1
t0=$(date +%s)
out=$(ACTIONS_ID_TOKEN_REQUEST_URL="$url/slow/token" emit --level counts --endpoint "$url" selection --selection "$work/sel.json")
check "slow token service: done within the 2 s budget (+1)" "$(( $(date +%s) - t0 <= 3 ))" 1
has "slow token service: a warning, exit 0" "$out" "::warning title=Auryn telemetry::could not get an OIDC token (TimeoutError)"
has "  ... exit 0" "$out" "exit=0"
out=$(env -u ACTIONS_ID_TOKEN_REQUEST_URL python3 "$emitter" --level counts --endpoint "$url" selection --selection "$work/sel.json" 2>&1)
has "no OIDC token: a warning naming id-token: write" "$out" "give the job 'permissions: id-token: write'"
echo '{"pull_request": {"number": 1, "head": {"repo": {"full_name": "fork/r"}}, "base": {"repo": {"full_name": "o/r"}}}}' > "$work/fork.json"
out=$(GITHUB_EVENT_NAME=pull_request GITHUB_EVENT_PATH="$work/fork.json" env -u ACTIONS_ID_TOKEN_REQUEST_URL \
  python3 "$emitter" --level counts --endpoint "$url" selection --selection "$work/sel.json" 2>&1)
has "a fork's pull request: no token expected, one log line" "$out" "no OIDC token on a fork's pull request"
hasnt "  ... no warning" "$out" "::warning"
out=$(emit --level counts tests --no-such-flag)
has "bad arguments: a warning" "$out" "::warning title=Auryn telemetry::bad arguments"
has "  ... exit 0" "$out" "exit=0"
out=$(TELEMETRY=counts emit --level)
has "a --level with no value: a warning" "$out" "bad arguments"
has "  ... exit 0" "$out" "exit=0"
out=$(emit --level loud selection)
has "an unknown level: a warning, exit 0" "$out" "bad arguments"
# the wall-clock limit: the check's GitHub API never answers
cat > "$work/r.xml" <<'EOF'
<testsuites><testsuite name="pytest"><testcase classname="t" name="a" time="1"/></testsuite></testsuites>
EOF
echo '[{"pr": 1, "head_sha": "a", "merge_sha": "b"}]' > "$work/prs.json"
t0=$(date +%s)
out=$(GITHUB_API_URL="$url/slow" GITHUB_REPOSITORY=o/r emit --level counts --endpoint "$url" --time-limit 1 \
  check --junit "$work/r.xml" --known-tests 1 --state "$work/state.json" --prs "$work/prs.json")
check "a slow GitHub API: stopped at the time limit" "$(( $(date +%s) - t0 <= 3 ))" 1
has "  ... a warning" "$out" "over its 1 s limit"
has "  ... exit 0" "$out" "exit=0"

# ---- the tests event: none without a JUnit file (the job was cancelled, or failed before its tests)
reset
out=$(emit --level counts --endpoint "$url" tests --junit "$work/missing-*.xml")
has "tests: no JUnit file: a log line" "$out" "no JUnit file matches --junit"
check "  ... nothing sent, no token asked" "$(requests)" 0
has "  ... exit 0" "$out" "exit=0"
reset
out=$(emit --level counts --endpoint "$url" tests --junit "$work/r.xml")
has "tests: a JUnit file: sent" "$out" '"tests_run": 1'
check "  ... a token and the event" "$(requests)" 2
check "report/action.yml: no tests event or check from a cancelled job" "$(grep -c 'if: "!cancelled() && (inputs.telemetry' "$here/../report/action.yml")" 2

# ---- the run's job times (schema 2): GitHub's jobs API, every page, at dashboard only
reset
export GITHUB_REPOSITORY=o/r GITHUB_RUN_ID=7 GITHUB_RUN_ATTEMPT=2 RUNNER_NAME=me JOB_CHECK_RUN_ID=43
out=$(GITHUB_API_URL="$url" GITHUB_TOKEN=t emit --level dashboard --endpoint "$url" jobs --test-jobs 'run-tests|flow[-a-z]*|report')
has "jobs: the attempt's jobs, every page" "$(cat "$work/requests")" "GET /repos/o/r/actions/runs/7/attempts/2/jobs?per_page=100&page=2"
has "  ... sent" "$out" "sent 1 event(s)"
body=$(cat "$work/requests.body" 2>/dev/null)
has "  ... schema 2" "$body" '"intValue": "2"'
has "  ... a shard's family, split and labels" "$out" '"family": "run-tests"'
has "  ... a matrix index is a shard" "$out" '"kind": "shard"'
has "  ... one job per test file, its architecture" "$out" '"arch": "arm64"'
hasnt "  ... never the test file" "$out" "test_x.py"
hasnt "  ... nor a path inside a job's own name" "$out" "test_y"
hasnt "  ... nor a matrix value before the first space" "$out" "checkout"
has "  ... the family is what the pattern matched" "$out" '"family": "flow-queued"'
has "  ... the architecture is the job's own, not its caller's" "$out" '"arch": "arm64"'
hasnt "  ... never the caller's" "$out" '"arch": "amd64"'
check "  ... the reporting job by its check run id, only it" "$(grep -c '"self": true' <<<"$out")" 1
hasnt "  ... only the test jobs" "$out" '"family": "lint"'
has "  ... a job still running is marked" "$out" '"running": true'
check "  ... a queued job is sent unfinished, not running" "$(python3 -c 'import json,sys; t=sys.stdin.read(); b=json.loads(t[t.index("{"):t.rindex("}")+1]); print([ (j["running"], j["completed_at"]) for j in b["events"][0]["jobs"] if j["family"]=="flow-queued"])' <<<"$out")" "[(False, None)]"
has "  ... the reporting job: its time so far" "$out" '"self": true'
has "  ... exit 0" "$out" "exit=0"
ran() { python3 -c 'import json,sys; t=sys.stdin.read(); b=json.loads(t[t.index("{"):t.rindex("}")+1]); print(sorted((j["family"], j.get("tests_ran", -1)) for j in b["events"][0]["jobs"]))' <<<"$1"; }
check "  ... each finished test job: the tests its log says ran (the redirect without the token)" "$(ran "$out")" \
  "[('flow', -1), ('flow-queued', -1), ('report', -1), ('run-tests', -1), ('run-tests', -1), ('run-tests', 12), ('run-tests', 19)]"
hasnt "  ... a job not finished: no log read" "$(cat "$work/requests")" "/actions/jobs/41/logs"
hasnt "  ... a skipped or other job: no log read" "$(cat "$work/requests")" "/actions/jobs/0/logs"
reset
out=$(GITHUB_API_URL="$url/deny" GITHUB_TOKEN=t emit --level dashboard --endpoint "$url" jobs)
has "jobs: no 'actions: read': a log line" "$out" "the job needs 'actions: read'"
check "  ... nothing sent, no token asked" "$(requests)" 1
has "  ... exit 0" "$out" "exit=0"
reset
out=$(GITHUB_API_URL="$url" GITHUB_TOKEN=t emit --level counts --endpoint "$url" jobs)
has "jobs: dashboard only" "$out" "dashboard only"
check "  ... no request at all" "$(requests)" 0
reset
out=$(GITHUB_API_URL="$url" GITHUB_TOKEN="" emit --level dashboard --endpoint "$url" jobs)
has "jobs: no GitHub token: nothing sent" "$out" "no GitHub token"
t0=$(date +%s)
out=$(GITHUB_API_URL="$url/slow" GITHUB_TOKEN=t emit --level dashboard --endpoint "$url" --time-limit 2 jobs)
check "jobs: a slow GitHub API: bounded" "$(( $(date +%s) - t0 <= 3 ))" 1
has "  ... exit 0" "$out" "exit=0"
# a broad pattern: the family is never a path
reset
out=$(GITHUB_API_URL="$url" GITHUB_TOKEN=t emit --level dashboard --endpoint "$url" jobs --test-jobs '.*')
hasnt "jobs: a broad pattern never sends a path" "$out" "test_y"
hasnt "  ... nor a file" "$out" "test_x"

# no check run id: a runner name two running jobs share names neither as this job
reset
out=$(JOB_CHECK_RUN_ID="" GITHUB_API_URL="$url" GITHUB_TOKEN=t emit --level dashboard --endpoint "$url" jobs)
hasnt "jobs: an ambiguous runner name marks no job as this one" "$out" '"self": true'
has "  ... and leaves out none (empty --test-jobs: every job)" "$out" '"elapsed_s"'
hasnt "  ... with no pattern, no family at all" "$out" '"family": "run-tests"'
unset GITHUB_RUN_ID GITHUB_RUN_ATTEMPT RUNNER_NAME JOB_CHECK_RUN_ID

# ---- why every test ran: code every test depends on, or a build or dependency file. Auryn sets
# run_all_reason whenever run_all is set, so the category comes from the files (run_all_kind).
kind() { python3 -c 'import json, sys; sys.path.insert(0, sys.argv[1]); import telemetry as t; print(t.classify_reason(json.loads(sys.argv[2])))' "$here/../scripts" "$1"; }
check "run all: a workflow is a build file" "$(kind '{"run_all": [".github/workflows/ci.yml"], "run_all_reason": "x changed", "ci_workflow": [".github/workflows/ci.yml"]}')" build_file
check "run all: a lockfile and manifests are build files" "$(kind '{"run_all": ["uv.lock", "plugin/pyproject.toml", "x/plugin.json", "pkg/uv.lock (its code runs once per process)"], "run_all_reason": "x"}')" build_file
check "run all: a source file is shared code" "$(kind '{"run_all": ["uv.lock", "src/app/settings.py"], "run_all_reason": "x"}')" shared_code
check "run all: code run once per process is shared code" "$(kind '{"run_all": ["bench/run.py (its code runs once per process)"], "run_all_reason": "x"}')" shared_code
check "run all: an entry naming no file (the coverage lags) is shared code" "$(kind '{"run_all": ["(main'"'"'s coverage is newer than the code under test)"], "run_all_reason": "x"}')" shared_code
check "run all: a path holding parentheses keeps them" "$(kind '{"run_all": ["src (legacy)/settings.py (its code runs once per process)"], "run_all_reason": "x"}')" shared_code
check "run all: Tcl and C++ headers are source" "$(kind '{"run_all": ["lib/x.tcl"], "run_all_reason": "x"}')$(kind '{"run_all": ["inc/a.hxx"], "run_all_reason": "x"}')" shared_codeshared_code
check "run all: a build script is a build file" "$(kind '{"run_all": ["setup.py", "app/build.gradle.kts", "crate/build.rs"], "run_all_reason": "x"}')" build_file
check "run all: PL/SQL sources are source" "$(kind '{"run_all": ["db/proc.prc"], "run_all_reason": "x"}')" shared_code
check "run all: a runner's or bundler's config is a build file" "$(kind '{"run_all": ["jest.config.js", "web/vitest.config.ts", "karma.conf.js"], "run_all_reason": "x"}')" build_file
check "run all: a Cython include is source" "$(kind '{"run_all": ["src/common.pxi"], "run_all_reason": "x"}')" shared_code
check "run all: a folder in parentheses is still a path" "$(kind '{"run_all": ["(legacy)/uv.lock", "(legacy)/uv.lock (its code runs once per process)"], "run_all_reason": "x"}')" build_file
check "run all: none" "$(kind '{"run_all": [], "known_tests": 0}')" no_recording
check "run.sh leaves the category to telemetry.py" "$(grep -c "why_kind=shared_code" "$here/../scripts/run.sh")" 0

# ---- the action's own steps: every telemetry step runs only at counts or dashboard
gate="inputs.telemetry == 'counts' || inputs.telemetry == 'dashboard'"
check "action.yml: no step gated on != 'off'" "$(grep -c "telemetry != 'off'" "$here/../action.yml" "$here/../report/action.yml" | awk -F: '{s+=$2} END {print s}')" 0
check "action.yml: the selection upload is gated" "$(grep -cF "$gate" "$here/../action.yml")" 1
check "report/action.yml: the tests event and the check's state are gated" "$(grep -cF "$gate" "$here/../report/action.yml")" 2
check "report/action.yml: the job times only at dashboard" "$(grep -cF "if: inputs.telemetry == 'dashboard' && inputs.test-jobs != ''" "$here/../report/action.yml")" 1

[ "$fails" = 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }

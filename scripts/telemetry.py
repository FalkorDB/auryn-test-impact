#!/usr/bin/env python3
"""Opt-in telemetry for the Auryn test-impact action (ADR 0010). Standard library only.

One file in two places: emitter/auryn_tia_telemetry.py in the collector's repository (the source)
and scripts/telemetry.py in the auryn-test-impact action (a copy, unchanged).

Four events, one per step, each sent as one OTLP/HTTP log record (JSON):

  selection   after the action selects:  python3 auryn_tia_telemetry.py selection --selection sel.json ...
  tests       the report step (JUnit):   python3 auryn_tia_telemetry.py tests --junit 'reports/*.xml' ...
  check       post-merge safety check:   python3 auryn_tia_telemetry.py check --junit ... --state ...
  jobs        the report step, after the test jobs (schema 2, dashboard only): the run's test jobs
              and their times from GitHub's API (the job needs `actions: read`):
                                         python3 auryn_tia_telemetry.py jobs --test-jobs '^run-tests'

Rules it keeps, whatever happens:
  - nothing is sent unless --level is counts or dashboard;
  - our collector takes public repositories only for now: from any other, with the default endpoint,
    nothing is sent (no token request) and one notice per job says so;
  - no OIDC token (a fork's pull request, or no `id-token: write`) = nothing sent, one log line;
  - one attempt, 2 seconds in all including the token request, no retries;
  - a wall-clock limit for the whole command (--time-limit; 15 s, 30 s for tests, 120 s for check);
  - the payload is printed to the job log before it is sent;
  - the exit code is always 0: telemetry never fails or changes a CI run. A failure is a warning.
Never sent: source, file paths, function names, branch names, commit messages, people's names,
logins or emails. Test ids leave only inside a miss record, only at `dashboard`, and without their
parameter labels.
"""
from __future__ import annotations

import argparse
import contextlib
import glob
import json
import os
import re
import signal
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
import xml.etree.ElementTree as ET
from datetime import datetime, timezone

SCHEMA = 2   # 2: the jobs event
BUDGET_S = 2.0
JOBS_BUDGET_S = 10.0   # listing the run's jobs from GitHub's API (several pages for a large run)
MAX_JOBS = 3000
DEFAULT_ENDPOINT = "https://tia-telemetry.falkordb.com"   # placeholder until the collector is up
EMITTER_VERSION = "0.3.0"

# ---- author type (ADR 0010, section 8). Versioned: a change here is a new marker-list version.
MARKERS_VERSION = 1
AGENT_LOGINS = {"copilot", "copilot-swe-agent[bot]", "devin-ai-integration[bot]",
                "chatgpt-codex-connector[bot]", "codex[bot]", "cursor[bot]", "claude[bot]",
                "google-labs-jules[bot]", "openhands-agent[bot]", "sweep-ai[bot]"}
AGENT_TRAILERS = re.compile(r"^co-authored-by:\s*(copilot|claude|codex|cursor agent|devin|jules|aider|openhands)\b",
                            re.I | re.M)
AGENT_BRANCHES = ("copilot/", "codex/", "claude/", "cursor/", "devin/", "jules/")
BOT_LOGINS = {"dependabot[bot]", "renovate[bot]", "pre-commit-ci[bot]", "github-actions[bot]"}

RUN_ALL_REASONS = ("build_file", "shared_code", "reach_threshold", "no_recording", "list_too_long",
                   "full_recording", "workflow_rule", "graph_unloadable", "graph_commit_gone",
                   "graph_commit_unknown", "selection_timeout")


def log(msg: str):
    print(f"Auryn telemetry: {msg}", flush=True)


def warn(msg: str):
    """A failure: a warning annotation on the run, never an error."""
    print(f"::warning title=Auryn telemetry::{msg.replace('%', '%25')}; CI is unaffected", flush=True)


def _origin(url: str) -> str:
    u = urllib.parse.urlparse(url or "")
    return f"{u.scheme}://{u.netloc}".lower()


def public_only_skip(endpoint: str) -> bool:
    """Our collector takes public repositories only, for now (phase 1). From a private or internal
    repository, with our endpoint, send nothing: one notice per job, no token request, no network.
    Your own endpoint (telemetry-endpoint) takes any repository."""
    if not endpoint or _origin(endpoint) != _origin(DEFAULT_ENDPOINT):
        return False
    repo = event_payload().get("repository") or {}
    vis = repo.get("visibility") or {True: "private", False: "public"}.get(repo.get("private"))
    if vis in (None, "public"):        # unknown (not a GitHub run): the collector decides
        return False
    mark = os.path.join(os.environ.get("RUNNER_TEMP") or "/tmp", "auryn-telemetry-public-only")
    if not os.path.exists(mark):
        print("::notice title=Auryn telemetry::telemetry accepts public repositories only for now; skipped",
              flush=True)
        try:
            open(mark, "w").close()
        except OSError:
            pass
    return True


def fork_pr() -> bool:
    """A pull request from a fork: GitHub gives it no OIDC token, so no token is expected."""
    pr = event_payload().get("pull_request") or {}
    head = ((pr.get("head") or {}).get("repo") or {}).get("full_name")
    return bool(head) and head != ((pr.get("base") or {}).get("repo") or {}).get("full_name")


def now_iso() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def env_list(v: str | None) -> list[str]:
    return sorted({x for x in re.split(r"[\s,.]+", v or "") if x})


# ---------------------------------------------------------------------------- common fields

def common(event: str, args) -> dict:
    return {
        "schema": SCHEMA, "event": event, "time": now_iso(),
        "action_version": os.environ.get("AURYN_ACTION_VERSION") or None,
        "auryn_version": os.environ.get("AURYN_VERSION") or None,
        "ci_event": os.environ.get("GITHUB_EVENT_NAME") or None,
        "platform": "github",
        "languages": env_list(os.environ.get("AURYN_LANGUAGES")),
        "runners": env_list(os.environ.get("AURYN_RUNNERS")),
        "run_nonce": run_nonce(create=(event == "auryn.tia.selection")),
        "listed": True if getattr(args, "public", False) else None,
    }


def nonce_path() -> str:
    return os.path.join(os.environ.get("RUNNER_TEMP") or "/tmp", "auryn-telemetry-nonce")


def run_nonce(create: bool) -> str:
    """The random id that joins one job's selection and tests events. The main step writes it."""
    p = nonce_path()
    if not create and os.path.exists(p):
        return open(p).read().strip()
    n = str(uuid.uuid4())
    try:
        with open(p, "w") as f:
            f.write(n)
    except OSError:
        pass
    return n


def event_payload() -> dict:
    p = os.environ.get("GITHUB_EVENT_PATH")
    try:
        return json.load(open(p)) if p else {}
    except (OSError, ValueError):
        return {}


def author_type(ev: dict, head_sha: str | None = None) -> str:
    pr = ev.get("pull_request") or {}
    user = pr.get("user") or {}
    login = (user.get("login") or "").lower()
    if login in BOT_LOGINS:
        return "bot"
    if login in AGENT_LOGINS:
        return "agent"
    if (pr.get("head") or {}).get("ref", "").lower().startswith(AGENT_BRANCHES):
        return "agent"
    sha = head_sha or (pr.get("head") or {}).get("sha")
    if sha:
        try:
            body = subprocess.run(["git", "log", "-1", "--format=%B", sha], capture_output=True,
                                  text=True, timeout=5).stdout
            if AGENT_TRAILERS.search(body):
                return "agent"
        except (OSError, subprocess.SubprocessError):
            pass
    if user.get("type") == "Bot":
        return "bot"
    return "person"


# ---------------------------------------------------------------------------- selection

def selection_event(sel: dict | None, args) -> dict:
    """The selection event from `auryn tests-for --json` output and what run.sh decided."""
    sel = sel or {}
    e = common("auryn.tia.selection", args)
    tests = sel.get("tests") or {}
    run_all = bool(args.run_all) if args.run_all is not None else bool(sel.get("run_all"))
    t = sel.get("time") or {}
    known, picked, scope = scoped_counts(sel, t)
    durations = sel.get("durations") or {}
    est_full = t.get("all_s")
    est_sel = t.get("selected_s")
    if est_sel is None and durations and tests:
        est_sel = sum(v for k, v in durations.items() if k in tests)
    if not run_all and picked and not t.get("selected_timed"):
        # every selected test is one the recording never timed: the selection's time is unknown, and a
        # recorded time of 0 would read as everything saved
        est_full = est_sel = None
    reason = args.reason_kind if run_all else None
    if run_all and reason not in RUN_ALL_REASONS:
        reason = classify_reason(sel)
    e.update({
        "tests_scope": scope,
        "tests_known": known, "tests_selected": known if run_all else picked,
        "run_all": run_all, "run_all_reason": reason,
        "est_full_s": est_full, "est_selected_s": est_full if run_all else est_sel,
        "selection_s": args.selection_seconds, "recording_s": args.recording_seconds,
        "graph_nodes": args.graph_nodes, "graph_edges": args.graph_edges,
        "changed_functions": len(sel["changed"]) if isinstance(sel.get("changed"), list) else sel.get("changed"),
        "uncovered_changed_functions": (len(sel["uncovered"]) if isinstance(sel.get("uncovered"), list)
                                        else sel.get("uncovered")),
    })
    ev = event_payload()
    pr = (ev.get("pull_request") or {}).get("number") or args.pr
    if pr:
        e["pr_number"] = int(pr)
        e["author_type"] = args.author_type or author_type(ev, os.environ.get("PR_HEAD_SHA"))
    return e


def scoped_counts(sel: dict, t: dict) -> tuple[int | None, int | None, str | None]:
    """(tests known, tests selected, scope) for the tests the selection's savings are measured on.

    Auryn's known_tests counts every test the graph knows, those no runner of this action records
    as well (a suite the `runners` input leaves out, a test found by its name only): the workflow
    never runs them from this selection, and counting them would inflate the tests skipped. The
    tests the recording timed (Auryn 1.9.3+: time.timed_tests, time.selected_timed) are the ones the
    action's runners ran, the same tests est_full_s / est_selected_s sum: scope "recorded". Without
    them the scope is unknown: scope "unscoped", no total (so no skipped count), the raw selection."""
    picked = sel.get("selected_tests")
    if picked is None and sel:
        picked = len(sel.get("tests") or {})
    timed, chosen = t.get("timed_tests"), t.get("selected_timed")
    if isinstance(timed, int) and isinstance(chosen, int) and timed > 0:
        # a selected test the recording never timed (a new test, say) still runs: its time is unknown,
        # never zero, and it counts as selected (and known) all the same
        new = untimed_selected(sel) or 0   # without durations (an older Auryn) they can't be told apart
        return timed + new, chosen + new, "recorded"
    if not sel:
        return None, None, None
    return None, picked, "unscoped"


def untimed_selected(sel: dict) -> int | None:
    """How many selected tests the recording never timed (whole tests, as `durations` keys them; a test
    file selected as a whole and timed covers its tests). None without `durations` (Auryn < 1.9.3)."""
    durations = sel.get("durations")
    if not isinstance(durations, dict) or sel.get("run_all"):
        return None if not isinstance(durations, dict) else 0
    # a test case's parameters ("t.py::name[1]") are one test; a path's own brackets ("app/[id]/x.ts")
    # are not parameters, so only the last "::" part loses them
    bare = set()
    for k in sel.get("tests") or {}:   # the file is before the first "::"; parameters may hold "::"
        path, sep, name = k.partition("::")
        bare.add(f"{path}::{re.sub(r'[[].*$', '', name)}" if sep else k)
    return sum(1 for b in bare if b not in durations and b.split("::", 1)[0] not in durations)


# A source file of a language Auryn parses: a change to one that needs every test is code every
# test depends on (`shared_code`); any other path there (a workflow, a lockfile, a manifest, a
# plugin's config) is a build or dependency file (`build_file`).
_SOURCE = re.compile(r"\.(py|pyx|pxd|pxi|js|jsx|mjs|cjs|ts|tsx|mts|cts|go|rs|java|kt|kts|scala|cs|fs|vb|c|h|cc|cpp|cxx|c\+\+"
                     r"|hpp|hh|hxx|h\+\+|ipp|tpp|inl|cu|cuh|m|mm|rb|php|swift|jl|lean|tcl|sh|bash|sql|pls|pkb|pks|prc|fnc|trg|tps|tpb|plb|pck|pkg)$",
                     re.IGNORECASE)
# a build script, whatever its suffix: how the project builds or installs, not code its tests run
# (a test runner's or bundler's config too: `jest.config.js`, `vitest.config.ts`, `karma.conf.js`)
_BUILD_SCRIPT = re.compile(r"(^|/)(setup\.py|noxfile\.py|build\.rs|[^/]*\.gradle\.kts|conanfile\.py"
                           r"|[^/]+\.(config|conf)\.[cm]?[jt]s|[Gg]runtfile\.[cm]?[jt]s|gulpfile\.[cm]?[jt]s)$", re.IGNORECASE)
_ANNOTATION = re.compile(r" \([^()]*\)$")  # tests-for's note after a path: "x.py (its code runs once per process)"


def run_all_kind(sel: dict) -> str:
    """Why `tests-for` needs every test, from its run_all entries: `shared_code` when one is
    source code (a file whose code every test runs, a module loaded once per process) or names no
    file (`(the coverage is of ...)`: code no recorded test runs), else `build_file` (a workflow,
    a lockfile, a manifest, a build script). Auryn sets run_all_reason whenever run_all is set, so
    it can't tell them apart."""
    for entry in sel.get("run_all") or ():
        entry = str(entry)
        if re.fullmatch(r"\([^()]*\)", entry):  # a whole diagnostic, not a path whose folder is `(legacy)/`
            return "shared_code"
        path = _ANNOTATION.sub("", entry)
        if _SOURCE.search(path) and not _BUILD_SCRIPT.search(path) and path not in (sel.get("ci_workflow") or ()):
            return "shared_code"
    return "build_file"


def classify_reason(sel: dict) -> str | None:
    """run.sh knows the category; this is the fallback from the tests-for JSON alone."""
    if sel.get("run_all"):
        return run_all_kind(sel)
    if not sel.get("known_tests"):
        return "no_recording"
    return "reach_threshold"


def write_artifact(sel: dict | None, args):
    """The selection a later post-merge check reads: uploaded as auryn-tia-selection-<pr>, 30 days."""
    sel = sel or {}
    out = {
        "schema": SCHEMA, "pr": args.pr or (event_payload().get("pull_request") or {}).get("number"),
        "head_sha": os.environ.get("PR_HEAD_SHA") or os.environ.get("GITHUB_SHA"),
        "graph_commit": args.graph_commit, "run_all": bool(args.run_all),
        "selected": sorted((sel.get("tests") or {}).keys()),
        "known": read_lines(args.known_file) if args.known_file else None,
        "failing": read_lines(args.failing_file) if args.failing_file else [],
        "time": now_iso(),
    }
    os.makedirs(args.artifact_dir, exist_ok=True)
    with open(os.path.join(args.artifact_dir, "selection.json"), "w") as f:
        json.dump(out, f)
    log(f"selection kept for the post-merge check: {args.artifact_dir}/selection.json")


def read_lines(p: str) -> list[str]:
    try:
        return [x.strip() for x in open(p) if x.strip()]
    except OSError:
        return []


# ---------------------------------------------------------------------------- JUnit -> Auryn test ids
#
# Auryn's test ids, by runner (packages/core/.../test_collect.py):
#   pytest   path/test_x.py::Class::test_y          go       pkg/dir::TestX ('.::TestX' at the root)
#   cargo    src/file.rs::inline_mod::name          jest / vitest   path/to/x.test.ts (a file)
#   dotnet   path/File.cs::Class (::Outer::Inner)   maven / gradle  path/X.java::Class::method
# A JUnit file names a test differently for each runner; each matcher maps a <testcase> to the one
# known id it is, or to nothing when that is unsure (a miss is never guessed).

JS_EXT = (".js", ".jsx", ".ts", ".tsx", ".mjs", ".cjs", ".mts", ".cts")
JVM_EXT = (".java", ".kt", ".groovy", ".scala")
RUNNERS_JUNIT = ("auto", "pytest", "go", "cargo", "nextest", "jest", "vitest", "dotnet", "maven", "gradle")


def _num(v) -> float:
    try:
        return float(v)
    except (TypeError, ValueError):
        return 0.0


def _dialect(root, path: str) -> str:
    """Which runner wrote this JUnit file, from its own shape."""
    suites = [root] if root.tag == "testsuite" else list(root.iter("testsuite"))
    cases = list(root.iter("testcase"))
    first = cases[0] if cases else None
    cls = (first.get("classname") or "") if first is not None else ""
    if root.get("name") == "nextest-run":
        return "nextest"
    if any(s.get("name") == "test" and s.get("package") == "test" for s in suites):
        return "cargo"                                    # libtest --format junit
    if any(p.get("name") == "go.version" for p in root.iter("property")):
        return "go"
    if any((s.get("name") or "").endswith((".dll", ".exe")) for s in suites):
        return "dotnet"
    if any(s.get("name") == "pytest" for s in suites):
        return "pytest"
    if first is not None and (first.get("file") or "").endswith(JS_EXT):
        return "jest"
    if cls.endswith(JS_EXT):
        return "vitest"
    if os.path.basename(path).startswith("TEST-") or any(
            (p.get("name") or "").startswith("java.") for p in root.iter("property")):
        return "maven"
    if first is not None and cls and "." in cls and " " not in cls:
        return "pytest"
    return "unknown"


def junit_cases(pattern: str, runner: str = "auto") -> list[dict]:
    """Every <testcase> of the JUnit files: names, outcome, and the runner that wrote it."""
    out = []
    for path in sorted(set(glob.glob(pattern, recursive=True))):
        try:
            with open(path, "rb") as f:
                raw = f.read()
            # libtest writes one XML document per test binary into the same stream
            docs = [d for d in re.split(rb"(?=<\?xml )", raw) if d.strip()] if raw.count(b"<?xml ") > 1 else [raw]
            roots = [ET.fromstring(d) for d in docs]
        except (ET.ParseError, OSError):
            log(f"unreadable JUnit file skipped: {os.path.basename(path)}")
            continue
        for root in roots:
            out += _cases_of(root, path, runner)
    return out


def _cases_of(root, path: str, runner: str) -> list[dict]:
    out = []
    kind = runner if runner and runner != "auto" else _dialect(root, path)
    if kind == "cargo" and root.get("name") == "nextest-run":
        kind = "nextest"
    for tc in root.iter("testcase"):
        kids = {c.tag for c in tc}
        failed = bool(kids & {"failure", "error"})
        out.append({
            "runner": kind, "classname": tc.get("classname") or "", "name": tc.get("name") or "",
            "file": tc.get("file") or "", "failed": failed,
            "rerun_failed": failed and bool(kids & {"rerunFailure", "rerunError"}),
            "skipped": "skipped" in kids, "time": _num(tc.get("time")),
        })
    return out


def _strip_param(name: str) -> str:
    return name.split("[", 1)[0]


def junit_key(classname: str, name: str, file: str | None = None) -> str:
    """pytest: dotted module/class path + '::' + test name without parameters."""
    cls = classname.replace("/", ".").replace("::", ".")
    if cls.endswith(".py"):
        cls = cls[:-3]
    return f"{cls}::{_strip_param(name)}"


def id_key(test_id: str) -> str:
    """The same key from a pytest id: 'tests/a/test_b.py::TestC::test_d[x]' -> 'tests.a.test_b.TestC::test_d'."""
    parts = test_id.split("::")
    if len(parts) == 1:
        return junit_key("", parts[0])
    path = parts[0][:-3] if parts[0].endswith(".py") else parts[0]
    return junit_key(".".join([path.replace("/", ".")] + parts[1:-1]), parts[-1])


def _segs(p: str) -> list[str]:
    return [s for s in p.replace("\\", "/").split("/") if s and s != "."]


def _suffix_len(a: list[str], b: list[str]) -> int:
    n = 0
    while n < len(a) and n < len(b) and a[-1 - n] == b[-1 - n]:
        n += 1
    return n


def _unique(cands: list[tuple[int, str]]) -> str | None:
    """The best-scored id when it is the only one with that score."""
    if not cands:
        return None
    best = max(s for s, _ in cands)
    top = {i for s, i in cands if s == best}
    return next(iter(top)) if len(top) == 1 else None


def _rust_shape(test_id: str):
    """('lib' | 'test:<name>' | 'bin:<name>', crate dir, modules, test name) of a cargo id."""
    parts = test_id.split("::")
    if len(parts) < 2:
        return None
    segs, inline, name = _segs(parts[0]), parts[1:-1], parts[-1]
    if "tests" in segs:                                  # an integration test target
        k = len(segs) - 1 - segs[::-1].index("tests")
        rest = segs[k + 1:]
        stem = rest[0][:-3] if len(rest) == 1 else rest[0]
        return f"test:{stem}", "/".join(segs[:k]), tuple(inline), name
    if "src" not in segs:
        return None
    k = len(segs) - 1 - segs[::-1].index("src")
    crate, rest = "/".join(segs[:k]), segs[k + 1:]
    kind = "lib"
    if rest[:1] == ["bin"]:
        kind, rest = f"bin:{rest[1][:-3] if len(rest) == 2 else rest[1]}", []
    elif rest == ["main.rs"]:
        kind, rest = "bin:main", []
    mods = []
    if rest and rest[-1] not in ("lib.rs", "main.rs"):
        mods = rest[:-1] + ([] if rest[-1] == "mod.rs" else [rest[-1][:-3]])
    return kind, crate, tuple(mods) + tuple(inline), name


def go_modules(repo_root: str) -> dict[str, str]:
    """{module path: its folder, repository-relative} from the checkout's go.mod files."""
    out = {}
    for dirpath, dirs, files in os.walk(repo_root):
        dirs[:] = [d for d in dirs if not d.startswith(".") and d not in ("vendor", "node_modules", "testdata")]
        if "go.mod" in files:
            try:
                with open(os.path.join(dirpath, "go.mod"), errors="replace") as f:
                    m = re.search(r"^\s*module\s+(\S+)", f.read(), re.M)
            except OSError:
                continue
            if m:
                rel = os.path.relpath(dirpath, repo_root).replace(os.sep, "/")
                out[m.group(1).strip('"')] = "" if rel == "." else rel
    return out


class Matcher:
    """Maps JUnit testcases to the graph's known test ids."""

    def __init__(self, known, repo_root: str | None = None):
        self.known = sorted(set(known))
        self.go_modules = go_modules(repo_root) if repo_root else {}
        self.by_last: dict[str, list[str]] = {}
        for t in self.known:
            self.by_last.setdefault(t.split("::")[-1], []).append(t)
        self.py: dict[str, list[str]] = {}
        for t in self.known:
            self.py.setdefault(id_key(t), []).append(t)

    def match(self, c: dict) -> str | None:
        fn = getattr(self, "_" + c["runner"], None)
        return fn(c) if fn else (self._pytest(c) or self._maven(c))

    def _pytest(self, c):
        cands = self.py.get(junit_key(c["classname"], c["name"]), [])
        exact = [t for t in cands if t.endswith("::" + c["name"])]   # the same parameters
        # else only a whole-test id (no parameters) may stand for a case: never another case
        cands = exact or [t for t in cands if "[" not in t.rsplit("::", 1)[-1]]
        return cands[0] if len(cands) == 1 else None

    def _go(self, c):
        """gotestsum / go-junit-report: classname = the import path, name = Test[/subtest]."""
        name = c["name"].split("/", 1)[0]               # a subtest belongs to its test
        imp = c["classname"]
        mods = [m for m in self.go_modules if imp == m or imp.startswith(m + "/")]
        if mods:                                         # the import path -> its folder, exactly
            m = max(mods, key=len)
            d = "/".join(_segs(self.go_modules[m] + "/" + imp[len(m):])) or "."
            t = f"{d}::{name}"
            return t if t in self.known else None
        pkg, cands = _segs(imp), []                      # no go.mod at hand: by the path's end
        for t in self.by_last.get(name, []):
            d = _segs(t.split("::", 1)[0])
            if d and _suffix_len(d, pkg) == len(d):
                cands.append((len(d), t))
        return _unique(cands)

    def _nextest(self, c):
        """nextest: classname = the binary id (`crate`, `crate::bin/x`, `crate::<test target>`)."""
        crate, _, target = c["classname"].partition("::")
        kind = "lib" if not target else f"bin:{target[4:]}" if target.startswith("bin/") else f"test:{target}"
        if kind == f"bin:{crate}":
            kind = "bin:main"
        return self._rust(c["name"].split("::"), crate, kind)

    def _cargo(self, c):
        """libtest --format junit (one document per test binary, no binary named): a unit test's
        classname is its module path (`crate` at the top), an integration test's is `integration`."""
        cls, name = c["classname"], c["name"]
        if cls == "integration":
            return self._rust(name.split("::"), "", "test:")
        return self._rust(([] if cls == "crate" else cls.split("::")) + [name], "", "unit")

    def _rust(self, path, crate, kind):
        mods, test = tuple(path[:-1]), path[-1]
        cands = []
        for t in self.by_last.get(test, []):
            shape = _rust_shape(t)
            if not shape or shape[2] != mods:
                continue
            if kind == "unit" and shape[0].startswith("test:") or kind not in ("unit", None) and not (
                    shape[0] == kind or kind.endswith(":") and shape[0].startswith(kind)):
                continue
            here = shape[1].split("/")[-1].replace("-", "_") if shape[1] else ""
            cands.append((int(bool(crate) and here == crate.replace("-", "_")), t))
        return _unique(cands)

    def _js_file(self, f: str):
        f = "/".join(_segs(f))
        cands = [(0, t) for t in self.known if "::" not in t and f and
                 (t == f or t.endswith("/" + f) or f.endswith("/" + t))]
        return _unique(cands)

    def _jest(self, c):
        """jest-junit names a file only with `addFileAttribute` (or a `{filepath}` class template)."""
        f = c["file"] or (c["classname"] if c["classname"].endswith(JS_EXT) else "")
        return self._js_file(f) if f else None

    def _vitest(self, c):
        return self._js_file(c["file"] or c["classname"])

    def _dotnet(self, c):
        dotted = c["classname"].split("(")[0]
        ns, _, cls = dotted.rpartition(".")
        classes = tuple(cls.replace("/", "+").split("+"))
        cands = []
        for t in self.known:
            parts = t.split("::")
            if tuple(parts[1:]) == classes and parts[0].endswith(".cs"):
                words = {w for seg in _segs(parts[0])[:-1] for w in seg.split(".")}
                cands.append((sum(w in words for w in ns.split(".")), t))   # namespace vs folders
        return _unique(cands)

    def _maven(self, c):
        dotted = c["classname"]
        pkg, _, cls = dotted.rpartition(".")
        classes = cls.split("$")
        method = re.split(r"[(\[]", c["name"], maxsplit=1)[0].strip()
        want = tuple(classes + [method])
        cands = []
        for t in self.by_last.get(method, []):
            parts = t.split("::")
            if tuple(parts[1:]) != want or not parts[0].endswith(JVM_EXT):
                continue
            d = _segs(parts[0])
            stem = d[-1].rsplit(".", 1)[0]
            cands.append((_suffix_len(d[:-1], pkg.split(".")) + (stem == classes[0]), t))
        return _unique(cands)

    _gradle = _maven

    def result(self, cases: list[dict]) -> dict:
        """The full-suite result as graph ids. A dotnet class fails when any of its methods does."""
        run = [c for c in cases if not c["skipped"]]
        failed, again, passed, unmatched = set(), set(), set(), 0
        for c in run:
            t = self.match(c)
            if t is None:
                unmatched += c["failed"]
                continue
            if c["failed"]:
                failed.add(t)
                if c["rerun_failed"]:
                    again.add(t)
            else:
                passed.add(t)
        passed -= failed
        return {"failed": sorted(failed), "rerun_failed": sorted(again), "passed": sorted(passed),
                "count": len(run), "unmatched_failures": unmatched}


def tests_event(cases: list[dict], args) -> dict:
    e = common("auryn.tia.tests", args)
    ran = [c for c in cases if not c["skipped"]]
    step = args.test_step_seconds
    if step is None and args.step_start:
        step = max(0.0, time.time() - float(args.step_start))
    wall = args.job_wall_seconds
    if wall is None and args.job_start:
        wall = max(0.0, time.time() - float(args.job_start))
    e.update({"tests_run": len(ran), "tests_failed": sum(c["failed"] for c in ran),
              "test_step_s": round(step, 1) if step is not None else None,
              "job_wall_s": round(wall, 1) if wall is not None else None,
              "setup_s": args.setup_seconds, "workers": args.workers})
    return e


# ---------------------------------------------------------------------------- the run's jobs

ARCH = re.compile(r"\b(amd64|arm64|x86_64|aarch64)\b")


def job_shape(name: str, pattern: str = "") -> dict:
    """What the collector needs of a job's name, and no more. Its family: the text your --test-jobs
    pattern matched (after any reusable-workflow prefix, up to the first space or bracket: `run-tests`), never
    the rest of the name; with no pattern, none. How it splits the tests (`file`: one job per test
    file; `shard`: "shard 2/4" or a matrix index "(2)"; else `single`) and its architecture, from the
    job's own name (not the calling workflow's). Name the family in --test-jobs, not what follows it
    (`^run-tests`, not `^run-tests.*`): a family that looks like a path or file name is never sent."""
    own = name.split(" / ")[-1]
    kind = ("file" if re.search(r"\btests?/\S", own) or re.search(r"\.(py|rs|go|js|ts|java|rb|cs)\b", own)
            else "shard" if re.search(r"\bshard \d+/\d+", own) or re.search(r" \(\d+\)$", own) else "single")
    arch = ARCH.findall(own)
    m = re.search(pattern, name) if pattern else None
    family = re.split(r"[\s\[(]", m.group(0).split(" / ")[-1])[0][:64] if m else ""   # to a space or bracket
    if re.search(r"[/\\.:]", family):   # a path or file name (a broad pattern matched past the family): none
        family = ""
    return {"family": family, "kind": kind, "arch": arch[0] if arch else ""}


# ---- what a test job ran, from its log: the test runners' own summary lines, counted (never a name)
LOGS_BUDGET_S = 30.0         # reading the test jobs' logs, all of them (a job past it gets no count)
MAX_LOGS = 300               # logs read at most (one job per test file runs: the rest get no count)
MAX_LOG_BYTES = 32 << 20     # one job's log read at most; a longer one gets no count
STAMP = re.compile(r"^\ufeff?\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d+)?Z ?")
ANSI = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]")
# pytest's summary line: "== 3 failed, 19 passed, 2 skipped, 5 deselected, 1 warning in 12.34s (0:00:12) =="
PYTEST = re.compile(r"^=*\s*((?:\d+ [a-z]+(?:, )?)+) in \d+(?:\.\d+)?s(?: \([\d:.]+\))?\s*=*$")
PYTEST_RAN = {"passed", "failed", "skipped", "xfailed", "xpassed", "error", "errors"}
PYTEST_NONE = re.compile(r"^=*\s*no tests ran in \d+(?:\.\d+)?s\s*=*$")
LIBTEST = re.compile(r"^test result: \w+\. (\d+) passed; (\d+) failed; (\d+) ignored;")
JEST = re.compile(r"^Tests:\s+.*?(\d+) total$")
VITEST = re.compile(r"^\s*Tests\s+.*\((\d+)\)$")
GO = re.compile(r"^\s*--- (?:PASS|FAIL|SKIP): ")
DOTNET = re.compile(r"(?:Passed|Failed)!\s+-\s+Failed:\s+\d+, Passed:\s+\d+, Skipped:\s+\d+, Total:\s+(\d+)")
MAVEN = re.compile(r"^\[(?:INFO|ERROR|WARNING)\] Tests run: (\d+), Failures: \d+, Errors: \d+, Skipped: \d+$")


def tests_ran(lines) -> int | None:
    """The tests a job's log says its test runners ran (passed, failed, skipped), summed over every
    summary line (a job may run the runner several times: once per file, say). None: no summary seen."""
    total, seen = 0, False
    for raw in lines:
        line = ANSI.sub("", STAMP.sub("", raw.rstrip("\r\n")))
        m = PYTEST.match(line)
        if m:
            parts = [p.split(" ", 1) for p in m.group(1).rstrip(", ").split(", ")]
            if any(w in PYTEST_RAN or w in ("deselected", "warning", "warnings", "rerun") for _, w in parts):
                total += sum(int(n) for n, w in parts if w in PYTEST_RAN)
                seen = True
            continue
        if PYTEST_NONE.match(line):
            seen = True
            continue
        m = LIBTEST.match(line)
        if m:
            total, seen = total + sum(int(x) for x in m.groups()), True
            continue
        m = JEST.match(line) or VITEST.match(line) or DOTNET.search(line) or MAVEN.match(line)
        if m:
            total, seen = total + int(m.group(1)), True
            continue
        if GO.match(line):
            total, seen = total + 1, True
    return total if seen else None


def job_log_count(job_id, token: str, deadline: float) -> int | None:
    """tests_ran of one finished job's log (GitHub's API, `actions: read`): None when it can't say."""
    repo = os.environ.get("GITHUB_REPOSITORY", "")
    left = deadline - time.monotonic()
    if left <= 0.05 or not repo:
        return None
    req = urllib.request.Request(os.environ.get("GITHUB_API_URL", "https://api.github.com")
                                 + f"/repos/{repo}/actions/jobs/{int(job_id)}/logs",
                                 headers={"Authorization": f"Bearer {token}", "Accept": "application/vnd.github+json"})
    req.deadline = deadline
    try:
        with urllib.request.build_opener(_NoAuthRedirect).open(req, timeout=left) as r:
            parts, size = [], 0
            sock = getattr(getattr(getattr(r, "fp", None), "raw", None), "_sock", None)
            while True:
                left = deadline - time.monotonic()
                if left <= 0:
                    return None
                if sock is not None:   # as _read: each wait is bounded by the time left, not a trickle
                    with contextlib.suppress(OSError):   # (the body may already be buffered, its socket closed)
                        sock.settimeout(max(0.05, left))
                chunk = r.read1(1 << 16) if hasattr(r, "read1") else r.read(1 << 16)
                if not chunk:
                    break
                size += len(chunk)
                if size > MAX_LOG_BYTES:
                    return None
                parts.append(chunk)
    except Exception:  # noqa: BLE001 - no count, never an error
        return None
    return tests_ran(b"".join(parts).decode("utf-8", "replace").splitlines())


def log_counts(jobs: list[dict], pattern: str, token: str, deadline: float) -> dict:
    """{job id: tests its log says it ran} for the finished test jobs (names matching `pattern`) that
    ran (not skipped), at most MAX_LOGS, by `deadline`. A job whose log shows no summary is left out."""
    out, n = {}, 0
    for j in jobs:
        if j.get("id") is None or j.get("status") != "completed" or j.get("conclusion") in ("skipped", None):
            continue
        if pattern and not re.search(pattern, j.get("name") or ""):
            continue
        if n >= MAX_LOGS or time.monotonic() >= deadline:
            break
        n += 1
        c = job_log_count(j.get("id"), token, deadline)
        if c is not None:
            out[j.get("id")] = c
    return out


def run_jobs(token: str, deadline: float) -> list[dict]:
    """Every job of this run attempt, all pages (GitHub's API, the job's token with `actions: read`)."""
    repo, run, attempt = (os.environ.get(k, "") for k in ("GITHUB_REPOSITORY", "GITHUB_RUN_ID", "GITHUB_RUN_ATTEMPT"))
    if not (repo and run):
        raise RuntimeError("not a GitHub Actions run")
    jobs, page = [], 1
    while True:
        if len(jobs) >= MAX_JOBS:   # never a part of the run: the timings would be wrong
            raise ValueError(f"over {MAX_JOBS} jobs")
        left = deadline - time.monotonic()
        if left <= 0.05:
            raise TimeoutError("out of time listing the run's jobs")
        url = (os.environ.get("GITHUB_API_URL", "https://api.github.com")
               + f"/repos/{repo}/actions/runs/{run}/attempts/{attempt or 1}/jobs?per_page=100&page={page}")
        req = urllib.request.Request(url, headers={"Authorization": f"Bearer {token}",
                                                   "Accept": "application/vnd.github+json"})
        with urllib.request.urlopen(req, timeout=left) as r:   # the whole answer by the deadline
            d = json.loads(_read(r, deadline, limit=16 << 20))
        jobs += d.get("jobs") or []
        if not d.get("jobs") or len(jobs) >= d.get("total_count", 0):
            return jobs
        page += 1


def self_job(jobs: list[dict]) -> dict | None:
    """The reporting job: by its check run id (the `job.check_run_id` context, JOB_CHECK_RUN_ID) when
    known, else the one running job on this runner's name; None when that isn't one job (a name can be
    reused): then no job is taken for this one."""
    cid = os.environ.get("JOB_CHECK_RUN_ID") or ""
    if cid.isdigit():
        hit = [j for j in jobs if str(j.get("id")) == cid]
        return hit[0] if hit else None
    me = os.environ.get("RUNNER_NAME")
    hit = [j for j in jobs if me and j.get("status") == "in_progress" and j.get("runner_name") == me]
    return hit[0] if len(hit) == 1 else None


def jobs_event(jobs: list[dict], args, now: float | None = None, counts: dict | None = None) -> dict | None:
    """The test jobs (names matching --test-jobs; empty: every job but this one) and their times.
    A job not finished is sent without an end: `running` when it has started (this job, the one
    reporting, also gets its time so far), not running while queued or waiting. `counts`: {job id:
    tests its log says it ran} (log_counts), sent as the job's tests_ran."""
    now = time.time() if now is None else now
    pattern = args.test_jobs or ""
    me = self_job(jobs)
    out = []
    for j in jobs:
        done = j.get("status") == "completed"
        running = j.get("status") == "in_progress"
        mine = me is not None and j is me
        if pattern and not re.search(pattern, j.get("name") or ""):
            continue
        if not pattern and mine:
            continue
        rec = {**job_shape(j.get("name") or "", pattern), "running": running, "self": mine,
               "started_at": j.get("started_at"), "completed_at": j.get("completed_at") if done else None,
               "conclusion": j.get("conclusion") if done else None, "labels": (j.get("labels") or [])[:20]}
        if running and j.get("started_at"):
            start = datetime.fromisoformat(j["started_at"].replace("Z", "+00:00")).timestamp()
            rec["elapsed_s"] = round(max(0.0, now - start), 1)
        if counts and j.get("id") in counts:
            rec["tests_ran"] = int(counts[j["id"]])
        out.append(rec)
    if not out:
        return None
    e = common("auryn.tia.jobs", args)
    e["jobs"] = out
    return e


# ---------------------------------------------------------------------------- the safety check

def _covered(test_id: str, ids: set) -> bool:
    """A test id is in a set when it, its whole test (no parameters) or its file is."""
    whole = test_id.split("[", 1)[0]
    return test_id in ids or whole in ids or test_id.split("::", 1)[0] in ids


def find_misses(result: dict, selections: dict, prs: list[int], state: dict, run_url: str) -> dict:
    """ADR 0010, section 7. `result`: the full-suite result R at commit C, as graph test ids:
       {"failed": [...], "rerun_failed": [...], "passed": [...]};
       `selections`: {pr: artifact or None}; `prs`: merged between the last check and C;
       `state`: {"pending": {test id: {"prs": [...], "run_url": ...}}}, kept between checks (mutated).
    Returns the check fields (counts and dashboard) to send."""
    failed, again, passed = set(result["failed"]), set(result["rerun_failed"]), set(result["passed"])
    checked, unchecked = [], []
    per_test: dict[str, list[int]] = {}   # test id -> the PRs that skipped it
    for pr in prs:
        art = selections.get(pr)
        if not art or (not art.get("run_all") and not art.get("known")):
            unchecked.append(pr)        # no selection kept, or not the tests it knew: never safe
            continue
        checked.append(pr)
        if art.get("run_all"):
            continue                    # ran everything: no miss possible
        chosen, was_failing = set(art.get("selected") or []), set(art.get("failing") or [])
        known = set(art["known"])
        for t in failed:
            if _covered(t, chosen) or _covered(t, was_failing):
                continue
            if not _covered(t, known):
                continue                # a test the PR's selection didn't know (added since)
            per_test.setdefault(t, []).append(pr)
    records, confirmed, flaky = [], 0, 0
    # earlier candidates: confirmed when they fail again in a full result, flaky when they pass
    pending = state.setdefault("pending", {})
    for t, p in list(pending.items()):
        if t in failed:
            confirmed += 1
            records += [(pr, p["run_url"], t, "confirmed") for pr in p["prs"]]
            pending.pop(t)
        elif t in passed:
            flaky += 1
            records += [(pr, p["run_url"], t, "flaky") for pr in p["prs"]]
            pending.pop(t)
    new = 0
    for t, skipped_by in per_test.items():
        if t in pending:
            continue
        new += 1
        status = "confirmed" if t in again else "candidate"   # the runner's own rerun failed too
        confirmed += status == "confirmed"
        records += [(pr, run_url, t, status) for pr in skipped_by]
        if status == "candidate":
            pending[t] = {"prs": skipped_by, "run_url": run_url, "since": now_iso()}
    # one record per PR, run and status: its tests together
    merged: dict[tuple, dict] = {}
    for pr, url, t, status in records:
        m = merged.setdefault((pr, url, status), {"pr": pr, "run_url": url, "missed": 0, "test_ids": [],
                                                  "status": status})
        m["missed"] += 1
        # the test, without its parameter label: a label can hold any value (an email, a snippet)
        label = t.split("[", 1)[0]
        if label not in m["test_ids"]:
            m["test_ids"].append(label)
    return {"prs_checked": len(checked), "prs_unchecked": len(unchecked), "misses": new,
            "misses_confirmed": confirmed, "misses_flaky": flaky, "checked_prs": checked,
            "unchecked_prs": unchecked, "miss_records": list(merged.values())}


def gh_api(path: str, token: str, timeout: float = 10):
    url = path if path.startswith("http") else os.environ.get("GITHUB_API_URL", "https://api.github.com") + path
    req = urllib.request.Request(url, headers={"Authorization": f"Bearer {token}",
                                               "Accept": "application/vnd.github+json"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.load(r)


def merged_prs(since: str | None, head: str, token: str, repo: str) -> list[dict]:
    """The PRs merged between the last checked commit and HEAD: first-parent commits -> their PR."""
    rng = f"{since}..{head}" if since else f"{head}~20..{head}"
    git = subprocess.run(["git", "log", "--first-parent", "--format=%H", rng], capture_output=True,
                         text=True, timeout=30)
    if git.returncode:   # e.g. a depth-1 checkout: unknown merges, so no check and no new checkpoint
        raise RuntimeError(f"git log {rng} failed (the check needs the history since the last check)")
    out = []
    for sha in git.stdout.split():   # an API failure raises too: the checkpoint stays where it was
        for p in gh_api(f"/repos/{repo}/commits/{sha}/pulls", token):
            if p.get("merged_at") and p.get("merge_commit_sha") == sha:
                out.append({"pr": p["number"], "head_sha": p["head"]["sha"], "merge_sha": sha})
    return out


class _NoAuthRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):  # the blob store wants no token
        new = super().redirect_request(req, fp, code, msg, headers, newurl)
        if new is not None:
            new.headers.pop("Authorization", None)
            new.unredirected_hdrs.pop("Authorization", None)
            deadline = getattr(req, "deadline", None)
            if deadline is not None:   # the next request waits only for the time left, not the first's
                req.timeout = max(0.05, deadline - time.monotonic())   # (urllib opens it with req.timeout)
                new.deadline = deadline
        return new


MAX_ARTIFACT_BYTES = 32 << 20   # a selection artifact is a few KB to a few MB: refuse anything bigger


def fetch_selection(pr: dict, token: str, repo: str) -> dict | None:
    """The artifact auryn-tia-selection-<pr> of the run of the PR's merged head (or its queue run).
    A pull request's run wrote it, so its size is bounded before and after download and unzip."""
    import io
    import zipfile
    arts = gh_api(f"/repos/{repo}/actions/artifacts?name=auryn-tia-selection-{pr['pr']}&per_page=30",
                  token).get("artifacts", [])
    for a in arts:
        if a.get("expired"):
            continue
        if (a.get("workflow_run") or {}).get("head_sha") not in (pr["head_sha"], pr.get("merge_sha")):
            continue
        if (a.get("size_in_bytes") or 0) > MAX_ARTIFACT_BYTES:
            log(f"PR {pr['pr']}: its selection artifact is too large: unchecked")
            return None
        req = urllib.request.Request(a["archive_download_url"], headers={"Authorization": f"Bearer {token}"})
        with urllib.request.build_opener(_NoAuthRedirect).open(req, timeout=20) as r:
            raw = r.read(MAX_ARTIFACT_BYTES + 1)
        if len(raw) > MAX_ARTIFACT_BYTES:
            return None
        z = zipfile.ZipFile(io.BytesIO(raw))
        if z.getinfo("selection.json").file_size > MAX_ARTIFACT_BYTES:
            log(f"PR {pr['pr']}: its selection unzips too large: unchecked")
            return None
        with z.open("selection.json") as f:
            data = f.read(MAX_ARTIFACT_BYTES + 1)   # the header's size can lie: bound the read too
        return json.loads(data) if len(data) <= MAX_ARTIFACT_BYTES else None
    return None


def load_selections_dir(d: str) -> dict:
    """Downloaded artifacts: <d>/auryn-tia-selection-<pr>/selection.json (or <d>/<pr>.json)."""
    out = {}
    for p in glob.glob(os.path.join(d, "**", "*.json"), recursive=True):
        try:
            a = json.load(open(p))
        except (OSError, ValueError):
            continue
        if a.get("pr") is not None:
            out[int(a["pr"])] = a
    return out


# ---------------------------------------------------------------------------- sending

def _any(v):
    if isinstance(v, bool):
        return {"boolValue": v}
    if isinstance(v, int):
        return {"intValue": str(v)}
    if isinstance(v, float):
        return {"doubleValue": v}
    if isinstance(v, list):
        return {"arrayValue": {"values": [_any(x) for x in v]}}
    if isinstance(v, dict):
        return {"kvlistValue": {"values": [{"key": k, "value": _any(x)} for k, x in v.items() if x is not None]}}
    return {"stringValue": str(v)}


def otlp_body(events: list[dict], level: str) -> dict:
    return {"resourceLogs": [{
        "resource": {"attributes": [
            {"key": "service.name", "value": {"stringValue": "auryn-test-impact"}},
            {"key": "service.version", "value": {"stringValue": os.environ.get("AURYN_ACTION_VERSION", "dev")}},
            {"key": "auryn.telemetry.level", "value": {"stringValue": level}}]},
        "scopeLogs": [{"scope": {"name": "auryn.tia", "version": EMITTER_VERSION}, "logRecords": [{
            "timeUnixNano": str(int(time.time() * 1e9)), "eventName": e["event"], "severityText": "INFO",
            "attributes": [{"key": k, "value": _any(v)} for k, v in e.items() if k != "event" and v is not None]}
            for e in events]}]}]}


DASHBOARD_ONLY = {"pr_number", "author_type", "listed", "checked_prs", "unchecked_prs", "miss_records", "jobs"}


def for_level(e: dict, level: str) -> dict:
    """Leave out, before sending, what the level doesn't allow (the collector drops it anyway)."""
    e = {k: v for k, v in e.items() if v is not None}
    if level == "counts":
        e = {k: v for k, v in e.items() if k not in DASHBOARD_ONLY}
        if "time" in e:
            e["time"] = e["time"][:10]
    return e


def headers_of(spec: str | None) -> dict:
    """telemetry-headers: 'k1=v1,k2=v2' (the OTEL_EXPORTER_OTLP_HEADERS format)."""
    out = {}
    for part in (spec or "").split(","):
        if "=" in part:
            k, v = part.split("=", 1)
            out[urllib.parse.unquote(k.strip())] = urllib.parse.unquote(v.strip())
    return out


def _read(r, deadline: float, limit: int = 1 << 20) -> bytes:
    """The whole body by `deadline` (a socket timeout bounds each wait, not a trickle)."""
    out = b""
    while True:
        left = deadline - time.monotonic()
        if left <= 0:
            raise TimeoutError("out of time reading the answer")
        sock = getattr(getattr(getattr(r, "fp", None), "raw", None), "_sock", None)
        if sock is not None:       # each blocking read waits at most for the time left
            sock.settimeout(max(0.05, left))
        chunk = r.read1(16384) if hasattr(r, "read1") else r.read(16384)
        if not chunk:
            return out
        out += chunk
        if len(out) > limit:
            raise ValueError("answer too large")


def oidc_token(audience: str, deadline: float) -> str | None:
    url, req_token = os.environ.get("ACTIONS_ID_TOKEN_REQUEST_URL"), os.environ.get("ACTIONS_ID_TOKEN_REQUEST_TOKEN")
    if not url or not req_token:
        return None
    sep = "&" if "?" in url else "?"
    req = urllib.request.Request(f"{url}{sep}audience={urllib.parse.quote(audience, safe='')}",
                                 headers={"Authorization": f"bearer {req_token}"})
    with urllib.request.urlopen(req, timeout=max(0.05, deadline - time.monotonic())) as r:
        return json.loads(_read(r, deadline))["value"]


def send(events: list[dict], level: str, endpoint: str, headers: str | None = None,
         budget: float = BUDGET_S, extra_headers: dict | None = None) -> bool:
    """Print, then send once within `budget` seconds. Never raises; True when the collector took it."""
    start = time.monotonic()
    deadline = start + budget
    try:
        events = [for_level(e, level) for e in events]
        print("::group::Auryn telemetry: what is sent", flush=True)
        print(json.dumps({"level": level, "endpoint": endpoint or None, "events": events}, indent=2), flush=True)
        print("::endgroup::", flush=True)
        if not endpoint:
            log("no endpoint set: printed only")
            return False
        origin = "{0.scheme}://{0.netloc}".format(urllib.parse.urlparse(endpoint))
        try:
            token = oidc_token(origin, deadline)
        except Exception as e:  # noqa: BLE001 - never harm CI
            warn(f"could not get an OIDC token ({type(e).__name__}): nothing sent")
            return False
        if not token:
            if fork_pr():
                log("no OIDC token on a fork's pull request: nothing sent")
            else:
                warn("no OIDC token (give the job 'permissions: id-token: write'): nothing sent")
            return False
        body = json.dumps(otlp_body(events, level)).encode()
        h = {"Content-Type": "application/json", "Authorization": f"Bearer {token}",
             "User-Agent": f"auryn-tia-telemetry/{EMITTER_VERSION}", **headers_of(headers), **(extra_headers or {})}
        url = endpoint.rstrip("/") + ("" if endpoint.rstrip("/").endswith("/v1/logs") else "/v1/logs")
        left = deadline - time.monotonic()
        if left <= 0.05:
            log("out of time before sending: nothing sent")
            return False
        with urllib.request.urlopen(urllib.request.Request(url, data=body, headers=h, method="POST"),
                                    timeout=left) as r:
            reply = _read(r, deadline).decode() or "{}"
        note = (json.loads(reply).get("partialSuccess") or {}).get("errorMessage")
        log(f"sent {len(events)} event(s) in {time.monotonic() - start:.2f}s" + (f" ({note})" if note else ""))
        return True
    except urllib.error.HTTPError as e:
        warn(f"the collector answered {e.code}: nothing more is tried")
    except Exception as e:  # noqa: BLE001 - never harm CI
        warn(f"not sent ({type(e).__name__}: {e})")
    return False


# ---------------------------------------------------------------------------- CLI

def _load_json(p: str | None):
    if not p:
        return None
    try:
        return json.load(open(p))
    except (OSError, ValueError):
        log(f"unreadable JSON: {p}")
        return None


def _bool(v: str | None):
    return None if v in (None, "") else v.lower() == "true"


def parser() -> argparse.ArgumentParser:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--level", default=os.environ.get("TELEMETRY", "off"), choices=("off", "counts", "dashboard"))
    ap.add_argument("--endpoint", default=os.environ.get("TELEMETRY_ENDPOINT", DEFAULT_ENDPOINT))
    ap.add_argument("--headers", default=os.environ.get("TELEMETRY_HEADERS"))
    ap.add_argument("--public", action="store_true", default=os.environ.get("TELEMETRY_PUBLIC") == "true")
    ap.add_argument("--budget", type=float, default=BUDGET_S)
    ap.add_argument("--time-limit", type=float, help="seconds for the whole command (default: by command)")
    sub = ap.add_subparsers(dest="cmd", required=True)

    s = sub.add_parser("selection")
    s.add_argument("--selection", help="auryn tests-for --json output")
    s.add_argument("--run-all", type=_bool)
    s.add_argument("--reason-kind", choices=RUN_ALL_REASONS)
    s.add_argument("--selection-seconds", type=float)
    s.add_argument("--recording-seconds", type=float)
    s.add_argument("--graph-nodes", type=int)
    s.add_argument("--graph-edges", type=int)
    s.add_argument("--pr", type=int)
    s.add_argument("--author-type", choices=("agent", "person", "bot"))
    s.add_argument("--artifact-dir", help="write the selection for the post-merge check here")
    s.add_argument("--graph-commit")
    s.add_argument("--known-file", help="every test id the graph knows, one per line")
    s.add_argument("--failing-file", help="the test ids failing on the default branch, one per line")

    t = sub.add_parser("tests")
    t.add_argument("--junit", required=True, help="glob of JUnit XML files")
    t.add_argument("--test-step-seconds", type=float)
    t.add_argument("--step-start", help="epoch seconds when the test step started")
    t.add_argument("--job-wall-seconds", type=float)
    t.add_argument("--job-start", help="epoch seconds when the job started")
    t.add_argument("--setup-seconds", type=float)
    t.add_argument("--workers", type=int, default=1)

    c = sub.add_parser("check")
    c.add_argument("--junit", required=True, help="the full-suite JUnit result at this commit")
    c.add_argument("--known-tests", type=int, required=True, help="tests the graph knows (90%% rule)")
    c.add_argument("--state", required=True, help="JSON kept between checks: last checked commit, candidates")
    c.add_argument("--prs", help="JSON [{pr, head_sha, merge_sha}] (default: git log + GitHub API)")
    c.add_argument("--selections-dir", help="downloaded auryn-tia-selection-* artifacts (default: API)")
    c.add_argument("--run-url", default=None)
    c.add_argument("--runner", default="auto", choices=RUNNERS_JUNIT, help="who wrote the JUnit (default: detect)")

    j = sub.add_parser("jobs")
    j.add_argument("--test-jobs", default="", help="regular expression: the names of the jobs that run the tests"
                   " (default: every job of the run but the reporting one)")

    return ap


TIME_LIMITS = {"selection": 15.0, "tests": 30.0, "check": 120.0, "jobs": 50.0}


class _OutOfTime(BaseException):  # not an Exception: no inner `except Exception` may swallow it
    pass


def _time_box(seconds: float):
    """Stop the command after `seconds` of wall-clock time (main() turns that into a warning)."""
    if seconds > 0 and hasattr(signal, "setitimer"):
        def stop(*_):
            raise _OutOfTime(f"over its {seconds:g} s limit")
        signal.signal(signal.SIGALRM, stop)
        signal.setitimer(signal.ITIMER_REAL, seconds)


def main(argv=None) -> int:
    off = ("off", "false", "")
    try:
        pre = argparse.ArgumentParser(add_help=False)
        pre.add_argument("--level", default=os.environ.get("TELEMETRY", "off"))
        if pre.parse_known_args(argv)[0].level in off:
            return 0                     # off: nothing at all, not even the arguments are read
        a = parser().parse_args(argv)
    except SystemExit as e:  # a bad argument is a warning too, never a failed step
        if e.code:                       # (a malformed --level too: it isn't off)
            warn("bad arguments: nothing sent")
        return 0
    try:
        _time_box(a.time_limit if a.time_limit is not None else TIME_LIMITS.get(a.cmd, 15.0))
        if public_only_skip(a.endpoint):
            return 0
        if a.cmd == "selection":
            sel = _load_json(a.selection)
            if a.artifact_dir:
                write_artifact(sel, a)
            send([selection_event(sel, a)], a.level, a.endpoint, a.headers, a.budget)
        elif a.cmd == "tests":
            # no JUnit file: the tests didn't run (the job was cancelled, or failed before them), so
            # there is no result to send; a tests event saying 0 run would read as a run of nothing
            if not glob.glob(a.junit, recursive=True):
                log("no JUnit file matches --junit: no tests event sent")
                return 0
            send([tests_event(junit_cases(a.junit), a)], a.level, a.endpoint, a.headers, a.budget)
        elif a.cmd == "check":
            ev = check(a)
            if ev:
                send([ev], a.level, a.endpoint, a.headers, a.budget)
        elif a.cmd == "jobs":
            ev = report_jobs(a)
            if ev:
                send([ev], a.level, a.endpoint, a.headers, a.budget)
    except (Exception, _OutOfTime) as e:  # noqa: BLE001 - never harm CI
        warn(f"skipped ({type(e).__name__}: {e})")
    finally:
        if hasattr(signal, "setitimer"):
            signal.setitimer(signal.ITIMER_REAL, 0)
    return 0


def report_jobs(a) -> dict | None:
    """The jobs event, or None: at `counts` (job times are for a repository's page), without a token or
    `actions: read`, or when the API fails. Never an error: the run's job timing stays unknown."""
    if a.level != "dashboard":
        log("job times are sent at dashboard only: nothing sent")
        return None
    token = os.environ.get("GITHUB_TOKEN", "")
    if not token:
        log("no GitHub token: job times not sent")
        return None
    try:
        jobs = run_jobs(token, time.monotonic() + JOBS_BUDGET_S)
    except urllib.error.HTTPError as e:
        log(f"GitHub's API answered {e.code} listing the run's jobs (the job needs 'actions: read'):"
            " job times not sent")
        return None
    except Exception as e:  # noqa: BLE001 - never harm CI
        log(f"could not list the run's jobs ({type(e).__name__}): job times not sent")
        return None
    # how many tests each finished test job ran, from its log: tells a run of the selection from one
    # whose workflow ran every test by its own rule (a path rule, say), which its time alone can't
    counts = {} if not a.test_jobs else log_counts(jobs, a.test_jobs, token, time.monotonic() + LOGS_BUDGET_S)
    ev = jobs_event(jobs, a, counts=counts)
    if ev is None:
        log("no job matches --test-jobs: job times not sent")
    return ev


def newer_than(last: str | None, head: str) -> bool:
    """Whether HEAD comes after the last checked commit (none yet: it does). Not when it is that commit
    or one before it (a re-run of an older push), nor when git can't tell (a history a force-push
    replaced, a commit not fetched): only a run past the checkpoint moves it."""
    if not last:
        return True
    git = lambda *a: subprocess.run(["git", *a], capture_output=True, text=True, timeout=30)  # noqa: E731
    h, l_ = git("rev-parse", head).stdout.strip(), git("rev-parse", last).stdout.strip()
    if not h or not l_ or h == l_:
        return False
    return git("merge-base", "--is-ancestor", l_, h).returncode == 0


def check(a) -> dict | None:
    cases = junit_cases(a.junit, a.runner)
    ran = sum(not c["skipped"] for c in cases)
    if a.known_tests <= 0:
        log("the graph's test count is unknown: no check")
        return None
    if ran < 0.9 * a.known_tests:
        log(f"the result covers {ran} of {a.known_tests} known tests (< 90%): no check")
        return None
    state = _load_json(a.state) or {}
    repo, token = os.environ.get("GITHUB_REPOSITORY", ""), os.environ.get("GITHUB_TOKEN", "")
    head = os.environ.get("GITHUB_SHA") or "HEAD"
    if not newer_than(state.get("last_checked"), head):
        # a re-run of an older push (or of this one): checking it again would move "last checked"
        # back and check the pull requests merged since a second time
        log(f"{head} is not past the last checked commit {state.get('last_checked')}: no check")
        return None
    prs = _load_json(a.prs) if a.prs else merged_prs(state.get("last_checked"), head, token, repo)
    if a.selections_dir:
        have = load_selections_dir(a.selections_dir)
        sels = {p["pr"]: have.get(p["pr"]) for p in prs}
    else:
        # an absent artifact is None (unchecked); an API failure raises: no check, checkpoint kept
        sels = {p["pr"]: fetch_selection(p, token, repo) for p in prs}
    run_url = a.run_url or "{}/{}/actions/runs/{}".format(
        os.environ.get("GITHUB_SERVER_URL", "https://github.com"), repo, os.environ.get("GITHUB_RUN_ID", "0"))
    known = set(state.get("pending", {}))
    for art in sels.values():
        if art:
            known |= set(art.get("known") or art.get("selected") or [])
    r = Matcher(known, os.getcwd()).result(cases)
    if r["unmatched_failures"]:   # a failure we can't place: no verdict, and the checkpoint stays
        log(f"{r['unmatched_failures']} failing test(s) matched no known test id: no check")
        return None
    fields = find_misses(r, sels, [p["pr"] for p in prs], state, run_url)
    state["last_checked"] = head
    with open(a.state, "w") as f:
        json.dump(state, f)
    e = common("auryn.tia.check", a)
    e.update(fields)
    return e


if __name__ == "__main__":
    sys.exit(main())

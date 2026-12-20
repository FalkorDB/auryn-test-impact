# Auryn test impact

**Run only the tests a pull request needs.**

Most changes touch a small part of the code, yet CI runs every test on every pull request. This
GitHub Action finds the tests that actually run the code a pull request changed, and gives your
workflow that list. Your workflow runs those tests and skips the rest.

- **On pushes to your default branch,** it records which code each test runs (its coverage) and keeps
  it in a code graph built by [Auryn](https://github.com/FalkorDB/Auryn).
- **On each pull request,** it reads the diff, finds the changed functions in the graph, and outputs
  the tests that run them.
- **When it isn't sure, it runs everything.** Build-file changes, a missing graph, an action
  failure: each falls back to the whole suite (see [Safety](#safety)).

The graph is stored in your repository's Actions cache. There's no server or account to set up.

**Contents:** [Quick start](#quick-start) · [What it saves](#what-it-saves) · [Safety](#safety) ·
[How it works](#how-it-works) · [What's supported](#whats-supported) · [Recipes](#recipes) ·
[Inputs and outputs](#inputs-and-outputs) · [Custom runners](#custom-runners) ·
[Your own FalkorDB](#using-your-own-falkordb) · [Troubleshooting](#troubleshooting)

## Quick start

**You need:**

- tests that already run in GitHub Actions, with a [supported runner](#whats-supported) (pytest,
  go test, cargo test, JUnit on Maven or Gradle, Jest, Vitest) or [your own](#custom-runners);
- Linux runners (GitHub-hosted `ubuntu-latest` works);
- about 10 minutes.

### 1. Add the workflow

Create `.github/workflows/tests.yml`. This example is for Python with pytest; for other languages,
change the two marked steps as shown [below](#other-languages).

```yaml
name: tests
on:
  push:
    branches: [main]                      # your default branch
  schedule:
    - cron: "0 3 * * *"                   # nightly: the whole suite, all coverage recorded again
  workflow_dispatch:                      # by hand, on the default branch: the same as the nightly run
  pull_request:
    types: [opened, synchronize, reopened, closed]   # "closed" deletes the PR's cache entries

permissions:
  contents: read
  actions: write                          # lets it replace its cache entry instead of adding more

concurrency:                              # one run per PR at a time
  group: tests-${{ github.event.pull_request.number || github.ref }}
  # a new push to a PR cancels its older run; on the default branch runs queue instead,
  # so a push never cancels the run that saves the graph
  cancel-in-progress: ${{ github.event_name == 'pull_request' }}

jobs:
  test:
    runs-on: ubuntu-latest
    timeout-minutes: 60                   # the first run records every test; size this to your suite
    steps:
      - uses: actions/checkout@v4

      # ① Set up your project, as your current workflow does
      - uses: actions/setup-python@v5
        if: github.event.action != 'closed'
        with:
          python-version: "3.12"
      - run: pip install -e . pytest pytest-cov pytest-xdist
        if: github.event.action != 'closed'

      - id: auryn
        uses: FalkorDB/auryn-test-impact@v1
        # On a pull request, a failure here falls back to the whole suite (next step).
        # On the default branch it fails the job, so a graph that stopped updating gets noticed.
        continue-on-error: ${{ github.event_name == 'pull_request' }}

      # ② Run the selected tests
      - name: Run the selected tests
        if: github.event_name == 'pull_request' && github.event.action != 'closed'
        env:
          TESTS_FILE: ${{ steps.auryn.outputs.tests-file }}   # one test id per line
          ALL: ${{ steps.auryn.outcome != 'success' || steps.auryn.outputs.run-all == 'true' }}
        run: |
          if [ "$ALL" = true ]; then pytest
          elif [ -s "$TESTS_FILE" ]; then xargs -r -d '\n' -a "$TESTS_FILE" pytest
          else echo "No tests affected."; fi
```

**What each part is for:**

| Part | Why |
|---|---|
| `push` to the default branch | Updates the graph and records the coverage of the tests the push affects. |
| `schedule` (nightly), `workflow_dispatch` | Records every test's coverage again, and is your regular full-suite run. Run it by hand from the Actions tab, on the default branch (on another branch it does nothing). |
| `pull_request` | Selects the tests. `closed` only cleans up the pull request's cache entries. |
| `actions: write` | Lets the action delete the graph's older cache entries. Without it they expire on their own. |
| `continue-on-error` on pull requests | If the action fails, the next step runs the whole suite instead of failing the PR. |
| The last step | Runs the whole suite (`run-all`), the listed tests, or nothing when no test runs the changed code. |

You don't need a deep checkout: Auryn fetches the few commits it compares against.

### 2. Merge it to your default branch

The first push builds the graph and records the coverage of every test. That run is slower than your
normal suite, because each test's coverage is recorded separately (pytest uses every core when
`pytest-xdist` is installed: networkx takes about 2½ minutes on a 4-core runner). It happens once.
Later pushes update only what changed, and re-run only the tests a push affects.

Until that first run finishes, pull requests run the whole suite.

### 3. Open a pull request

The **Run the selected tests** step now runs only the affected tests. The run's summary page holds
the report, and a notice on the pull request's checks gives the headline:

```
14 / 312 tests selected (95% not run)
- Coverage: every changed function is run by a known test, and those tests are selected.
Why these tests:
- 14: run the changed code
▸ The tests
```

- **Coverage** is a statement, not a score: either every changed function is run by a known test, or
  the report lists the changed functions that no test runs.
- **The tests** are listed, folded, with the reason each was picked.

Want the numbers as a comment on the pull request? See [Comment on the pull request](#comment-on-the-pull-request).

### Other languages

Change step ① (setup) and step ② (run) of the workflow above. Test ids differ per runner, so the
run step turns them into that runner's arguments.

<details><summary><b>Go</b>: test ids are <code>package/dir::TestName</code></summary>

```yaml
      - uses: actions/setup-go@v5
        if: github.event.action != 'closed'
        with:
          go-version-file: go.mod
```

```yaml
        run: |
          if [ "$ALL" = true ]; then go test ./...
          elif [ -s "$TESTS_FILE" ]; then
            for pkg in $(sed 's/::.*//' "$TESTS_FILE" | sort -u); do
              names=$(grep "^$pkg::" "$TESTS_FILE" | sed 's/.*:://' | paste -sd'|' -)
              go test "./$pkg" -run "^($names)\$"
            done
          else echo "No tests affected."; fi
```
</details>

<details><summary><b>Rust</b>: test ids are <code>path/file.rs::module::test_fn</code></summary>

```yaml
      - uses: dtolnay/rust-toolchain@stable
        if: github.event.action != 'closed'
        with:
          components: llvm-tools-preview      # the coverage tools
```

```yaml
        run: |
          if [ "$ALL" = true ]; then cargo test --workspace
          elif [ -s "$TESTS_FILE" ]; then
            sed 's/.*:://' "$TESTS_FILE" | sort -u | xargs -r cargo test --workspace --
          else echo "No tests affected."; fi
```

cargo matches test names as substrings, so a test elsewhere with the same name also runs.
</details>

<details><summary><b>JavaScript / TypeScript (Jest or Vitest)</b>: test ids are test files, <code>src/foo.test.ts</code></summary>

A test is a whole test **file**. Install your dependencies first: the action uses the project's own
`jest` or `vitest` from `node_modules/.bin`. Vitest needs a coverage provider, such as
`@vitest/coverage-v8`.

```yaml
      - uses: actions/setup-node@v4
        if: github.event.action != 'closed'
        with:
          node-version: 22
          cache: npm
      - run: npm ci
        if: github.event.action != 'closed'
```

```yaml
        run: |   # Jest
          if [ "$ALL" = true ]; then npx jest
          elif [ -s "$TESTS_FILE" ]; then xargs -r -d '\n' -a "$TESTS_FILE" npx jest --runTestsByPath
          else echo "No tests affected."; fi
```

```yaml
        run: |   # Vitest
          if [ "$ALL" = true ]; then npx vitest run
          elif [ -s "$TESTS_FILE" ]; then xargs -r -d '\n' -a "$TESTS_FILE" npx vitest run
          else echo "No tests affected."; fi
```
</details>

<details><summary><b>Java (Maven or Gradle)</b>: test ids are <code>path/FooTest.java::FooTest::method</code></summary>

JUnit 5 tests (any JUnit Platform engine; JUnit 4 through `junit-vintage-engine`). While it records,
Auryn adds JaCoCo's agent and its own to the test JVMs; your build needs no change.

```yaml
      - uses: actions/setup-java@v4
        if: github.event.action != 'closed'
        with:
          distribution: temurin
          java-version: 21        # the JDK your build already uses
          cache: maven            # or gradle
```

The ids become `-Dtest=org.ex.FooTest#a+b,org.ex.FooTest$Inner#c` (Maven) or `--tests` filters
(Gradle). The package comes from each test file's `package` line:

```yaml
        run: |
          ids() {  # path::Outer::Inner::method -> org.ex.Outer$Inner and method
            awk -F'::' -v fmt="$1" 'NF >= 3 {
              if (!($1 in pkg)) { pkg[$1] = ""
                while ((getline l < $1) > 0) if (l ~ /^[ \t]*package[ \t]/) {
                  sub(/^[ \t]*package[ \t]+/, "", l); sub(/[ \t;].*$/, "", l); pkg[$1] = l "."; break }
                close($1) }
              c = $2; for (i = 3; i < NF; i++) c = c "$" $i; k = pkg[$1] c
              if (fmt == "gradle") { printf "--tests\n%s.%s\n", k, $NF; next }
              if (!(k in m)) o[++n] = k; m[k] = (k in m) ? m[k] "+" $NF : $NF }
              END { if (fmt != "gradle") { for (i = 1; i <= n; i++) printf "%s%s#%s", (i > 1 ? "," : ""), o[i], m[o[i]]; print "" } }' "$TESTS_FILE"
          }
          # the build the repository has, through its wrapper when it has one
          if [ -f gradlew ] || [ -n "$(ls settings.gradle* build.gradle* 2>/dev/null)" ]; then
            GRADLE=gradle; [ -f gradlew ] && GRADLE=./gradlew
            if [ "$ALL" = true ]; then $GRADLE test
            elif [ -s "$TESTS_FILE" ]; then ids gradle | tr '\n' '\0' | xargs -0 $GRADLE test
            else echo "No tests affected."; fi
          else
            MVN=mvn; [ -f mvnw ] && MVN=./mvnw
            if [ "$ALL" = true ]; then $MVN -B test
            elif [ -s "$TESTS_FILE" ]; then $MVN -B test -Dtest="$(ids maven)" -Dsurefire.failIfNoSpecifiedTests=false
            else echo "No tests affected."; fi
          fi
```
</details>

Another runner, or another language? See [Custom runners](#custom-runners).

## What it saves

We replayed 47 real code commits from three open-source projects. Each commit ran its full test
suite, then only the tests Auryn selected. Averages per commit:

| Project | Suite | Full run | Auryn's step | Selected tests | Time saved |
|---|---|---|---|---|---|
| [networkx](https://github.com/networkx/networkx) (Python) | 5,045 tests | 5 min | 1.5 s | 1.4 min | **71%** |
| [FalkorDB](https://github.com/FalkorDB/FalkorDB) (Rust + Python) | 2,815 tests | 25 min | 9 s | 19 min | **27%** |
| [Prometheus](https://github.com/prometheus/prometheus) (Go) | 2,236 tests | 29 min | 6 s | 8 min | **73%** |

- **0 tests missed:** every test that needed to run was selected.
- **Single commits often save far more.** On 3 of FalkorDB's 12 commits, 7 to 17 tests ran (about
  2.5 min) instead of the 24 min full run. A Prometheus text-parser fix ran 15 of 2,242 tests in
  under a second.

<details><summary>How these were measured</summary>

- **Auryn's step** is updating the graph and picking the tests, with the current version.
  Installing Auryn adds a few seconds (5–7 s measured here, with uv).
- **The averages are conservative.** FalkorDB's includes 7–8 tests that always fail on our machine.
  A failed test runs on every change (see [Safety](#safety)), about 1.5 min each time; without
  them it saves 31%. networkx was scored against coverage recorded before the action learned
  which code runs at import, so 283 functions count as code every test depends on, and a change to
  any of them runs the whole suite. It hasn't yet been re-measured on coverage the action records.
- **Commits that change a dependency file run everything** (see [Safety](#safety)). Prometheus's
  3 dependency bumps and networkx's 3 `pyproject.toml` changes did. The rows leave them out, as
  they leave out commits that changed only docs or CI.
</details>

## Safety

A test that should have run but was skipped is a bug that can reach your main branch. So when the
action isn't sure, it runs more:

- **Coverage is recorded, not guessed.** The action runs your tests and records the exact lines
  each one executes, including the code a test file runs as it's imported. A test is skipped only
  when none of its lines changed.
- **A new or changed test always runs.**
- **A test that failed last time runs again,** on every pull request, until it passes. That
  includes a test that fails only in your CI environment (a missing tool, running as root): fix or
  skip it there, or it keeps running.
- **A config or data file in a subfolder** runs every test under that folder.
- **The whole suite runs** (`run-all` is `true`) when:
  - a build or dependency file changed (`pyproject.toml`, `go.mod`, `Cargo.toml`, a lock file, a
    `Makefile`…);
  - a git submodule moved to another commit;
  - any other file at the top of the repository changed, other than documentation, licences and
    lint settings;
  - code that every test depends on changed (what runs when your package is imported);
  - the change affects 90% of the tests or more (`run-all-above`): little is left to save;
  - there's no graph yet (before the first push run finishes), or its cache entry expired;
  - the action itself failed (the workflow above handles that).

  The action then leaves the list empty, and your workflow runs its usual command (`pytest`,
  `go test ./...`); it doesn't get a list of every test.

**Keep a full-suite run.** Coverage can't see everything, such as a test that depends on timing or on
another test's leftovers. The nightly run in the workflow above runs the whole suite and catches
those.

## How it works

- **Default branch:** each push updates the graph to the new commit, reading only the files that
  changed, and re-runs the tests the push affects to record their coverage. Every other test's
  coverage still holds, because nothing it runs changed. The nightly run (or a manual
  `workflow_dispatch`) records every test again.
- **Pull requests:** each run starts from the default branch's newest graph and brings it up to the
  pull request's latest commit (seconds). Tests are selected from the diff between the pull request
  and the commit it branched from. With the cache (the default), a pull request never saves a graph
  of its own, so it always sees the default branch's latest coverage; with
  [your own FalkorDB](#using-your-own-falkordb), each pull request keeps a copy, deleted when it closes.
- **Selection:** a test runs when lines it executed changed. A change that touches only comments,
  blank lines or docstrings can't change any test's result, so it selects nothing.
- **The cache:** one entry for the default branch, a few MB (FalkorDB's graph is 17 MB). Each push
  replaces it. GitHub drops entries unused for 7 days.

## What's supported

| | |
|---|---|
| Test runners | **pytest** (with `pytest-cov`), **go test**, **cargo test** (with `llvm-tools-preview`), **JUnit** on **Maven** or **Gradle** (needs a JDK), **Jest** and **Vitest** (a test is a test file; Vitest needs a coverage provider such as `@vitest/coverage-v8`), and any other runner that can run one test at a time and write LCOV, Cobertura or Go coverage ([custom runners](#custom-runners)) |
| Events | `push` to the default branch; `schedule` and `workflow_dispatch` (record every test); `pull_request` (opened, synchronize, reopened, closed) |
| Runners | Linux, GitHub-hosted or self-hosted (x86_64 or arm64, glibc 2.34+: Ubuntu 22.04 and later) |
| Graph storage | The repository's Actions cache, or [your own FalkorDB](#using-your-own-falkordb) |

## Recipes

### Comment on the pull request

With `comment: true`, the action keeps one short comment on the pull request. It's edited in place
on each push (and left alone when the numbers haven't changed):

> **Auryn test impact:** 186 / 1,240 tests selected
>
> 3 changed functions run by no known test.
>
> [Details →](#) *(the run's summary page)*

The middle line shows only when some changed code has no test.

The comment needs `pull-requests: write`. Grant it only to a job that doesn't build or run the pull
request's code, since that code could use the token. Selecting tests runs none of it (Auryn only
parses it), so the usual setup is a small job that selects and comments, and passes its outputs to
the jobs that run the tests:

### Several test jobs

When your tests run in several jobs (a build matrix, sanitizers, platforms), select once and let
each job read the outputs:

```yaml
jobs:
  select:                                 # runs none of the pull request's code
    if: github.event_name == 'pull_request' && github.event.action != 'closed'
    runs-on: ubuntu-latest
    permissions:
      contents: read
      actions: write
      pull-requests: write                # for comment: true; this job only
    outputs:
      tests: ${{ steps.list.outputs.tests }}
      run-all: ${{ steps.auryn.outputs.run-all || 'true' }}   # no output (a failure): run all
    steps:
      - uses: actions/checkout@v4
      - id: auryn
        uses: FalkorDB/auryn-test-impact@v1
        continue-on-error: true
        with:
          comment: true
      - id: list                          # the ids as a JSON list: an id may hold spaces
        env:
          TESTS_FILE: ${{ steps.auryn.outputs.tests-file }}
        run: echo "tests=$(jq -Rsc 'split("\n") | map(select(length > 0))' < "${TESTS_FILE:-/dev/null}")" >> "$GITHUB_OUTPUT"

  test:
    needs: select
    # the selection's pull requests only; a failed selection runs the whole suite
    if: ${{ !cancelled() && github.event_name == 'pull_request' && github.event.action != 'closed' }}
    strategy:
      matrix:
        python: ["3.11", "3.12", "3.13"]
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      # ... set up the project for ${{ matrix.python }} ...
      - env:
          TESTS: ${{ needs.select.outputs.tests }}
          ALL: ${{ needs.select.result != 'success' || needs.select.outputs.run-all == 'true' }}
        run: |
          if [ "$ALL" = true ]; then pytest
          elif [ "$(jq length <<< "${TESTS:-[]}")" -gt 0 ]; then
            jq -r '.[]' <<< "$TESTS" | xargs -r -d '\n' pytest
          else echo "No tests affected."; fi
```

The `select` job above only handles pull requests. Keep the push and nightly runs (which record
coverage) in a job like the one in the [quick start](#1-add-the-workflow), on the default branch.
The `list` step passes the ids as a JSON list, so an id with spaces stays one argument. A job's
outputs are limited to 1 MB in all; for a suite whose selection could be larger, run the tests in
the job that selects them, from `tests-file`.

A pull request from a fork gets a read-only token: the action notes that it couldn't comment and
carries on.

### Turn it off without editing the workflow

Gate the action on a repository variable. When the step is skipped, the run step above runs the
whole suite:

```yaml
      - id: auryn
        if: vars.TEST_IMPACT != 'off'          # Settings → Variables: TEST_IMPACT=off disables it
        uses: FalkorDB/auryn-test-impact@v1
```

### Pin a version

`@v1` follows the latest 1.x release. To pin an exact release, use its commit SHA, and let
Dependabot keep it up to date:

```yaml
        uses: FalkorDB/auryn-test-impact@ff6f8d1b5afb2afb31495ace2a9c9f3cf30a960e  # v1.5.2
```

`auryn-version` pins the Auryn release the action installs.

## Inputs and outputs

All inputs are optional.

| Input | Default | What it does |
|---|---|---|
| `comment` | `false` | `true`: keep one short comment on the pull request with the numbers and a link to the report. Needs `pull-requests: write` |
| `run-all-above` | `90` | Run the whole suite when a change affects this percentage of the tests or more |
| `runners` | *(detected)* | Which runners record coverage, e.g. `cargo` or `pytest go` |
| `languages` | *(detected)* | Auryn language plugins to install, space-separated (`typescript`, `python rust`). By default, the ones for the file types in the repository |
| `graph` | `owner/repo` | The graph's name (and its cache key's) |
| `default-branch` | the repository's | The branch whose graph pull requests start from |
| `auryn-version` | latest | Pin an Auryn version |
| `python` | `python3` | Python 3.12+ for Auryn itself; one is downloaded if this one is older |
| `github-token` | `github.token` | Deletes older cache entries (needs `actions: write`) and posts the comment |
| `falkordb-host` | | [Your own FalkorDB](#using-your-own-falkordb) instead of the cache |
| `falkordb-port`, `falkordb-username`, `falkordb-password`, `falkordb-ssl` | `6379`, , , `false` | Its connection |
| `pr-graph-ttl` | `7d` | Own FalkorDB only: delete a pull request's graph after this long without a run |

| Output | What it holds |
|---|---|
| `run-all` | `true` when the change needs the whole suite |
| `tests-file` | A file of the test ids to run, one per line. Empty when nothing is affected, or when `run-all` is `true` |
| `tests` | The same ids, space-separated. Long lists don't fit an environment variable (128 KB): use `tests-file` |
| `summary` | One line: `100/300 tests selected (66% not run)`, or `300/300 tests selected (whole suite: pom.xml changed)`. Also shown as the run's notice |
| `selected`, `total` | Tests to run (all of them when `run-all` is `true`) and tests the recorded coverage knows. Empty when there's no coverage yet |
| `graph` | The graph this run used |

## Custom runners

Runners are detected from `go.mod`, `Cargo.toml`, a `pom.xml` or Gradle build, a `package.json`
that uses Jest or Vitest, and a pytest configuration (`pytest.ini`, `pytest.toml`, `[tool.pytest]` or
`[tool.pytest.ini_options]` in `pyproject.toml`, `[tool:pytest]` in `setup.cfg`, `[pytest]` in
`tox.ini`, or a top-level `conftest.py`). A Python project with none of these (pytest on its
defaults, or a `unittest` suite pytest can run) names its runner in `.auryn/tests.toml`:

```toml
[[runner]]
kind = "pytest"
```

Any other test suite works too, in any language, if you can give two commands: one that lists the
tests, and one that runs a single test and writes its coverage as LCOV, Cobertura or Go coverage.
For example, a C project's suite can run each test against a binary built with `--coverage` and
convert the result with `lcov`. List the runner in `.auryn/tests.toml`:

```toml
[[runner]]
name = "integration"
kind = "command"                          # or pytest | go | cargo
root = "tests/integration"
list = "./list_tests.sh"                  # prints one test id per line
run  = "./run_one.sh {id} {coverage_out}" # runs one test, writes its coverage to {coverage_out}
format = "lcov"                           # lcov | cobertura | go
```

When no runner is found, the push run fails the job and builds no graph, so pull requests keep
running the whole suite.

If your `.gitignore` ignores `.auryn/`, let this one file through:

```gitignore
**/.auryn/*
!/.auryn/tests.toml
```

## Using your own FalkorDB

The cache keeps the graph private to CI. To use it from elsewhere too, for example from your team's
coding agents through Auryn's MCP server, keep it on a [FalkorDB](https://www.falkordb.com)
instance instead: [FalkorDB Cloud](https://app.falkordb.cloud), or your own
(`docker run -d -p 6379:6379 -v falkordb-data:/data falkordb/falkordb:latest`), reachable from your
runners. Add the host as a repository variable and the password as a secret:

```yaml
        with:
          falkordb-host: ${{ vars.FALKORDB_HOST }}
          falkordb-password: ${{ secrets.FALKORDB_PASSWORD }}
```

The default branch's graph is then `<graph>`, and each pull request gets a copy, `<graph>__pr-<n>`,
deleted when it closes. Pull requests from forks get no secrets, so they can't reach a
password-protected instance (they run the whole suite).

<details><summary>Changing the installed language plugins</summary>

When a language's plugin is no longer installed, the graph keeps that language's nodes. If its
files are gone too, or after the upgrade from v1.1 (which installed every plugin, infrastructure
ones included), those nodes can only add tests. If you leave out a language with `languages:` while
its files are still there, delete the graph so the next push rebuilds it: its nodes would stop
following edits to those files.
</details>

## Troubleshooting

**Every pull request runs the whole suite.** The summary line says why, after `whole suite:`.
The usual causes:
- the first push run hasn't finished yet, or it failed: check the latest run on the default branch;
- no run on the default branch for 7 days (no push, no nightly run), so GitHub dropped the cache
  entry: the next push rebuilds it;
- the pull request changes a build or dependency file, or code every test depends on (see
  [Safety](#safety)).

**The same tests run on every pull request.** They failed in the last recording on the default
branch, and a failed test runs until it passes. The pull request's report gives "failed last run"
as their reason, and the push run's log shows why they failed. Fix them, or skip them in CI.

**The first push run times out.** It records every test, one at a time. Raise `timeout-minutes`,
and for pytest install `pytest-xdist` so it uses every core.

**"No tests affected", but I changed code.** No recorded test runs the changed lines. The report
lists such functions as run by no known test. Add a test for them, or rely on the nightly full run.

**The push run fails with no runner found.** Your runner wasn't detected: name it in
`.auryn/tests.toml` (see [Custom runners](#custom-runners)).

**The comment doesn't appear.** The job needs `pull-requests: write`, and pull requests from forks
get a read-only token. The selection itself still works.

## Limits

- **Windows and Intel macOS runners** can't run the embedded FalkorDB. Use
  [your own FalkorDB](#using-your-own-falkordb) there.
- **Test ids are file-based** (`path::test`). For Go, Rust and Java, the workflow turns them into
  the runner's own arguments, as shown in [Other languages](#other-languages).

## Developing the action

See [dev/README.md](dev/README.md). It runs the whole flow locally with
[act](https://github.com/nektos/act) against real projects.

## License

[MIT](LICENSE)

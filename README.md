# auryn-test-impact

Run only the tests a pull request needs.

This GitHub Action keeps a code graph of your repository, built by [Auryn](https://github.com/FalkorDB/Auryn),
with the coverage of every test attached to it. On each pull request it reads the diff, finds the
code that changed, and outputs the tests that run that code. Your workflow runs those tests and
skips the rest. The graph lives in your repository's Actions cache: there is no server to set up.

## What it saves

We replayed 47 real code commits from three open-source projects. Each commit ran its full test suite,
then only the tests Auryn selected. These are the averages per commit:

| Project | Suite | Full run | Auryn's step | Selected tests | Time saved |
|---|---|---|---|---|---|
| [networkx](https://github.com/networkx/networkx) (Python) | 5,045 tests | 5 min | 1.5 s | 1.4 min | **71%** |
| [FalkorDB](https://github.com/FalkorDB/FalkorDB) (Rust + Python) | 2,815 tests | 25 min | 9 s | 19 min | **27%** |
| [Prometheus](https://github.com/prometheus/prometheus) (Go) | 2,236 tests | 29 min | 6 s | 8 min | **73%** |

- **Auryn's step** updates the graph and picks the tests, measured with the current version.
  Installing Auryn adds a few seconds (with uv; 5–7 s measured here).
- **0 tests missed:** every test that needed to run was selected.
- **On a single commit the gap can be much larger.** On 3 of FalkorDB's 12 commits, 7 to 17 tests
  ran (about 2.5 min) instead of the 24 min full run. On a Prometheus text-parser fix, 15 of 2,242
  tests ran in under a second.
- **The averages are conservative.** FalkorDB's includes 7–8 tests that always fail on our machine;
  a failed test re-runs on every change (see [Safety](#safety)), about 1.5 min each time. Without
  them it saves 31%. networkx's was scored against coverage recorded before the action learned
  which code runs at import, so 283 functions count as code every test depends on, and a change to
  any of them runs the whole suite. We haven't yet re-measured it on coverage the action records.
- **A commit that changes a dependency file runs everything,** as described under [Safety](#safety).
  Prometheus's 3 dependency bumps and networkx's 3 `pyproject.toml` changes did; their rows leave
  them out, as they leave out commits that changed only docs or CI.

## Safety

A skipped test that should have run is a bug that reaches your main branch, so when the action
isn't sure, it runs more:

- **Coverage is recorded, not guessed.** The action runs the tests and records the exact lines
  each one executes, including the code its test file runs as it's imported: on every push to the
  default branch, the tests that push affects; nightly, all of them. A test is skipped only when
  none of its lines changed. Code every test depends on (what runs when your package is imported)
  runs the whole suite when it changes.
- **A new or changed test always runs.**
- **A test that failed last time runs again,** until it passes. That includes a test that fails
  only in your CI environment (a missing tool, running as root): fix or skip it there, or it runs
  on every pull request.
- **The whole suite runs** when the change could affect any test:
  - a build or dependency file changed (`pyproject.toml`, `go.mod`, `Cargo.toml`, a lock file, a `Makefile`…);
  - a git submodule moved to another commit;
  - any other file at the top of the repository changed, other than documentation, licences and
    lint settings.

  - the change affects 90% of the tests or more (`run-all-above`): little is left to save.

  In that case the action sets `run-all` to `true` and leaves the list empty. Your workflow runs
  its usual command (`pytest`, `go test ./...`, `cargo test`); it doesn't get a list of every test.
- **A config or data file in a subfolder** runs every test under that folder.
- **No graph to read** (the first pull request before any push, or a cache entry that expired)
  runs the whole suite. The next push to the default branch builds the graph again.
- **If the action itself fails,** the workflow in [step 1](#1-add-the-workflow) runs the whole suite.

The nightly run in [step 1](#1-add-the-workflow) is also your full-suite run. It catches what
coverage can't see, such as a test that depends on timing or on another test's leftovers.

## What's supported

| | |
|---|---|
| Test runners | **pytest** (with `pytest-cov`), **go test**, **cargo test** (with `llvm-tools-preview`), **JUnit** on **Maven** or **Gradle** (needs a JDK), **Jest** and **Vitest** (a test is a test file; Vitest needs a coverage provider such as `@vitest/coverage-v8`), plus any other runner that can run one test at a time and write LCOV, Cobertura or Go coverage ([custom runners](#custom-runners)) |
| Events | `push` to the default branch; `pull_request` when opened, synchronized, reopened or closed |
| Runners | Linux runners, GitHub-hosted or self-hosted (x86_64 or arm64, glibc 2.34+: Ubuntu 22.04 and later) |
| Graph storage | The repository's Actions cache, or [your own FalkorDB](#using-your-own-falkordb) |

## Set it up

This takes a few minutes. The example uses a Python project with pytest; [step 1](#1-add-the-workflow)
shows the change for Go and Rust.

### 1. Add the workflow

Create `.github/workflows/tests.yml`:

```yaml
name: tests
on:
  push:
    branches: [main]                      # your default branch
  schedule:
    - cron: "0 3 * * *"                   # nightly: the whole suite, every test's coverage recorded again
  pull_request:
    types: [opened, synchronize, reopened, closed]   # "closed" clears the PR's cache entries

permissions:
  contents: read
  actions: write                          # to replace the graph's cache entry, not pile them up

concurrency:                              # one run per PR at a time
  group: tests-${{ github.event.pull_request.number || github.ref }}
  # a new push replaces a PR's run; on the default branch runs queue, so a push never cancels
  # the update that saves the graph
  cancel-in-progress: ${{ github.event_name == 'pull_request' }}

jobs:
  test:
    runs-on: ubuntu-latest
    timeout-minutes: 60   # a bound for the first full coverage run; set it from your suite's time
    steps:
      - uses: actions/checkout@v4

      - uses: actions/setup-python@v5
        if: github.event.action != 'closed'
        with:
          python-version: "3.12"
      - run: pip install -e . pytest pytest-cov pytest-xdist
        if: github.event.action != 'closed'

      - id: auryn
        uses: FalkorDB/auryn-test-impact@v1
        # On a pull request a failure falls back to the whole suite (next step); on the default
        # branch it fails the job, so a graph that stopped updating doesn't go unnoticed.
        continue-on-error: ${{ github.event_name == 'pull_request' }}

      - name: Run the selected tests
        if: github.event_name == 'pull_request' && github.event.action != 'closed'
        env:
          TESTS_FILE: ${{ steps.auryn.outputs.tests-file }}   # one test id per line
          ALL: ${{ steps.auryn.outcome != 'success' || steps.auryn.outputs.run-all == 'true' }}
        run: |
          if [ "$ALL" = true ]; then pytest
          elif [ -s "$TESTS_FILE" ]; then xargs -r -d '\n' -a "$TESTS_FILE" pytest   # one id per line: ids can hold spaces
          else echo "No tests affected."; fi
```

The plain checkout is enough: Auryn reads it in place, and fetches the commits it compares against
(the graph's last commit and, on a pull request, its base) without their history. The setup steps
install what your tests need, as your current workflow already does. For Go, Rust and Java, the setup
and the last step change:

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

<details><summary><b>Java (Maven or Gradle)</b>: test ids are <code>path/FooTest.java::FooTest::method</code></summary>

JUnit 5 tests (any JUnit Platform engine; JUnit 4 through `junit-vintage-engine`). Auryn adds
JaCoCo's agent and its own to the test JVMs while it records; your build needs no change.

```yaml
      - uses: actions/setup-java@v4
        if: github.event.action != 'closed'
        with:
          distribution: temurin
          java-version: 21        # the JDK your build already uses
          cache: maven            # or gradle
```

The ids become `-Dtest=org.ex.FooTest#a+b,org.ex.FooTest$Inner#c` (Maven) or `--tests` filters (Gradle).
The package comes from each test file's `package` line:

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

### 2. Merge it to the default branch

The first push to the default branch builds the graph and records every test's coverage. That run
is slower than your normal suite, because it records each test's coverage apart, and so is the
nightly one. With `pytest-xdist` installed it runs on every core: networkx takes about 2½ minutes
on a 4-core runner, instead of 11 on one. Each later push updates only what changed and runs only the tests it affects.

Until this has run once, pull requests run the whole suite.

### 3. Open a pull request

The **Run the selected tests** step runs only the affected tests. The job's summary page holds
the report, and a notice on the pull request's checks gives its headline:

```
14 / 312 tests selected (95% not run)
- Estimated time saved: ~6 min (the unselected tests' time at the last recording).
- Coverage: every changed function is run by a known test, and those tests are selected.
Why these tests:
- 14: run the changed code
▸ The tests
```

- **Time saved** is an estimate: the time the tests not selected took when their coverage was last
  recorded (Auryn records it, from FalkorDB/Auryn#1093 on, for pytest, Jest, Vitest, Go, Cargo and custom runners; not yet
  for JUnit). Before any time is recorded it says so.
- **Coverage** is stated, not scored: either every changed function is run by a known test, or the
  report lists the changed functions no test runs.
- The list itself is folded under **The tests**, with the reason each one was picked.

#### A comment on the pull request (optional)

With `comment: true`, the action keeps one short comment on the pull request, edited in place on
each push (left alone when the numbers haven't changed):

> **Auryn test impact:** 186 / 1,240 tests selected · ~42 min saved
>
> 3 changed functions run by no known test.
>
> [Details →](#) *(the run's summary page)*

The middle line shows only when some changed code has no test. The comment needs
`pull-requests: write`. Grant it only to a job that runs this action and none of the pull
request's code: a job that builds or runs that code would hand the token to it. Selecting tests
runs no pull request code (Auryn parses it), so on pull requests one job can select and comment,
and pass `tests` and `run-all` to the job that runs them:

```yaml
jobs:
  select:                                 # runs none of the pull request's code
    if: github.event_name == 'pull_request'
    runs-on: ubuntu-latest
    permissions:
      contents: read
      actions: write
      pull-requests: write                # this job only
    outputs:
      tests: ${{ steps.auryn.outputs.tests }}
      run-all: ${{ steps.auryn.outputs.run-all }}
    steps:
      - uses: actions/checkout@v4
      - id: auryn
        uses: FalkorDB/auryn-test-impact@v1
        with:
          comment: true
```

A pull request from a fork gets a read-only token: the job then notes that it couldn't comment
and carries on.

## How it works

- **Default branch:** every push updates the graph to the new commit, reading only the files that
  changed, and runs again the tests the push affects, to record their coverage. Every other test's
  coverage still holds: nothing it runs changed. The nightly run records every test again.
- **Pull requests:** every run starts from the default branch's newest graph, with the coverage
  recorded there so far, and moves it to the PR's latest commit (a delta sync: seconds). A pull
  request saves no graph of its own, so a later recording on the default branch is never hidden
  from it. Tests are selected from the diff between the PR and the commit it branched off.
- **The cache:** one entry for the default branch (a few MB; FalkorDB's graph is 17 MB). Each push
  replaces it. GitHub drops entries unused for 7 days.
- **Selection:** a test runs when the lines it executed changed. A change that touches only
  comments, blank lines or docstrings can't change any test's outcome, so it runs nothing.

## Inputs and outputs

| Input | Default | |
|---|---|---|
| `graph` | `owner/repo` | The graph's name (and its cache key's) |
| `falkordb-host` | | [Your own FalkorDB](#using-your-own-falkordb) instead of the cache |
| `falkordb-port`, `falkordb-username`, `falkordb-password`, `falkordb-ssl` | `6379`, , , `false` | Its connection |
| `pr-graph-ttl` | `7d` | Own FalkorDB only: delete a PR's graph after this long without a run |
| `run-all-above` | `90` | Run the whole suite when a change affects this percentage of the tests or more |
| `runners` | *(detected)* | Which runners record coverage, e.g. `cargo` or `pytest go` |
| `default-branch` | the repository's | |
| `auryn-version` | latest | Pin an Auryn version |
| `languages` | detected | Auryn language plugins to install, space-separated (`typescript`, `python rust`). By default, the ones for the file types in the repository |
| `comment` | `false` | `true`: keep one short comment on the pull request with the numbers and a link to the report. Needs `pull-requests: write` |

| Output | |
|---|---|
| `tests-file` | A file of the test ids to run, one per line. Empty when nothing is affected, or when `run-all` is `true` |
| `tests` | The same ids, space-separated. Long lists don't fit an environment variable (128 KB); use `tests-file` |
| `run-all` | `true` when the change needs the whole suite |
| `graph` | The graph this run used |
| `summary` | One line for a pull request: `100/300 tests selected (66% not run)`, or `300/300 tests selected (whole suite: pom.xml changed)`. It's also the run's notice |
| `time-saved` | The estimated seconds saved: the time the tests not selected took when last recorded. `0` when the whole suite runs (nothing saved); empty when unknown (a selection, but no test has a recorded time yet) |
| `selected`, `total` | The two numbers: tests to run (all of them when `run-all` is `true`) and tests the recorded coverage knows. Empty when there's no coverage to count from yet (`summary` then says `all tests selected (whole suite: …)`) |

## Using your own FalkorDB

The cache keeps the graph private to CI. To query it from elsewhere too, for example from your
team's coding agents through Auryn's MCP server, keep it on a [FalkorDB](https://www.falkordb.com)
instance instead: [FalkorDB Cloud](https://app.falkordb.cloud) or your own
(`docker run -d -p 6379:6379 -v falkordb-data:/data falkordb/falkordb:latest`), reachable from
your runners. Add the host as a repository variable and the password as a secret, and pass them:

```yaml
        with:
          falkordb-host: ${{ vars.FALKORDB_HOST }}
          falkordb-password: ${{ secrets.FALKORDB_PASSWORD }}
```

The default branch's graph is then `<graph>`, and each pull request gets a copy, `<graph>__pr-<n>`,
deleted when it closes. When a language's plugin is no longer installed, the graph keeps that language's nodes. If its
files are gone too, or after the upgrade from v1.1 (which installed every plugin, infrastructure
ones included), those nodes can only add tests. If you leave out with `languages:` a language
whose files are still there, delete the graph so the next push rebuilds it: its nodes would
stop following edits to those files. Pull requests from forks get no secrets, so they can't reach a
password-protected instance.

## Custom runners

Runners are detected from `go.mod`, `Cargo.toml` and a pytest configuration: `pytest.ini`,
`pytest.toml`, `[tool.pytest]` or `[tool.pytest.ini_options]` in `pyproject.toml`, `[tool:pytest]` in
`setup.cfg`, `[pytest]` in `tox.ini`, or a `conftest.py` at the top of the repository. A Python project
with none of these (pytest running on its defaults, or a `unittest` suite pytest can run) names its
runner in `.auryn/tests.toml`:

```toml
[[runner]]
kind = "pytest"
```

When no runner is found, the push to the default branch fails the job and builds no graph, so pull
requests keep running the whole suite.

To pick runners yourself, or to add one the action doesn't know, list them in `.auryn/tests.toml`:

```toml
[[runner]]
name = "integration"
kind = "command"                          # or pytest | go | cargo
root = "tests/integration"
list = "./list_tests.sh"                  # prints one test id per line
run  = "./run_one.sh {id} {coverage_out}" # runs one test, writes its coverage
format = "lcov"                           # lcov | cobertura | go
```

If your `.gitignore` ignores `.auryn/`, let this one file through:

```gitignore
**/.auryn/*
!/.auryn/tests.toml
```

## Limits

- **Windows and Intel macOS runners** can't run the embedded FalkorDB; use your own FalkorDB there.
- **Test ids are file-based** (`path::test`). For Go and Rust, the workflow turns them into the
  runner's own arguments, as shown in step 1.

## Developing the action

See [dev/README.md](dev/README.md). It runs the whole flow locally with
[act](https://github.com/nektos/act) against real projects.

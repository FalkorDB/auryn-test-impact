# Auryn test impact

**Run only the tests a pull request needs.**

Most changes touch a small part of the code, yet CI runs every test on every pull request. This
action finds the tests that actually run the changed code, and your workflow runs only those.

- **On pushes to your default branch,** it records which code each test runs, in a code graph
  built by [Auryn](https://github.com/FalkorDB/Auryn).
- **On each pull request,** it finds the changed functions in the graph and lists the tests that
  run them.
- **When it isn't sure, it runs everything** (see [Safety](#safety)).

The graph lives in your repository's Actions cache: no server, no account.

## What it saves

A typical pull request touches a few functions, and only a handful of tests run them. Real fixes
from four open-source projects, each run with the full suite and then with only the tests Auryn
selected:

| Project | The change | Tests run | Full suite | Selected tests |
|---|---|---|---|---|
| [Prometheus](https://github.com/prometheus/prometheus) (Go) | [text-parser fix](https://github.com/prometheus/prometheus/pull/20712) | 18 of 2,242 | 29 min | **0.4 s** |
| [networkx](https://github.com/networkx/networkx) (Python) | [Kosaraju bug fix](https://github.com/networkx/networkx/pull/9021) | 4 of 5,051 | 5.4 min | **0.01 s** |
| [FalkorDB](https://github.com/FalkorDB/FalkorDB) (Rust + Python) | [B-tree page merge fix](https://github.com/FalkorDB/FalkorDB/pull/4163) | 17 of 3,005 | 24 min | **2.5 min** |
| [Valkey](https://github.com/valkey-io/valkey) (C, Tcl suite) | [listpack fix](https://github.com/valkey-io/valkey/pull/5725) | 10 of 245 test files | 25 min | **5 min** |

- **No test was missed,** on these or on any other commit we replayed.
- **Auryn's own step takes seconds** (1–11 s here).
- **Across all 56 code commits** we replayed, including the broad ones, the selected tests took
  27–73% less time than the full suite.

<details><summary>How these were measured</summary>

- networkx, Prometheus and FalkorDB ran on our machines; times are the sum of each test's own time.
  Valkey ran on GitHub's runners in a fork: the time is its plain Linux test job, build included,
  on the same commit. Valkey's Tcl suite is set up as a [custom runner](docs/custom-runners.md)
  with per-test-file C coverage.
- FalkorDB's 2.5 min is 11 tests that fail on our machine (a failed test runs on every change,
  see [Safety](#safety)); the other 6 took 6 s.
- Averages per commit, leaving out commits that change a dependency or build file (they run
  everything) and commits that changed only docs or CI:

  | Project | Commits | Suite | Full run | Selected tests | Time saved |
  |---|---|---|---|---|---|
  | Prometheus | 11 | 2,236 tests | 29 min | 8 min | 73% |
  | networkx | 24 | 5,045 tests | 5 min | 1.4 min | 71% |
  | Valkey | 9 | 246 test files | 26 min | 15.6 min | 40% |
  | FalkorDB | 12 | 2,815 tests | 25 min | 19 min | 27% (31% without the failing tests) |
</details>

## Quick start

You need tests that already run in GitHub Actions with a [supported runner](#whats-supported), on
Linux runners. This example is for Python with pytest; for Go, Rust, JavaScript/TypeScript or Java,
change the two marked steps as shown in [Other languages](docs/languages.md).

**1. Add `.github/workflows/tests.yml`:**

```yaml
name: tests
on:
  push:
    branches: [main]                      # your default branch
  schedule:
    - cron: "0 3 * * *"                   # nightly: the whole suite, all coverage recorded again
  workflow_dispatch:                      # the same, by hand, on the default branch
  pull_request:
    types: [opened, synchronize, reopened, closed]   # "closed" cleans up the PR's cache entries

permissions:
  contents: read
  actions: write                          # replaces the graph's cache entry instead of adding more
  pull-requests: write                    # the comment with the numbers on each pull request

concurrency:                              # one run per PR; on the default branch, runs queue
  group: tests-${{ github.event.pull_request.number || github.ref }}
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
        continue-on-error: ${{ github.event_name == 'pull_request' }}   # on a PR, a failure runs everything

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

**2. Merge it to your default branch.** The first run records the coverage of every test, one at a
time, so it's slower than your usual suite (with `pytest-xdist` it uses every core). It happens
once: later pushes re-run only the tests a push affects. Until it finishes, pull requests run
everything.

**3. Open a pull request.** Only the affected tests run, and the pull request gets one short
comment, updated on each push:

> **Auryn test impact:** 14 / 312 tests selected
>
> [Details →](#) *(the run's summary page)*

The run's summary page has the full report: each selected test with the reason it was picked, and
any changed function that no test runs. Pull requests from forks get a read-only token, so they get
the report but no comment. To keep `pull-requests: write` away from the job that runs your tests,
use the [several test jobs](#recipes) recipe, or set `comment: false` and drop the permission.

## Safety

A skipped test that should have run is a bug that reaches your main branch, so when in doubt, the
action runs more:

- **Coverage is recorded, not guessed:** a test is skipped only when none of the lines it ran
  changed.
- **New and changed tests always run,** and so does a test that failed last time, until it passes.
- **The whole suite runs** (`run-all` is `true`) when a build or dependency file changes
  (`pyproject.toml`, `go.mod`, a lock file, a `Makefile`…), a submodule moves, code every test
  depends on changes, the change affects 90% of the tests or more, there's no graph yet, or the
  action fails.
- **A config or data file in a subfolder** runs every test under that folder.

Keep the nightly full run: coverage can't see everything, such as a test that depends on timing or
on another test's leftovers.

## What's supported

| | |
|---|---|
| Test runners | **pytest** (with `pytest-cov`), **go test**, **cargo test** (with `llvm-tools-preview`), **JUnit** on **Maven** or **Gradle**, **Jest**, **Vitest** (with a coverage provider), and [any runner](docs/custom-runners.md) that can run one test and write LCOV, Cobertura or Go coverage |
| Runners | Linux, GitHub-hosted or self-hosted (x86_64 or arm64, Ubuntu 22.04 and later) |
| Graph storage | The repository's Actions cache, or [your own FalkorDB](docs/own-falkordb.md) |

## Recipes

<details><summary><b>Several test jobs</b> (a matrix, sanitizers, platforms): select once, pass the list on</summary>

The selecting job runs none of the pull request's code (Auryn only parses it), so it alone holds
`pull-requests: write`; the test jobs get only what they ask for (with workflow-wide permissions
as in the quick start, give `test` its own `permissions: contents: read`). The ids travel as a JSON list, so an id with spaces stays whole.

```yaml
jobs:
  select:
    if: github.event_name == 'pull_request' && github.event.action != 'closed'
    runs-on: ubuntu-latest
    permissions:
      contents: read
      actions: write
      pull-requests: write
    outputs:
      tests: ${{ steps.list.outputs.tests }}
      run-all: ${{ steps.auryn.outputs.run-all || 'true' }}   # no output (a failure): run all
    steps:
      - uses: actions/checkout@v4
      - id: auryn
        uses: FalkorDB/auryn-test-impact@v1
        continue-on-error: true
      - id: list
        env:
          TESTS_FILE: ${{ steps.auryn.outputs.tests-file }}
        run: echo "tests=$(jq -Rsc 'split("\n") | map(select(length > 0))' < "${TESTS_FILE:-/dev/null}")" >> "$GITHUB_OUTPUT"

  test:
    needs: select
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

Keep the push and nightly runs, which record coverage, in a job like the quick start's. Job outputs
are limited to 1 MB in all; for a larger selection, run the tests in the job that selects them.
</details>

<details><summary><b>Run everything on one pull request</b>, or turn the action off</summary>

Skip the action's step on a label or a repository variable; the quick start's last step then runs
the whole suite. The label takes effect on the pull request's next push.

```yaml
      - id: auryn
        if: vars.TEST_IMPACT != 'off' && !contains(github.event.pull_request.labels.*.name, 'full-ci')
        uses: FalkorDB/auryn-test-impact@v1
```
</details>

<details><summary><b>Pin a version</b></summary>

`@v1` follows the latest 1.x release. To pin one, use its commit SHA and let Dependabot update it:

```yaml
        uses: FalkorDB/auryn-test-impact@f7bf9f77ab5859710630eaa2e46361f6e892e81d  # v1.5.3
```
</details>

## Inputs and outputs

All inputs are optional.

| Input | Default | |
|---|---|---|
| `comment` | `true` | Keep one short comment on the pull request with the numbers. Needs `pull-requests: write`; without it, the run only notes that it couldn't comment |
| `run-all-above` | `90` | Run the whole suite when a change affects this percentage of the tests or more |
| `runners` | detected | Which runners record coverage, e.g. `cargo` or `pytest go` |
| `languages` | detected | Auryn language plugins to install, e.g. `typescript` or `python rust` |
| `default-branch` | the repository's | The branch whose graph pull requests start from |
| `graph` | `owner/repo` | The graph's name (and its cache key's) |
| `auryn-version` | latest | Pin an Auryn version |
| `python` | `python3` | Python 3.12+ for Auryn itself; one is downloaded if it's older |
| `github-token` | `github.token` | Cleans up old cache entries and posts the comment |
| `falkordb-host`, `-port`, `-username`, `-password`, `-ssl`, `pr-graph-ttl` | | [Your own FalkorDB](docs/own-falkordb.md) instead of the cache |

| Output | |
|---|---|
| `run-all` | `true` when the change needs the whole suite |
| `tests-file` | A file of the test ids to run, one per line. Empty when nothing is affected or `run-all` is `true` |
| `tests` | The same ids, space-separated (a long list doesn't fit an environment variable: use `tests-file`) |
| `summary` | One line, e.g. `100/300 tests selected (66% not run)` or `300/300 tests selected (whole suite: pom.xml changed)` |
| `selected`, `total` | Tests to run, and tests the recorded coverage knows |
| `graph` | The graph this run used |

## Troubleshooting

- **Every pull request runs the whole suite.** The summary line says why, after `whole suite:`.
  Usually the first push run hasn't finished, or failed; or nothing ran on the default branch for
  7 days, so GitHub dropped the cache entry (the next push rebuilds it).
- **The same tests run on every pull request.** They failed in the last recording: the report gives
  "failed last run" as the reason. Fix them, or skip them in CI.
- **The first push run times out.** It records every test one at a time: raise `timeout-minutes`,
  and for pytest install `pytest-xdist`.
- **"No tests affected", but I changed code.** No recorded test runs those lines, and the report
  lists them. Add a test, or rely on the nightly full run.
- **The push run fails with "no runner found".** Name your runner in `.auryn/tests.toml`: see
  [Custom runners](docs/custom-runners.md).
- **Windows or Intel macOS runners** can't run the embedded FalkorDB: use
  [your own](docs/own-falkordb.md).

## More

- [Other languages](docs/languages.md): Go, Rust, JavaScript/TypeScript, Java
- [Custom runners](docs/custom-runners.md): any test suite, in any language
- [Your own FalkorDB](docs/own-falkordb.md): keep the graph on a server, where your coding agents can query it too
- [Developing the action](dev/README.md)

[MIT](LICENSE)

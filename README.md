# Auryn test impact

**Run only the tests a pull request needs, and get to green in a fraction of the time.**

Most changes touch a small part of the code, yet CI runs every test on every pull request. This
action knows which tests run which code, so each pull request runs just the tests its change
reaches. Add one step to your workflow; nothing else changes.

- **On pushes to your default branch,** it records which code each test runs, in a code graph
  built by [Auryn](https://github.com/FalkorDB/Auryn).
- **On each pull request,** it finds the changed functions in the graph and picks the tests that
  run them.
- **Safe by design:** whenever a change could reach everything, the whole suite runs
  (see [Safety](#safety)).

No server, no account, no setup beyond the workflow: the graph lives in your repository's Actions
cache.

## What it saves

Real, merged fixes from four open-source projects, each run with the full suite and then with only
the tests Auryn picked:

| Project | The fix | Tests run | Full suite | With Auryn | Saved |
|---|---|---|---|---|---|
| [Prometheus](https://github.com/prometheus/prometheus) (Go) | [text-parser fix](https://github.com/prometheus/prometheus/pull/20712) | 18 of 2,242 | 29 min | **0.4 s** | **99.9%** |
| [networkx](https://github.com/networkx/networkx) (Python) | [Kosaraju bug fix](https://github.com/networkx/networkx/pull/9021) | 4 of 5,051 | 5.4 min | **0.01 s** | **99.9%** |
| [FalkorDB](https://github.com/FalkorDB/FalkorDB) (Rust + Python) | [B-tree page merge fix](https://github.com/FalkorDB/FalkorDB/pull/4163) | 17 of 3,005 | 24 min | **2.5 min** | **90%** |
| [Valkey](https://github.com/valkey-io/valkey) (C, Tcl suite) | [listpack fix](https://github.com/valkey-io/valkey/pull/5725) | 10 of 245 test files | 25 min | **5 min** | **79%** |

- **Every test a change needed was selected,** on every commit we replayed.
- **Auryn's own step takes seconds.**
- **It pays off on every kind of change:** averaged over 56 real commits, broad ones included,
  test time drops by up to 73%.

<details><summary>How these were measured</summary>

Each commit was run twice: with the full suite and with Auryn's selection. Prometheus, networkx
and FalkorDB ran on one machine, timed by the tests' own run time. Valkey ran on GitHub's runners,
timed by the whole CI test job, build included.
</details>

## Quick start

Add a few lines to the workflow that already runs your tests: the trigger, two permissions, a
concurrency group, Auryn's step, and a new test command. This example is
for Python with pytest; for Go, Rust, JavaScript/TypeScript or Java, see
[Other languages](docs/languages.md).

**1. Edit your test workflow** (the lines marked ← are new or changed):

```yaml
on:
  push:
    branches: [main]                          # ← your default branch: Auryn records coverage here
  pull_request:

permissions:
  contents: read
  actions: write                              # ← Auryn keeps its graph in the Actions cache
  pull-requests: write                        # ← a short comment on each pull request

concurrency:                                  # ← a new push to a pull request cancels its outdated
                                              #   run; each push to main runs on its own, never
                                              #   cancelled (merge queue groups: see Recipes)
  group: tests-${{ github.event_name == 'push' && github.sha || github.ref }}
  cancel-in-progress: ${{ github.event_name == 'pull_request' }}

jobs:
  test:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v7
      - uses: actions/setup-python@v7
        with:
          python-version: "3.12"
      - run: pip install -e . pytest pytest-cov    # ← pytest-cov

      - id: auryn                             # ←
        uses: FalkorDB/auryn-test-impact@v1
        continue-on-error: true               # if it fails, every test runs

      - name: Run the tests                   # ← was: pytest
        env:
          # no plugin (a failure, or Auryn before 1.9.7): run every test
          ALL: ${{ steps.auryn.outcome != 'success' || steps.auryn.outputs.run-all != 'false' || steps.auryn.outputs.pytest-plugin-dir == '' }}
          SELECT: ${{ steps.auryn.outputs.pytest-plugin-dir }}
        run: |
          if [ "$ALL" = true ]; then pytest
          elif [ -s "$SELECT/auryn_tests.txt" ]; then PYTHONPATH="$SELECT${PYTHONPATH:+:$PYTHONPATH}" pytest -p auryn_select
          else echo "No tests affected."; fi
```

Pushes to your default branch still run every test; pull requests run only the ones they need.
A small pytest plugin the action writes (`auryn_select`, standard library only, nothing to install)
makes pytest collect only the selected test files and run only the selected tests. A test module
skipped at import in this job (`pytest.importorskip` of an optional dependency it lacks) is reported
as skipped; given the test ids themselves, pytest would stop with "found no collectors". When every
selected test is skipped here, the plugin turns pytest's exit code 5 into 0; an import error or a
failing test still fails the job. Ids that don't fit the job's checkout never pass with nothing run
(Auryn 1.15.4+): when none of the selected paths exists (a container built from a subfolder), every
test runs. Keep your usual pytest options and paths: the plugin
narrows what they collect.

Each push to the default branch gets a concurrency group of its own. In a shared one
(`tests-${{ github.ref }}`), GitHub keeps one pending run and cancels the one before it, even without
`cancel-in-progress`, so the middle run of three quick merges would be dropped, its full suite with
it. Two pushes' recordings may now overlap: each records its own commit, and the next push catches
up from the graph saved last.

**2. Merge it.** The first push records the coverage of every test, one at a time, so it takes
longer than your usual suite (add `pytest-xdist` to the install and it uses every core). It happens once:
later pushes record only what they change. A push that changes a file needing the whole suite (a
lockfile, a build file) records every test again; with `full-recording: code`, only one that changes
such code (code run once per process, a build-time generator) does, and the scheduled run records
every test as the backstop. A change to a CI workflow file (`.github/workflows/`, `.github/actions/`,
or a GitLab, CircleCI, Azure Pipelines, Buildkite, Travis, AppVeyor, Bitbucket, Drone, Cirrus,
Tekton or Woodpecker config, a `Jenkinsfile`) runs the whole suite on a pull request ("a CI workflow:
it can change the environment the tests run in"; Auryn 1.15.4+). On a push it re-records every test
with `full-recording: any`, but not with `code`: CI files aren't code. Dependabot's, Codecov's or
the labeler's config, `CODEOWNERS` and templates still select only the tests naming them.

**3. Open a pull request.** Only the affected tests run, and the pull request gets one short
comment, updated on each push:

> **Auryn test impact:** 14 / 312 tests selected
>
> [Details →](#) *(the run's summary page)*

The run's summary page has the full report: each selected test with the reason it was picked, and
any changed function that no test runs. Pull requests from forks get a read-only token, so they get
the report but no comment, unless you add the [comments on fork pull requests](#recipes) recipe. To keep `pull-requests: write` away from the job that runs your tests,
use the [several test jobs](#recipes) recipe, or set `comment: false` and drop the permission.

**Using Codecov or Coveralls?** A pull request that runs a few tests uploads a fraction of the
coverage, which a project coverage gate reads as a drop. Two lines carry the skipped tests'
coverage forward: see [Coverage gates](docs/coverage-gates.md).

## Safety

A skipped test that should have run is a bug that reaches your main branch, so when in doubt, the
action runs more:

- **Coverage is recorded, not guessed:** a test is skipped only when none of the lines it ran
  changed.
- **New and changed tests always run,** and so does a test that failed last time, until it passes.
- **The whole suite runs** (`run-all` is `true`) when a build or dependency file changes
  (`pyproject.toml`, `go.mod`, a lock file, a `Makefile`…), a submodule moves, code every test
  depends on changes, a file other than documentation is renamed or moved without an edit, the change affects 90% of the
  tests or more, there's no graph yet, or the action fails.
- **A config or data file in a subfolder** runs every test under that folder.
- **A change to documentation alone runs no test** (`.md`, `.rst` or `.adoc` files, outside test and
  test-data folders). If
  some of your tests read your documents, name them under `always` in
  [`.auryn/tests.toml`](https://github.com/FalkorDB/Auryn/blob/main/docs/cli.md#coverage-collect): they then run on every change.
- **A new Python module** runs the tests that may load it, and every test near it when that can't be told.
- **A test whose coverage can't be fully recorded** runs on every change: one that starts a process Auryn can't
  measure, or a Go test that has the `go` tool build or run code.
- **A graph the cache can't load** (one a newer Auryn or FalkorDB saved, read after moving back to
  an older release of the action; a damaged save) is set aside: a pull request runs the whole suite ("the
  cached graph couldn't be loaded"), and the next push records every test into a new graph.
- **The graph never moves back:** a push run whose commit is older than the graph's ("Re-run all
  jobs" on an older push, after a newer one saved) records nothing, and the cleanup never deletes
  the graph of a commit it can't prove older.

**Not covered: a base branch changed after the run.** Editing a pull request to target another
branch starts no run, so its check keeps the selection made against the old base, which may have
left out tests the new base needs. After changing the base, push to the pull request, or close and
reopen it: that run selects against the new base.

Don't add the `edited` type to re-run on a base change. Every edit (a title, a description) then
starts a run, and a run that skips the test job on such an edit reports that job's check as passed,
which replaces a failed one: a red pull request becomes mergeable by editing its title.

Pushes to your default branch keep running the whole suite, which also catches what coverage
can't see, such as a test that depends on timing or on another test's leftovers.

## What's supported

| | |
|---|---|
| Test runners | **pytest** (with `pytest-cov`), **go test**, **cargo test** (with `llvm-tools-preview`), **JUnit** on **Maven** or **Gradle**, **Jest**, **Vitest** (with a coverage provider), and [any runner](docs/custom-runners.md) that can run one test and write LCOV, Cobertura or Go coverage |
| Runners | Linux, GitHub-hosted or self-hosted (x86_64 or arm64, Ubuntu 22.04 and later) |
| Graph storage | The repository's Actions cache, or [your own FalkorDB](docs/own-falkordb.md) |

A suite no build file reveals names its runner in `.auryn/tests.toml`: `kind = "command"`, with a
command that lists the tests and one that runs a test and writes its coverage. A runner whose test ids
are files can declare them, e.g. `tests = ["tests/unit/*.tcl"]`, so a pull request's new test file runs
itself. See [Custom runners](docs/custom-runners.md) and Auryn's
[`.auryn/tests.toml` reference](https://github.com/FalkorDB/Auryn/blob/main/docs/cli.md#coverage-collect).

## Recipes

<details><summary><b>Several test jobs</b> (a matrix, sanitizers, platforms): select once, pass the list on</summary>

The selecting job runs none of the pull request's code (Auryn only parses it), so it alone holds
`pull-requests: write`; the test jobs get only what they ask for (with workflow-wide permissions
as in the quick start, give `test` its own `permissions: contents: read`). The selection travels as
an artifact: the pytest plugin, the test ids and their files.

```yaml
jobs:
  select:
    if: github.event_name == 'pull_request'
    runs-on: ubuntu-latest
    permissions:
      contents: read
      actions: write
      pull-requests: write
    outputs:
      # no plugin (a failure): run all
      run-all: ${{ steps.auryn.outputs.pytest-plugin-dir == '' || steps.auryn.outputs.run-all != 'false' }}
    steps:
      - uses: actions/checkout@v7
      - id: auryn
        uses: FalkorDB/auryn-test-impact@v1
        continue-on-error: true
      - if: steps.auryn.outputs.pytest-plugin-dir != ''
        uses: actions/upload-artifact@v7
        with:
          name: auryn-select
          path: ${{ steps.auryn.outputs.pytest-plugin-dir }}
          retention-days: 1

  test:
    needs: select
    if: ${{ !cancelled() && github.event_name == 'pull_request' }}
    strategy:
      matrix:
        python: ["3.11", "3.12", "3.13"]
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v7
      # ... set up the project for ${{ matrix.python }} ...
      - if: needs.select.result == 'success' && needs.select.outputs.run-all == 'false'
        uses: actions/download-artifact@v8
        with:
          name: auryn-select
          path: ${{ runner.temp }}/auryn-select
      - env:
          ALL: ${{ needs.select.result != 'success' || needs.select.outputs.run-all != 'false' }}
          SELECT: ${{ runner.temp }}/auryn-select
        run: |
          if [ "$ALL" = true ]; then pytest
          elif [ -s "$SELECT/auryn_tests.txt" ]; then PYTHONPATH="$SELECT${PYTHONPATH:+:$PYTHONPATH}" pytest -p auryn_select
          else echo "No tests affected."; fi
```

Pushes to your default branch, which record coverage, still need a job like the quick start's. A
matrix job that lacks one of the recording job's optional dependencies (a minimum-versions job)
reports the modules that skip at import as skipped, and runs the rest of the selection. A selection
whose ids pass 900 KB runs the whole suite, as in a single job.
</details>

<details><summary><b>Merge queue</b>: select tests for each queued group too</summary>

Add `merge_group:` to the workflow's triggers; the quick start's steps need nothing else.

```yaml
on:
  push:
    branches: [main]
  pull_request:
  merge_group:                                # ← a run for each group the queue tests
```

A queue run selects tests like a pull request, for the queue's commit (the one `actions/checkout`
checks out) against the commit it was built on: every change the group adds. It reads the default
branch's graph, saves none, and posts no comment (there's no pull request to post on); the run's
summary page has the report. Pushes to the default branch still run the whole suite. With
[your own FalkorDB](docs/own-falkordb.md), each group gets a copy, `<graph>__mq-<commit>-<run>`,
deleted once its tests are selected (or an hour later, if the run dies first).

A queue run has the workflow's own token, as a push to the default branch does: the group holds code
a maintainer has chosen to merge, and its tests run with the permissions you gave the job. If
contributors' code reaches the queue before you'd trust it on a push, run the tests in a job of
their own with `permissions: contents: read`, and keep the write scopes in the job that selects.

Keep the quick start's concurrency group: a queue group's `github.ref` is its own
`gh-readonly-queue/...` branch, so groups never wait on or cancel each other. A group shared by
queue runs (say, the workflow's name alone) would: GitHub keeps one pending run per group and
cancels the one before, even without `cancel-in-progress`, and a cancelled check drops its group
from the queue. In the [several test jobs](#recipes) recipe, run both jobs on `merge_group` too,
keeping the test job's `!cancelled()` (a failed selection must still run the whole suite):
`if: github.event_name == 'pull_request' || github.event_name == 'merge_group'` for the selecting job,
`if: ${{ !cancelled() && (github.event_name == 'pull_request' || github.event_name == 'merge_group') }}`
for the test job.
</details>

<details><summary><b>Recording in shards</b> (large suites): split the push run across a matrix</summary>

A suite whose recording takes hours, or runs out of memory in one job, can record in parallel
shards and merge them into the graph: the same graph one job records, in a fraction of the time
(timm's 15k tests: 2.5 hours in one job, about 70 minutes in 10 shards and a merge). Each shard job
records its part of the suite, picked by pytest arguments; one merge job, after all of them, ingests
the shards and saves the graph. Needs Auryn 1.9.11+. Put it in a workflow of its own, for pushes:

```yaml
# .github/workflows/auryn-record.yml
name: auryn-record
on:
  push:
    branches: [main]
permissions:
  contents: read                              # the shards run your tests: no write token
concurrency:                                  # one recording at a time: each starts from the last one's graph
  group: auryn-record
  cancel-in-progress: false
jobs:
  shard:
    strategy:
      matrix:
        include:                              # together, the whole suite
          - { name: models, args: "--forked -m models" }
          - { name: layers, args: "--forked -m layers" }
          - { name: rest,   args: "--forked -m 'not models and not layers'" }
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v7
      - uses: actions/setup-python@v7
        with:
          python-version: "3.12"
      - run: pip install -e . pytest pytest-cov pytest-xdist pytest-forked
      - uses: FalkorDB/auryn-test-impact@v1
        with:
          shard: ${{ matrix.name }}
          shard-args: ${{ matrix.args }}      # any pytest arguments: a marker, files, --forked
          jobs: 2                             # tests at a time: fewer when memory runs out

  merge:
    needs: shard
    runs-on: ubuntu-latest
    permissions:
      contents: read
      actions: write                          # saves the graph, deletes its older cache entries
    steps:
      - uses: actions/checkout@v7               # runs no test: no project setup
      - uses: FalkorDB/auryn-test-impact@v1
        with:
          merge: true
          shards: models layers rest          # or the count: 3
```

In the test workflow, skip the Auryn step on pushes (`if: github.event_name != 'push'`), so it
doesn't record too; pull requests read the merged graph as before.

- **Full or incremental, decided once.** Every shard decides as the single recording job would
  (a new graph, a build file, a big change or a scheduled run: every test; otherwise the tests the push
  changed), from the same cached graph and the same diff, and writes that decision beside its recording.
  The merge job merges only when every shard is there and all name the same commit, starting graph,
  mode and tests, and, for an incremental recording, its own graph starts from that commit too. A push's
  selection goes to every shard, and each runs only its part of it: a shard with none of it records nothing,
  which the merge accepts.
- **The concurrency group matters:** two recordings at once would start shards from different graphs,
  which the merge then refuses. Pushes that wait are not lost: the next recording covers every change
  since the last graph.
- **The shards must list the whole suite** (end with a "the rest" shard, as above): a test no shard
  lists drops out of the graph. Shard by runner instead with `runners` (e.g. `pytest` and `go`).
- **One shard fails, nothing is merged:** the graph stays at the last recording, and the next push records
  from there. Each shard job also pays for its own setup and graph sync (seconds to a minute).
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

<details><summary><b>Comments on fork pull requests</b>: post them from a second workflow</summary>

A fork's pull request runs with a read-only token, so the action can't post its comment. With
`comment-artifact: true` it uploads the comment instead, and a `workflow_run` workflow, which runs
in your repository with a write token once the tests finish, posts it with the action's `comment`
step:

```yaml
      - id: auryn
        uses: FalkorDB/auryn-test-impact@v1
        with:
          comment-artifact: true              # ← a comment it can't post goes to the workflow below
```

```yaml
# .github/workflows/auryn-comment.yml
name: auryn-comment
on:
  workflow_run:
    workflows: [tests]                        # ← your test workflow's name
    types: [completed]
permissions: {}
jobs:
  comment:
    if: github.event.workflow_run.event == 'pull_request'
    runs-on: ubuntu-latest
    permissions:
      actions: read                           # to download the comment
      pull-requests: write                    # to post it
    steps:
      - uses: FalkorDB/auryn-test-impact/comment@v1
```

`workflow_run` runs the workflow file of your default branch, never the pull request's, and checks
nothing out. The fork's run can upload anything, so the `comment` step treats the upload as data: it
finds the pull request from the run's own branch and commit (one that has moved on since gets
nothing), refuses an upload that names another pull request, holds anything but the comment, or
links anywhere but that run, and then updates the one comment in place, as the action does. Its
numbers are the fork's run's own (that run ran the fork's workflow); the link always opens that run. Same-repository
pull requests keep getting their comment from the action itself; the second workflow finds nothing to do.
</details>

<details><summary><b>Pin a version</b></summary>

`@v1` follows the latest 1.x release. To pin one, use the commit SHA of the
[latest release](https://github.com/FalkorDB/auryn-test-impact/releases/latest), and let Dependabot update it:

```yaml
        uses: FalkorDB/auryn-test-impact@<the release's commit SHA>  # v1.x.y
```

That pins Auryn too: see [Auryn versions](#auryn-versions).
</details>

### Auryn versions

Each release of the action runs one Auryn version, which it pins: Auryn's core and every plugin it
installs, from PyPI, at that version (the `AURYN_VERSION` file at the release's commit). You don't choose
Auryn's version: the action's version decides it, and each release is tested with the Auryn it ships.

- **Which one:** every job summary ends with it (`Auryn 1.15.11 · FalkorDB/auryn-test-impact@v1`),
  the install step's log says it, and each [release](https://github.com/FalkorDB/auryn-test-impact/releases)'s
  notes name it.
- **Newer Auryn versions** come with new releases of the action: `@v1` moves to each, so it gets
  them as they are released; a SHA pin gets them when Dependabot (or you) moves it to a newer release.
- The graph recorded by an older Auryn is kept: the next run's Auryn moves it on.
- The `auryn-version` input is deprecated and ignored: a run that sets it gets a warning naming the
  Auryn it runs. To run an older Auryn, use the release of the action that pins it.

## Inputs and outputs

All inputs are optional.

| Input | Default | |
|---|---|---|
| `comment` | `true` | Keep one short comment on the pull request with the numbers. Needs `pull-requests: write`; without it, the run only notes that it couldn't comment |
| `comment-artifact` | `false` | With `comment` on: when the comment can't be posted (a fork's pull request), upload it for a `workflow_run` workflow to post: see [comments on fork pull requests](#recipes) |
| `run-all-above` | `90` | Run the whole suite when a change affects this percentage of the tests or more |
| `selection-timeout` | `15` | Minutes the test selection may take. Past it, a pull request runs the whole suite and a push re-records every test's coverage. `0`: no limit |
| `full-recording` | `any` | On the default branch, what makes a push re-record every test's coverage: `any` change needing the whole suite, or only `code` (a lockfile, workflow or manifest then re-records the tests the rest of the push selects; the scheduled run records every test). Auryn 1.15.0+ |
| `runners` | detected | Which runners record coverage, e.g. `cargo` or `pytest go` |
| `jobs` | CPU count | Tests run at a time while recording coverage; lower it when the recording runs out of memory (or set `jobs` in `.auryn/tests.toml`) |
| `shard`, `shard-args` | | A shard job of a [recording in shards](#recipes): its name, and the pytest arguments that pick its tests (added to `PYTEST_ADDOPTS`), e.g. `-m slow` |
| `merge`, `shards` | `false` | `true`: the merge job of a recording in shards, after every shard job; `shards` is their number or names, so a missing one stops the merge |
| `languages` | detected | Auryn language plugins to install, e.g. `typescript` or `python rust` |
| `default-branch` | the repository's | The branch whose graph pull requests start from |
| `graph` | `owner/repo` | The graph's name (and its cache key's) |
| `python` | `python3` | Python 3.12+ for Auryn itself; one is downloaded if it's older |
| `github-token` | `github.token` | Cleans up old cache entries and posts the comment |
| `falkordb-host`, `-port`, `-username`, `-password`, `-ssl`, `pr-graph-ttl` | | [Your own FalkorDB](docs/own-falkordb.md) instead of the cache |
| `telemetry` | `off` | [Opt-in telemetry](docs/telemetry.md) (beta): `counts` (anonymous numbers) or `dashboard` (your repository's savings page). Public repositories only for now. Needs `id-token: write`. Off sends nothing and requests no token |
| `telemetry-public`, `telemetry-endpoint`, `telemetry-headers` | `false`, `https://tia-telemetry.falkordb.com`, | With `dashboard`, list a public repository; or send the events to your own OpenTelemetry collector: see [Telemetry](docs/telemetry.md) |

With `dashboard`, the `report` step can also send the run's job times from a job after the test jobs (`actions: read`), so the dashboard measures the time saved: see [Job times](docs/telemetry.md#job-times-the-time-saved-measured).

| Output | |
|---|---|
| `run-all` | `true` when the change needs the whole suite |
| `tests-file` | On a pull request or merge queue group, a file of the test ids to run, one per line (the [other languages](docs/languages.md) steps read it as `TESTS_FILE`). The file is empty when nothing is affected or `run-all` is `true` |
| `tests` | The same ids, space-separated (a long list doesn't fit an environment variable: use `tests-file`) |
| `pytest-plugin-dir` | A folder with a pytest plugin, `auryn_select.py` (standard library only, pytest 7+), and the selection: with `PYTHONPATH=<folder> pytest -p auryn_select`, pytest collects only the selected test files and runs only the selected tests. A module skipped at import in the job is reported as skipped, and exit code 5 (every selected test skipped) becomes 0; with Auryn 1.15.4+, ids that don't fit the checkout run every test instead. Empty when `run-all` is `true`, and before Auryn 1.9.7: run every test then |
| `test-files-file` | The selection's Python test files, one per line (to split a run by file, for example) |
| `durations-file` | A JSON file of `{test id: seconds}`: the time the coverage recording measured for each selected test (every timed test when Auryn needs the whole suite; when `run-all-above` or the size limit turns a large selection into a whole-suite run, the selected tests only, so size the rest with a typical time). Tests never timed are absent. Use it to split a run across machines by time, or to decide whether extra machines are worth their startup (Auryn 1.9.3+) |
| `run-all-files` | The changed files that need the whole suite, when that is why `run-all` is `true` (a lockfile, a build file) |
| `scoped-tests-file`, `scoped-run-all` | The rest of the selection, for a job those files don't concern: in a workflow whose jobs each install from their own lockfile, only the job whose lockfile changed needs the whole suite |
| `summary` | One line, e.g. `100/300 tests selected (66% not run)` or `300/300 tests selected (whole suite: pom.xml changed)` |
| `selected`, `total` | Tests to run, and tests the recorded coverage knows |
| `graph` | The graph this run used |
| `comment-file` | On a pull request, a file holding the comment's Markdown (the `pr` file beside it holds the pull request's number), written even when it isn't posted |
| `comment-posted` | On a pull request, `true` when its comment shows this run's numbers; `false` when it couldn't be posted (a fork's read-only token) or `comment` is `false` |

## Troubleshooting

- **Every pull request runs the whole suite.** The summary line says why, after `whole suite:`.
  Usually the first push run hasn't finished, or failed; or nothing ran on the default branch for
  7 days, so GitHub dropped the cache entry (the next push rebuilds it).
- **The same tests run on every pull request.** They failed in the last recording: the report gives
  "failed last run" as the reason. Fix them, or skip them in CI. A test that starts processes Auryn can't
  measure also runs every time.
- **The first push run times out.** It records every test one at a time: raise `timeout-minutes`,
  and for pytest install `pytest-xdist`.
- **"No tests affected", but I changed code.** No recorded test runs those lines, and the report
  lists them. Add a test; the full run on your default branch still covers it.
- **Codecov or Coveralls reports a big coverage drop on pull requests.** They compare a selection's
  coverage with the full suite's: carry the skipped tests' coverage forward, see
  [Coverage gates](docs/coverage-gates.md).
- **The push run fails with "no runner found".** Name your runner in `.auryn/tests.toml`: see
  [Custom runners](docs/custom-runners.md).
- **Windows or Intel macOS runners** can't run the embedded FalkorDB: use
  [your own](docs/own-falkordb.md).

## More

- [Other languages](docs/languages.md): Go, Rust, JavaScript/TypeScript, Java
- [Custom runners](docs/custom-runners.md): any test suite, in any language
- [Coverage gates](docs/coverage-gates.md): Codecov and Coveralls on pull requests that run a selection
- [Your own FalkorDB](docs/own-falkordb.md): keep the graph on a server, where your coding agents can query it too
- [Telemetry](docs/telemetry.md): opt-in (off by default) savings and safety pages for your repository and org
- [Developing the action](dev/README.md)

[MIT](LICENSE)

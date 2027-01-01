# Changelog

Release notes are on the [releases page](https://github.com/FalkorDB/auryn-test-impact/releases).
This file lists what is merged and not yet released.

## Unreleased

- **Auryn 1.15.11.** This release of the action runs Auryn 1.15.11 (was 1.15.10): [Auryn's release notes](https://github.com/FalkorDB/Auryn/releases/tag/v1.15.11).
- **Auryn 1.15.10.** This release of the action runs Auryn 1.15.10 (was 1.15.9): [Auryn's release notes](https://github.com/FalkorDB/Auryn/releases/tag/v1.15.10).
- **Auryn 1.15.9.** This release of the action runs Auryn 1.15.9 (was 1.15.8): [Auryn's release notes](https://github.com/FalkorDB/Auryn/releases/tag/v1.15.9).
- **Each release of the action pins its Auryn version.** The action installed the latest Auryn on
  PyPI (at least 1.4.0), so the same action version could run a different Auryn from one day to the
  next. Now each release runs one Auryn, which it pins (`AURYN_VERSION`): Auryn's core and every
  plugin it installs at that version, and the install fails if anything else in its virtualenv
  carries another Auryn version. This release pins Auryn 1.15.8. Every job summary ends with the
  Auryn version and the action's. `@v1` gets newer Auryn versions as new releases of the action pin
  them. The cached graph is kept across Auryn versions, as before: the newer Auryn moves it on.
- **The `auryn-version` input is deprecated and ignored.** A run that sets it gets a warning naming
  the Auryn it runs instead. To run an older Auryn, use the release of the action that pins it.
- **Telemetry tells a build file from shared code when every test ran.** Every whole-suite run
  reported `shared_code` ("code every test depends on changed"), as Auryn sets `run_all_reason`
  whenever `run_all` is set. The category now comes from the files: `shared_code` when one is
  source code (or the coverage lags the code under test), `build_file` for a workflow, a lockfile,
  a manifest, a build script (`setup.py`, `build.rs`) or other config. On Auryn's own repository 72 of 117 whole-suite runs were build files.
- **A recording that fails says so, with the fix.** The quick start runs the action with
  `continue-on-error: true`, so a push whose recording failed (no test runner found; most tests
  failing because the recording ran plain `jest` where the suite needs `--config`; a runner listing
  no tests) left a green job, and every pull request then said "no coverage recorded yet". The step
  still fails, as before, and now also writes an error annotation on the run's page and a step
  summary naming Auryn's error and the fix (`.auryn/tests.toml`, its `command`, the test
  dependencies). A pull request with no graph now says the last recording may have failed (see its
  summary), rather than suggesting "no test runner found?". No test runs fewer: a failed step still runs every test.
- **A pull request tested on code older than the default branch's graph runs the tests it needs.**
  With Auryn 1.15.5+, the action tells Auryn (`--coverage-ancestor`) when the graph's coverage
  commit is the pull request's base or before it, which a depth-1 checkout can't show (git when it
  has the history, else GitHub's compare API). Otherwise Auryn counts the coverage as newer than the
  code under test (a re-run of an old merge, a head checkout from before the recording): it runs the
  tests that ran the changed files and every test the default branch's changes since select, and
  the whole suite when the change touches code no recorded test runs ("main's coverage is newer
  than the code under test"). Re-running an old pull request run used to select nothing for a
  function only the older code called through a dispatch table, and pass.
- **The graph's save no longer fails on a background save in progress.** The embedded FalkorDB
  started with falkordb-lite's save schedule (a background save after 1000 writes in 15 s, and so
  on), so recording kept forking background saves, and the one running at the end refused the
  job's SAVE ("Background save already in progress"): the save step failed and the default
  branch's graph stayed at its previous commit. The job now turns those automatic saves off (it
  saves once, at the end), and the final save waits out one that is running, then saves (bounded:
  10 minutes; past that the step fails, never reporting a save that didn't happen).
- **The job times say how many tests each test job ran.** A workflow's own rule (a path rule on
  `.github/`, say) can run every test after Auryn has selected a few, and the dashboard then took
  the full suite's job time for the selection's and recorded a negative saving. The report step now
  reads each finished test job's log and sends the count its test runners' summary lines give
  (`tests_ran`, a number only), so the collector can tell such a run from a slow selection. Nothing
  to configure: it uses the `actions: read` the job times already need.
- **A selection of only new tests is never "everything saved".** A selected test the recording
  never timed (a new one) was left out of `tests_selected`, so a pull request selecting only new
  tests sent 0 tests and a recorded time of 0, which the dashboard read as 100% saved. Such tests
  now count as selected (and known); when every selected test is untimed, the selection's time is
  sent as unknown.
- **Why the whole suite ran, said precisely.** A graph that couldn't be loaded, a graph whose
  commit is gone or unknown, and a selection that timed out each sent `no_recording`; they now send
  `graph_unloadable`, `graph_commit_gone`, `graph_commit_unknown` and `selection_timeout`.
- **A re-run of an older push no longer runs the post-merge check again.** It moved "last checked"
  back and checked the pull requests merged since a second time. The check now runs only past the
  last checked commit, and its state is saved only when the check moved it.
- **A cached graph that can't be loaded no longer sticks.** When the embedded FalkorDB refused the
  restored graph (one a newer FalkorDB saved, read after an `auryn-version` pin or a downgrade; a
  truncated save), every push failed before saving and the next one restored the same entry, which
  each restore kept from expiring: every pull request ran the whole suite, saying "no coverage
  recorded yet". The run now tells that graph from a FalkorDB that doesn't start at all (it starts
  again without the graph): a push sets it aside, records every test into a new graph and saves it;
  a pull request runs the whole suite and says "the cached graph couldn't be loaded". A FalkorDB
  that doesn't start even without it still fails the step.
- **The graph never moves back.** "Re-run all jobs" on an older push run, after a newer one saved,
  synced the newest graph back to the older commit, saved it as the newest entry, and the cleanup
  deleted the newer one. A push run whose commit is an ancestor of the graph's now records nothing
  (its tests still run), and the cleanup deletes only entries whose commit is this run's or an
  ancestor of it (GitHub's compare API; unknown: kept).
- Docs: each language in `docs/languages.md` is a complete test step, its `env:` included. The Go,
  Rust, Jest, Vitest and Java commands read `$TESTS_FILE`, which the quick start never set, so a
  copied command ran no test and passed; they now set it from `tests-file`, and stop with an error
  when it is missing. Jest or Vitest with a config it doesn't find on its own (a subfolder's): give the recording the same
  command in `.auryn/tests.toml` (`command =`). Setup actions at their current majors.
- Docs: a base branch changed after the run is a documented limitation: push to the pull request, or
  close and reopen it. The README's `edited` recipe is gone: on an edit that doesn't change the
  base, it skipped the test job, and the skipped job's check reported success over the failed one,
  so editing the title made a red pull request mergeable (reproduced with a required check).
- Docs: the quick start's concurrency group no longer cancels pushes to the default branch. GitHub
  keeps one pending run per group, so with three quick merges the middle push's run was cancelled,
  full suite included; each push now gets a group of its own (`github.sha`), and pull requests keep
  cancelling their outdated runs. With your own FalkorDB, record in a workflow of its own so pushes
  still take turns.
- Docs: a change to a CI workflow file runs the whole suite (Auryn 1.15.4+); the telemetry
  snippet checks out with `fetch-depth: 0`, which the post-merge check needs.

## v1.16.2

- **A cancelled job sends no tests event.** The report step runs with `if: always()`, so a job
  cancelled before its tests (a new push, a manual cancel) sent a tests event saying 0 tests run,
  which read as a run of nothing. It now sends no tests event and runs no post-merge check when the
  job was cancelled, and the emitter sends no tests event when no JUnit file matches `junit`.

## v1.16.1

- **A closed pull request never deletes the default branch's graph.** On `pull_request_target`,
  `github.ref` is the base branch, so the cleanup that deletes a closed pull request's graph entries
  deleted every entry of the default branch instead: every later pull request ran the whole suite
  and the next push re-recorded everything. The cleanup now runs only on `pull_request`, for its
  own `refs/pull/N/merge`, and `tidy.sh` refuses to delete all of a branch's entries.
- **`selection-timeout` (default 15 minutes).** Auryn's selection had no time limit: a push adding
  2,000 files spent 22 minutes in it. Past the limit, a pull request runs the whole suite and a
  push re-records every test's coverage; never a selection cut short. `0` turns it off.
- Docs: the Maven recipe fails when none of the selected tests ran anywhere (ids that don't match
  the build), instead of passing with nothing run.

## v1.16.0

- **Telemetry: the run's job times (schema 2).** At `dashboard`, the `report` step can run in a job after the test jobs and send the run attempt's test-job times from GitHub's API (new input `test-jobs`, the test jobs' names; without it nothing is sent; `junit` is now optional). The dashboard measures each run's time saved from them as runs finish. Needs `actions: read`; without it, or if the API fails, nothing is sent and the run is unaffected. Sent per job: its family (the part of its name the `test-jobs` pattern matched), split, architecture, conclusion, times and runner labels; never a test file. See [Telemetry](docs/telemetry.md#job-times-the-time-saved-measured).

## v1.15.1

- Pull requests: a graph that doesn't know its coverage's commit is never taken for one with no lag.
  Since v1.15.0, with Auryn 1.15.0+, a pull request merged onto a commit the default branch's graph
  wasn't recorded at yet (its recording still running, or failed) could miss the tests the default
  branch gained since, when the graph's coverage commit was unknown (a recording that saw an
  untracked file such as `*.egg-info`, or a test it couldn't place such as a doctest). The pull
  request is then compared with the graph's commit, as before v1.15.0; with no commit known for the
  graph at all, every test runs.

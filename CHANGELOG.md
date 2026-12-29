# Changelog

Release notes are on the [releases page](https://github.com/FalkorDB/auryn-test-impact/releases).
This file lists what is merged and not yet released.

## Unreleased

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

# End-to-end scenarios on real GitHub

`dev/act.sh` runs the action in act's containers. These scripts run it **on GitHub**, on a scratch
repository, through the situations act can't stage: concurrency groups, cancellations, re-runs,
merges, the Actions cache and its eviction, and the telemetry the runs send. Run them on each
release candidate.

```sh
E2E_REPO=you/tia-e2e ACTION_REF=v1.16.1 dev/e2e/run.sh --setup     # reset, then the default list
E2E_REPO=you/tia-e2e dev/e2e/run.sh quick_merges eviction          # some scenarios, same repo
E2E_REPO=you/tia-e2e-prt dev/e2e/setup.sh --private --prt && E2E_REPO=you/tia-e2e-prt dev/e2e/run.sh prt_close
```

- `setup.sh` **resets** `E2E_REPO`: it closes its PRs, deletes its branches and Actions caches and
  force-pushes `fixture/` as a new root commit on main, with the action at `ACTION_REF` (a tag,
  branch or SHA). Use a repository you own and nothing else lives in. It is created (public) if
  missing. Telemetry is on (`dashboard`, `telemetry-public: false`): our collector takes public
  repositories only, so `--private` sends nothing.
- `scenarios.sh`: one function per situation, each with its checks. Checks marked
  "(expected after fix)" document open bugs and fail until the release fixes them.
- Each awaited run is logged with the action commit its jobs used: a tag like `v1` can move during a
  run, and a re-run attempt resolves it again. Branch names carry a per-run tag, so runs never collide.
- Needs `gh` (logged in, `repo` and `workflow` scopes), `git`, `jq`, `unzip`.
- **Shared token.** Waits poll the API at most every `POLL` seconds (default 180) and back off on
  403/429; no search API. The default list takes about an hour.

| Scenario | Situation | Checks |
|---|---|---|
| `pr_open_sync` | PR opened, then a new push | selection count, one sticky comment updated in place, selection event carries the PR number |
| `failing_recording` | a push breaks a test; a PR that doesn't touch it; the revert | the failing test is selected ("failed last run"); the graph is still saved |
| `quick_merges` | squash, merge-commit and rebase merges seconds apart | the last push catches up the cancelled one's tests; one graph entry, at main's tip |
| `cancelled_pr` | a new push cancels the PR's run (cancel-in-progress) | no telemetry tests event with 0 tests run from the cancelled run |
| `cancelled_recording` | a full recording cancelled mid-way | the graph entry is unchanged |
| `rerun_older_push` | "Re-run all jobs" on an older main run | main's newest graph is not moved back |
| `corrupt_entry` | the newest graph entry can't be loaded | the next push saves a fresh graph; PRs select again |
| `eviction` | every graph entry deleted | the PR runs the whole suite; the next push records a new graph |
| `dispatch_other_branch` | `workflow_dispatch` on another branch | nothing recorded or saved; every test runs |
| `prt_close` | `pull_request_target` closing (private repo, `--prt`) | main's graph entries survive |

# Developing the action

`action.yml` (one folder up) is a composite action: it installs Auryn into its own virtualenv, then
`scripts/run.sh` keeps a graph per branch in FalkorDB and selects the tests a pull request needs.
`scripts/run.sh` holds the flow; its header describes it per event.

## Running it locally

GitHub has no local runner, so development uses [act](https://github.com/nektos/act), which runs
a workflow's jobs in Docker containers. Needs Docker, `act` and `uv`.

```sh
dev/build-wheels.sh        # Auryn wheels from a local checkout (AURYN_SRC, default ../Auryn)
dev/fixture.sh [project]   # the repo to run on, under dev/work/<project>
dev/act.sh push [project]      # push to main: update main's graph and its coverage
dev/act.sh pr-open [project]   # PR #1 opened: copy main's graph, move it to the PR, select tests
dev/act.sh pr-sync [project]   # another push to the PR
dev/act.sh pr-close [project]  # PR closed: delete its graph
dev/act.sh merge-group [project]  # PR in a merge queue: select tests for the queue's commit, no comment
dev/down.sh                # remove the dev FalkorDB
```

Projects, each with its workflow in `dev/workflows/<project>.yml`:
- `sample` (default): a few lines of Python; main moves on after the branch, to exercise the merge base.
- `zap` (Go), `networkx` (Python), `falkordb` (Rust): cloned from the pilot checkouts (`SOURCES`,
  default `../tia-sources`). main is the upstream tip minus `BACK` commits (default 2); the
  PR is the next real upstream commit, and each `pr-sync` pushes the one after it.

- `dev/up.sh` (run by `act.sh`) starts FalkorDB in Docker as the stand-in for the cloud instance:
  `falkordb:6379` from jobs, `localhost:6390` from this machine, for example
  `auryn graph info dev__sample__pr-1 --host localhost --port 6390`.
- Each workflow is what a user would add to their repo; act runs it from `dev/workflows` (`-W`). It names the
  action `FalkorDB/auryn-test-impact@v1`; `act --local-repository` maps that name to this folder, so
  edits here run without committing or tagging.
- After changing Auryn itself, run `dev/build-wheels.sh` again.

## The pull request report, offline

`dev/report-test.sh` renders the step summary and the PR comment (`scripts/report.sh`) from sample
`auryn tests-for --json` output, and checks the sticky comment's post / update / leave-alone /
no-access paths against a fake GitHub API. No Docker, network or Auryn needed; `--show` prints
what it renders.
`dev/comment-test.sh` checks the `comment` step (`scripts/comment.sh`), which posts a fork's pull
request's comment from a `workflow_run` workflow, against the same kind of fake API: it posts, updates
in place, skips a stale run, and refuses an upload that names another pull request or isn't the comment.
`dev/install-test.sh` checks that the install ignores the checkout's own uv configuration (a pull
request's `uv.toml` or `[tool.uv]` can't change where Auryn is installed from).
`dev/fetch-test.sh` checks that a failed `git fetch` of a needed commit is retried (three tries)
before the run gives up.
`dev/base-test.sh` checks the commit a pull request is compared with (`merged_onto()`, `pr_base()`): the
one GitHub merged it onto, in a depth-1 checkout too, when the base branch has moved on since the
event's base; and the default branch's graph's commit instead while that graph is behind it (a fake
compare API answers in a depth-1 checkout; unknown or failing, the wider choice).

`dev/record-test.sh` checks that a push's failed recording (no test runner found, most tests failing,
a runner listing nothing) still fails the step, and also writes an error annotation and a step summary
naming the fix, which a green job with `continue-on-error` would otherwise hide.

`dev/heal-test.sh` checks that a cached graph the embedded FalkorDB can't load is set aside (a push
records a new one, a pull request runs every test), told from a FalkorDB that doesn't start at all;
and that a push run whose commit is older than the graph's (a re-run) records nothing (git's ancestry,
else a fake compare API, else the branch's tip). `dev/tidy-test.sh` checks which cache entries the
cleanup deletes: never a newer commit's.

`dev/save-test.sh` checks the graph's save (`scripts/save.py`, run.sh's `keep()`) against a fake
FalkorDB: it waits out a background save in progress, then saves; it fails past its bound; `off`
clears the automatic save schedule.

`dev/shard-test.sh` checks recording in shards (`scripts/shard.sh`): the inputs, the decision every
shard makes from the same graph and diff (`decide()`), the plan each writes, and the merge job's
refusals (a shard missing or not listed, shards that disagree, another commit, a graph that moved).

`dev/telemetry-test.sh` checks the opt-in telemetry (`scripts/telemetry.py`, run.sh's `telemetry()`,
`report/action.yml`) against a local fake OIDC issuer and collector: off starts no process, writes no
file and makes no request; on, a collector that is down, slow or refusing, a missing token, bad
arguments or a hanging GitHub API end in a warning and exit 0, in bounded time.

`dev/bounded-test.sh` checks the selection's time limit (`bounded()` in `scripts/run.sh`) on real commands, with GNU
`timeout` and with perl's alarm (macOS).

`dev/tidy-test.sh` checks which graph cache entries `scripts/tidy.sh` deletes, against a stubbed
cache API: only the ones saved before the run's own, so two overlapping runs never leave none.

## The Auryn version

`AURYN_VERSION` (one line) is the Auryn this version of the action installs: `scripts/install.sh`
pins `auryn-core` and every plugin to it, and fails when anything else in the virtualenv carries
another Auryn version. `auryn-wheels` (development) installs the wheels given instead. When PyPI has a
newer Auryn, `.github/workflows/bump-auryn.yml` (hourly, or run it by hand) opens a pull request
that pins it, once every dist the action can install is published. Merging it changes nothing for
users until a release: tag it (a minor version for a new Auryn), publish the GitHub release (its notes
name the Auryn), and move `v1`.

## Limits of act

act's runner image is a smaller Ubuntu than GitHub's, and the event payload is the hand-written
`dev/work/<project>.event.json`. Before tagging a release, run it once for real on GitHub in a sandbox repo.

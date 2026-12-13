# Developing the action

`action.yml` (one folder up) is a composite action: it installs Auryn into its own virtualenv, then
`scripts/run.sh` keeps a graph per branch in FalkorDB and selects the tests a pull request needs.
`run.sh` is a draft of the agreed flow; its header lists what is not built yet.

## Running it locally

GitHub has no local runner, so development uses [act](https://github.com/nektos/act), which runs
a workflow's jobs in Docker containers. Needs Docker, `act` and `uv`.

```sh
dev/build-wheels.sh        # Auryn wheels from a local checkout (AURYN_SRC, default ~/Dev/temp/wt-tia)
dev/fixture.sh [project]   # the repo to run on, under dev/work/<project>
dev/act.sh push [project]      # push to main: update main's graph and its coverage
dev/act.sh pr-open [project]   # PR #1 opened: copy main's graph, move it to the PR, select tests
dev/act.sh pr-sync [project]   # another push to the PR
dev/act.sh pr-close [project]  # PR closed: delete its graph
dev/down.sh                # remove the dev FalkorDB
```

Projects, each with its workflow in `dev/workflows/<project>.yml`:
- `sample` (default): a few lines of Python; main moves on after the branch, to exercise the merge base.
- `zap` (Go), `networkx` (Python), `falkordb` (Rust): cloned from the pilot checkouts (`SOURCES`,
  default `~/Dev/temp/tia-pilot`). main is the upstream tip minus `BACK` commits (default 2); the
  PR is the next real upstream commit, and each `pr-sync` pushes the one after it.

- `dev/up.sh` (run by `act.sh`) starts FalkorDB in Docker as the stand-in for the cloud instance:
  `falkordb:6379` from jobs, `localhost:6390` from this machine, for example
  `auryn graph info dev__sample__pr-1 --host localhost --port 6390`.
- Each workflow is what a user would add to their repo; act runs it from `dev/workflows` (`-W`). It names the
  action `FalkorDB/auryn-test-impact@v1`; `act --local-repository` maps that name to this folder, so
  edits here run without committing or tagging.
- After changing Auryn itself, run `dev/build-wheels.sh` again.

## Limits of act

act's runner image is a smaller Ubuntu than GitHub's, and the event payload is the hand-written
`dev/work/<project>.event.json`. Before tagging a release, run it once for real on GitHub in a sandbox repo.

# Auryn test-impact action (development)

`action.yml` is a composite action: it installs Auryn into its own virtualenv, then
`scripts/run.sh` keeps a graph per branch in FalkorDB and selects the tests a pull request needs.
`run.sh` is a draft of the agreed flow; its header lists what is not built yet.

## Running it locally

GitHub has no local runner, so development uses [act](https://github.com/nektos/act), which runs
a workflow's jobs in Docker containers. Needs Docker, `act` and `uv`.

```sh
dev/build-wheels.sh      # Auryn wheels from a local checkout (AURYN_SRC, default ~/Dev/temp/wt-tia)
dev/fixture.sh           # a sample repo: main, a PR branch, main moved on after it
dev/act.sh push          # push to main: build main's graph and its coverage
dev/act.sh pr-open       # PR #1 opened: copy main's graph, sync it to the PR, select tests
dev/act.sh pr-sync       # another push to the PR
dev/act.sh pr-close      # PR closed: delete its graph
dev/down.sh              # remove the dev FalkorDB
```

- `dev/up.sh` (run by `act.sh`) starts FalkorDB in Docker as the stand-in for the cloud instance:
  `falkordb:6379` from jobs, `localhost:6390` from this machine, for example
  `auryn graph info dev__sample__pr-1 --host localhost --port 6390`.
- The sample repo's workflow, `dev/sample-workflow.yml`, is what a user would add. It names the
  action `FalkorDB/auryn-action@v1`; `act --local-repository` maps that name to this folder, so
  edits here run without committing or tagging.
- After changing Auryn itself, run `dev/build-wheels.sh` again.

## Limits of act

act's runner image is a smaller Ubuntu than GitHub's, and the event payload is the hand-written
`dev/work/event.json`. Before tagging a release, run it once for real on GitHub in a sandbox repo.

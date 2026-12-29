# Telemetry (opt-in, beta)

The action can send a few numbers per run, so your repository and your org get a page with the
time the selection saved and its safety record (the post-merge check of every merged pull request).
It is **off by default**. Off, the action sends nothing, requests no token and runs no telemetry code.

**Public repositories only, for now.** Our collector accepts public repositories only; private
repositories, with org pages behind a GitHub sign-in, come later. In a private or internal
repository the action logs one notice ("telemetry accepts public repositories only for now;
skipped") and sends nothing: no token request, no network. Your own collector
(`telemetry-endpoint`) takes any repository.

| `telemetry` | What is sent | Where it shows |
|---|---|---|
| `off` (default) | nothing | |
| `counts` | anonymous numbers: tests known, selected and run, estimated and measured seconds, why a run took the whole suite | one "unlisted repositories" line on the public page |
| `dashboard` | the same, plus the pull request number, the author type (`agent`, `person` or `bot`) and, for a miss, the missed test ids (without parameter labels) | with `telemetry-public: true`, your repository's public page, counted in the public totals (org pages, for members, come with private repositories) |

**Which tests the counts cover.** The tests known and selected are the tests your recording
timed: the ones the action's runners ran (the `runners` input, or every detected runner), the same
tests the estimated seconds sum. A test the graph knows that no runner of the action records (a
suite `runners` leaves out, a test found by its name only) is not counted, so the tests skipped
are never inflated by tests this selection doesn't control. With an Auryn older than 1.9.3, which
times no test, the event says `"tests_scope": "unscoped"` and sends no total: the page shows the
tests skipped and the time saved as unknown.

**Never sent, at any level:** source code, file paths, function names, branch names, commit
messages, people's names, logins or emails. The payload is printed in the job log (a group named
"Auryn telemetry: what is sent") before it leaves. The full field list and what is done with it:
<https://tia-telemetry.falkordb.com/data-use>.

## Turning it on

The job needs `id-token: write`: the action proves which repository and run an event comes from
with a GitHub OIDC token, whose audience is the endpoint's origin. Without the permission, or on a
fork's pull request (GitHub gives those no token), nothing is sent and the log says why. The
post-merge check also lists the merged pull requests' selection artifacts, so it needs `actions: read`
(the action's own `actions: write` covers it).

```yaml
permissions:
  contents: read
  actions: write
  pull-requests: write
  id-token: write                         # ← telemetry: the OIDC token

jobs:
  test:
    steps:
      - uses: actions/checkout@v7
        with:
          fetch-depth: 0                  # ← the post-merge check reads the history since its last run
      # ... setup ...
      - id: auryn
        uses: FalkorDB/auryn-test-impact@v1
        continue-on-error: true
        with:
          telemetry: dashboard            # ← or counts
      - name: Run the tests
        run: pytest --junitxml=reports/junit.xml   # ← a JUnit report (as before, plus the flag)
      - uses: FalkorDB/auryn-test-impact/report@v1  # ← the tests event and the post-merge check
        if: always()
        with:
          telemetry: dashboard
          junit: reports/*.xml
```

The main step sends the selection event. The `report` step, after the tests, sends the tests event
from the JUnit files, and on the default branch runs the post-merge check: a test that fails there,
which a merged pull request's selection skipped, is a miss. Without the `report` step only the
selection numbers are sent. With telemetry on, each pull request run keeps its selection as a small
artifact (`auryn-tia-selection-<pr>`, 30 days) for that check.

`report` inputs: `junit` (a glob; empty in a job that runs no tests), `telemetry`, `telemetry-public`, `telemetry-endpoint`,
`telemetry-headers` (as the main step), `runner` (who wrote the JUnit: `auto`, `pytest`, `go`,
`cargo`, `nextest`, `jest`, `vitest`, `dotnet`, `maven`, `gradle`), `workers` (machines or processes
the tests ran on side by side), `test-step-start` (epoch seconds when the test step started; empty:
no test-step time is sent), `test-jobs` (below) and `github-token`.

### Job times: the time saved, measured

At `dashboard`, the `report` step also sends the run's **job times**, so the dashboard measures the
CI time saved from the jobs as they ran: the median time of the same jobs over runs that ran every
test, minus this run's. Run it in a job that needs every test job, so their times are final:

```yaml
  report-job-times:
    needs: [select-tests, run-tests]      # every job that runs tests
    if: ${{ !cancelled() }}
    runs-on: ubuntu-latest
    permissions:
      actions: read                       # ← list this run's jobs
      id-token: write                     # ← telemetry: the OIDC token
    steps:
      - uses: FalkorDB/auryn-test-impact/report@v1
        with:
          telemetry: dashboard
          test-jobs: '^(select-tests|run-tests)'   # the test jobs' families, not what follows
```

It lists the run attempt's jobs from GitHub's API (`actions: read`, the default for most workflows'
token) and sends, per test job: its family (the part of its name your `test-jobs` pattern matched,
up to the first space or bracket: `run-tests`; never the rest of the name, such as a
test file or matrix values), how it splits the tests (one job per test file, shards, or a
single job), its architecture, conclusion, start and end times, and runner labels. A job still
running is marked as such; the reporting job sends its time so far. For each finished test job it
also reads the job's log (the same permission) and sends how many tests the log says ran
(`tests_ran`): the sum of the test runners' own summary lines (pytest, cargo/nextest, Jest, Vitest,
`go test -v`, `dotnet test`, Maven), a number, never a name or a line of the log. That tells a run of
Auryn's selection from one whose workflow ran every test by its own rule (a path rule on `.github/`,
say) after the selection was made, which the job times alone can't: such a run counts as a whole
run, not as a selection slower than the whole suite. Nothing to configure; a log with no summary
line sends no count. Without the permission, or if
the API fails, no job times are sent and the run is unaffected: the dashboard estimates that run's
saving from its tests' recorded times, scaled by what full runs measured, or shows it as unknown.
Run it on pushes to the default branch too: those runs run every test, so they keep the baseline
current. Without `test-jobs` (the default) no job times are sent, so a `report` step in a test job
sends none.

**`id-token: write` reaches every step of the job**, the tests included, and a pull request can
change its tests. GitHub gives a fork's pull request no token, so this concerns branches of your own
repository and merge queue runs. A token proves only which repository, workflow, branch and event a
job is: it opens nothing unless something trusts it. If a cloud role (AWS, Azure, GCP) or another
service trusts this repository's tokens, pin its trust policy to the default branch, a workflow
(`job_workflow_ref`) or an environment, so a pull request's job can't assume it; or leave telemetry off.

## It never fails or slows a job

- One attempt to send, 2 seconds in all including the token request, no retries; each command stops
  at a wall-clock limit (15 s; 50 s for the job times, their logs included; 30 s for the tests event; 120 s for the
  post-merge check).
- A failure (the collector down or refusing, a token request that fails, a bad input) is a warning
  on the run and nothing more: the exit code, the selection and the outputs never change, and every
  telemetry step runs with `continue-on-error`.
- A `telemetry` value other than `off`, `counts` or `dashboard` is a warning, and nothing is sent.

## Beta limits

The post-merge check errs toward "unchecked", never toward "safe":

- A merged pull request counts as checked only when its kept selection lists every test the graph
  knew. Until Auryn exposes those ids to the action, merged pull requests show as unchecked.
- It needs the history since the last check (`fetch-depth: 0`, or deep enough); without it, or if
  the GitHub API fails, it skips the check and keeps its checkpoint. It also skips when a failing
  test matches no known test id, or when the graph's test count is unknown.
- One test workflow per repository: matrix jobs or several suites share the selection artifact
  and the check's state. Pull requests merged through a merge queue show as unchecked, and the
  shard and merge recording modes send no selection event.

## Your own collector

The events are OpenTelemetry log records (OTLP/HTTP, JSON). `telemetry-endpoint` sends them to your
own OpenTelemetry collector instead of ours (`https://tia-telemetry.falkordb.com`), and
`telemetry-headers` adds headers to each request, `k1=v1,k2=v2` (the `OTEL_EXPORTER_OTLP_HEADERS`
format). Every request carries the job's OIDC token as `Authorization: Bearer`, with the audience set
to your endpoint's origin.

## Deleting your data

Delete a repository's data from one of its workflows (see the data-use page), or write to
<info@falkordb.com>. Records are kept 13 months.

# Telemetry (opt-in, beta)

The action can send a few numbers per run, so your repository and your org get a page with the
time the selection saved and its safety record (the post-merge check of every merged pull request).
It is **off by default**. Off, the action sends nothing, requests no token and runs no telemetry code.

| `telemetry` | What is sent | Where it shows |
|---|---|---|
| `off` (default) | nothing | |
| `counts` | anonymous numbers: tests known, selected and run, estimated and measured seconds, why a run took the whole suite | one "unlisted repositories" line on the public page |
| `dashboard` | the same, plus the pull request number, the author type (`agent`, `person` or `bot`) and, for a miss, the missed test ids | your repository's page and your org's page, for members of the org; `telemetry-public: true` lists a public repository |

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
      # ... checkout, setup ...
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

`report` inputs: `junit` (a glob, required), `telemetry`, `telemetry-public`, `telemetry-endpoint`,
`telemetry-headers` (as the main step), `runner` (who wrote the JUnit: `auto`, `pytest`, `go`,
`cargo`, `nextest`, `jest`, `vitest`, `dotnet`, `maven`, `gradle`), `workers` (machines or processes
the tests ran on side by side), `test-step-start` (epoch seconds when the test step started; empty
= the job's start) and `github-token`.

**`id-token: write` reaches every step of the job**, the tests included, and a pull request can
change its tests. GitHub gives a fork's pull request no token, so this concerns branches of your own
repository and merge queue runs. A token proves only which repository, workflow, branch and event a
job is: it opens nothing unless something trusts it. If a cloud role (AWS, Azure, GCP) or another
service trusts this repository's tokens, pin its trust policy to the default branch, a workflow
(`job_workflow_ref`) or an environment, so a pull request's job can't assume it; or leave telemetry off.

## It never fails or slows a job

- One attempt to send, 2 seconds in all including the token request, no retries; each command stops
  at a wall-clock limit (15 s; 30 s for the tests event; 120 s for the post-merge check).
- A failure (the collector down or refusing, a token request that fails, a bad input) is a warning
  on the run and nothing more: the exit code, the selection and the outputs never change, and every
  telemetry step runs with `continue-on-error`.
- A `telemetry` value other than `off`, `counts` or `dashboard` is a warning, and nothing is sent.

## Your own collector

The events are OpenTelemetry log records (OTLP/HTTP, JSON). `telemetry-endpoint` sends them to your
own OpenTelemetry collector instead of ours (`https://tia-telemetry.falkordb.com`), and
`telemetry-headers` adds headers to each request, `k1=v1,k2=v2` (the `OTEL_EXPORTER_OTLP_HEADERS`
format). Every request carries the job's OIDC token as `Authorization: Bearer`, with the audience set
to your endpoint's origin.

## Deleting your data

An org admin deletes the org's data from the site's Setup page, or by writing to
<info@falkordb.com>. Records are kept 13 months.

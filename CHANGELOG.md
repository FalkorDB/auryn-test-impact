# Changelog

Release notes are on the [releases page](https://github.com/FalkorDB/auryn-test-impact/releases).
This file lists what is merged and not yet released.

## Unreleased

### Opt-in telemetry (beta, off by default)

- New inputs `telemetry` (`off` | `counts` | `dashboard`, default `off`), `telemetry-public`,
  `telemetry-endpoint` (default `https://tia-telemetry.falkordb.com`) and `telemetry-headers`.
  With telemetry on, the main step sends one selection event per run, and a pull request run keeps
  its selection as an artifact (`auryn-tia-selection-<pr>`, 30 days) for the post-merge check.
- New step `FalkorDB/auryn-test-impact/report`: after the tests, the tests event from JUnit; on the
  default branch, the post-merge check of the merged pull requests' selections.
- The job needs `id-token: write` (a GitHub OIDC token proves the repository and run). The payload
  is printed in the log before it is sent; never source, paths, function or branch names, commit
  messages, names, logins or emails. See [Telemetry](docs/telemetry.md).
- Public repositories only, for now: in a private or internal repository, with the default
  endpoint, one notice and nothing sent (no token request, no network). Your own endpoint takes any.
- Off is a strict no-op: no process, no file, no token request, no network. On, nothing can fail
  or hold the job: one 2-second attempt, a wall-clock limit per command, and any failure is a warning.

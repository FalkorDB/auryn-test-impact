# auryn-test-impact

Run only the tests a pull request needs.

This GitHub Action keeps a code graph of your repository in [FalkorDB](https://www.falkordb.com),
using [Auryn](https://github.com/FalkorDB/Auryn), with the coverage of every test attached to it. On
each pull request it reads the diff, finds the code that changed, and outputs the tests that run
that code. Your workflow runs those tests and skips the rest.

## What it saves

We replayed 139 real commits from three open-source projects. Each commit ran its full test suite,
then only the tests Auryn selected. These are the averages per commit:

| Project | Suite | Full run | Auryn's step | Selected tests | Time saved |
|---|---|---|---|---|---|
| [networkx](https://github.com/networkx/networkx) (Python) | 4,995 tests | 5 min | 4 s | 23 s | **91%** |
| [FalkorDB](https://github.com/FalkorDB/FalkorDB) (Rust + Python) | 3,017 tests | 26 min | 32 s | 10 min | **58%** |
| [zap](https://github.com/uber-go/zap) (Go) | 257 tests | 2 s | 1 s | under 1 s | 46% |

- **Auryn's step** updates the graph and picks the tests. Installing Auryn adds a few seconds (with uv; 5–7 s measured here).
- **0 tests missed:** every test that needed to run was selected.
- **On a single commit the gap can be much larger.** On FalkorDB #4163, 7 of its 3,005 tests ran in
  3.5 s, instead of the 24 min full run.
- **zap's whole suite runs in 2 s,** so there's little to save: the action pays off on slow suites.

## Safety

A skipped test that should have run is a bug that reaches your main branch, so when the action
isn't sure, it runs more:

- **Coverage is recorded, not guessed.** Every push to the default branch runs each test on its own
  and records the exact lines it executes. A test is skipped only when none of those lines changed.
- **A new or changed test always runs.**
- **A test that failed last time runs again,** until it passes.
- **The whole suite runs** when the change could affect any test:
  - a build or dependency file changed (`pyproject.toml`, `go.mod`, `Cargo.toml`, a lock file, a `Makefile`…);
  - a git submodule moved to another commit;
  - any other file at the top of the repository changed, other than documentation, licences and
    lint settings.

  In that case the action sets `run-all` to `true` and leaves `tests` empty. Your workflow runs its
  usual command (`pytest`, `go test ./...`, `cargo test`); it doesn't get a list of every test.
- **A config or data file in a subfolder** runs every test under that folder.
- **If the action itself fails,** for example because it can't reach FalkorDB, the workflow in
  [step 3](#3-add-the-workflow) runs the whole suite.

Keep a full-suite run somewhere as well, for example nightly or on merge. It catches anything
that coverage can't see, such as a test that depends on timing or on another test's leftovers.

## What's supported

| | |
|---|---|
| Test runners | **pytest** (with `pytest-cov`), **go test**, **cargo test** (with `llvm-tools-preview`), plus any other runner that can run one test at a time and write LCOV, Cobertura or Go coverage ([custom runners](#custom-runners)) |
| Events | `push` to the default branch; `pull_request` when opened, synchronized, reopened or closed |
| Runners | Linux GitHub-hosted or self-hosted runners with Python 3.12+ |
| FalkorDB | Any instance the runner can reach: FalkorDB Cloud or self-hosted |

## Set it up

This takes about 10 minutes. The example uses a Python project with pytest; [step 3](#3-add-the-workflow)
shows the change for Go and Rust.

### 1. Get a FalkorDB instance

The graph has to outlive each CI run, so the action needs a FalkorDB instance that stays up: a
[FalkorDB Cloud](https://app.falkordb.cloud) instance, or your own:

```sh
docker run -d -p 6379:6379 -v falkordb-data:/data falkordb/falkordb:latest
```

Make sure GitHub's runners can reach it. With a self-hosted instance, either open the port to
GitHub's runners or use self-hosted runners.

### 2. Store the connection in the repository

In the repository, go to **Settings → Secrets and variables → Actions**:

- On the **Variables** tab, add `FALKORDB_HOST`, the instance's host name.
- On the **Secrets** tab, add `FALKORDB_PASSWORD`, if the instance has a password.

### 3. Add the workflow

Create `.github/workflows/tests.yml`:

```yaml
name: tests
on:
  push:
    branches: [main]                      # your default branch
  pull_request:
    types: [opened, synchronize, reopened, closed]   # "closed" deletes the PR's graph

concurrency:                              # one run per PR at a time
  group: tests-${{ github.event.pull_request.number || github.ref }}
  cancel-in-progress: true

jobs:
  test:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0                  # the history, to find where the PR branched off...
          filter: blob:none               # ...without downloading every old version of every file

      - uses: actions/setup-python@v5
        if: github.event.action != 'closed'
        with:
          python-version: "3.12"
      - run: pip install -e . pytest pytest-cov
        if: github.event.action != 'closed'

      - id: auryn
        uses: FalkorDB/auryn-test-impact@v1
        continue-on-error: true           # if Auryn fails, the next step runs everything
        with:
          falkordb-host: ${{ vars.FALKORDB_HOST }}
          falkordb-password: ${{ secrets.FALKORDB_PASSWORD }}

      - name: Run the selected tests
        if: github.event_name == 'pull_request' && github.event.action != 'closed'
        env:
          TESTS: ${{ steps.auryn.outputs.tests }}
          ALL: ${{ steps.auryn.outcome != 'success' || steps.auryn.outputs.run-all == 'true' }}
        run: |
          if [ "$ALL" = true ]; then pytest
          elif [ -n "$TESTS" ]; then pytest $TESTS
          else echo "No tests affected."; fi
```

The setup steps install what your tests need, as your current workflow already does. Only the last
step changes between languages:

<details><summary><b>Go</b>: test ids are <code>package/dir::TestName</code></summary>

```yaml
        run: |
          if [ "$ALL" = true ]; then go test ./...
          elif [ -n "$TESTS" ]; then
            for pkg in $(tr ' ' '\n' <<<"$TESTS" | sed 's/::.*//' | sort -u); do
              names=$(tr ' ' '\n' <<<"$TESTS" | grep "^$pkg::" | sed 's/.*:://' | paste -sd'|' -)
              go test "./$pkg" -run "^($names)\$"
            done
          else echo "No tests affected."; fi
```
</details>

<details><summary><b>Rust</b>: test ids are <code>path/file.rs::module::test_fn</code></summary>

Install the coverage tools in the setup step: `rustup component add llvm-tools-preview`.

```yaml
        run: |
          if [ "$ALL" = true ]; then cargo test --workspace
          elif [ -n "$TESTS" ]; then
            cargo test --workspace -- $(tr ' ' '\n' <<<"$TESTS" | sed 's/.*:://' | sort -u)
          else echo "No tests affected."; fi
```
cargo matches test names as substrings, so a test elsewhere with the same name also runs.
</details>

### 4. Merge it to the default branch

The first push to the default branch builds the graph and records coverage. To do that it runs
the whole suite **one test at a time**, so this first run takes longer than your normal suite: about
5 minutes for networkx's 10,288 tests. Each later push to the default branch updates only what changed.

Until this has run once, pull requests fail with *"No graph for main yet"*.

### 5. Open a pull request

The **Run the selected tests** step runs only the affected tests. The job's summary page says how
many, and why:

```
14 tests selected
- 14: run the changed code
▸ The tests
```

The list itself is folded under **The tests**, with the reason each one was picked.

## How it works

- **Default branch:** every push copies the default branch's graph, updates the copy to the new
  commit (only the files that changed), records coverage, then swaps the copy in at once. A pull
  request that reads the graph meanwhile never sees it half-updated.
- **Pull requests:** each one gets its own copy of the default branch's graph. On every push the copy
  moves to the PR's latest commit, so pull requests never see each other's changes. Tests are
  selected from the diff between the PR and the commit it branched off. The copy expires after
  `pr-graph-ttl` without a run, and is deleted when the PR closes.
- **Selection:** a test runs when the lines it executed changed. A change that touches only
  comments, blank lines or docstrings can't change any test's outcome, so it runs nothing.

## Inputs and outputs

| Input | Default | |
|---|---|---|
| `falkordb-host` | *(required)* | FalkorDB host |
| `falkordb-port` | `6379` | |
| `falkordb-username`, `falkordb-password` | | If the instance requires a login |
| `falkordb-ssl` | `false` | Connect over TLS |
| `graph` | `owner/repo` | Name of the default branch's graph. PRs use `<graph>__pr-<n>` |
| `pr-graph-ttl` | `7d` | Delete a PR's graph after this long without a run |
| `runners` | *(detected)* | Which runners record coverage, e.g. `cargo` or `pytest go` |
| `default-branch` | the repository's | |
| `auryn-version` | latest | Pin an Auryn version |

| Output | |
|---|---|
| `tests` | Space-separated test ids to run. Empty when nothing is affected, or when `run-all` is `true` |
| `run-all` | `true` when the change needs the whole suite |
| `graph` | The graph this run used |

## Custom runners

Runners are detected from `pytest.ini`/`pyproject.toml`/`conftest.py`, `go.mod` and `Cargo.toml`.
To pick them yourself, or to add one the action doesn't know, add `.auryn/tests.toml`:

```toml
[[runner]]
name = "integration"
kind = "command"                          # or pytest | go | cargo
root = "tests/integration"
list = "./list_tests.sh"                  # prints one test id per line
run  = "./run_one.sh {id} {coverage_out}" # runs one test, writes its coverage
format = "lcov"                           # lcov | cobertura | go
```

## Limits

- **Pull requests from forks** get no secrets, so they can't reach a password-protected FalkorDB.
- **Coverage comes from the default branch.** A test that fails only on a pull request isn't
  remembered yet.
- **Test ids are file-based** (`path::test`). For Go and Rust, the workflow turns them into the
  runner's own arguments, as shown in step 3.

## Developing the action

See [dev/README.md](dev/README.md). It runs the whole flow locally with
[act](https://github.com/nektos/act) against real projects.

# Coverage gates

A pull request that runs 3% of the tests uploads about 3% of the coverage. A gate that compares it
with the default branch, such as Codecov's `codecov/project` or Coveralls' coverage change, reads
that as a drop the pull request didn't cause. On FalkorDB, pull requests that ran none of a suite's
tests showed **−24%**.

The fix is to **carry the skipped tests' coverage forward** from the base commit. A test the action
skipped runs no changed code, so its coverage is the same as on the base commit, and reusing it
is the same as running it again. The tests that did run upload their own coverage as usual.

With it, FalkorDB's pull requests show what they changed: −0.15% to +0.19% instead of −24%.
On Auryn, a pull request running a small selection showed −0.01% (87.31%), and its
`codecov/patch` flagged the 2 changed lines no test ran.

The action notices a Codecov or Coveralls setup that carries nothing forward, and says so in the
run's notices and its summary.

## Codecov

Upload a run of every test under one flag, and a selection under another. Codecov carries the
first forward from the parent commit when a commit has no upload of its own under it.

Auryn's own CI is set up this way: [`codecov.yml`](https://github.com/FalkorDB/Auryn/blob/main/codecov.yml),
the selected run in [`test-impact.yml`](https://github.com/FalkorDB/Auryn/blob/main/.github/workflows/test-impact.yml)
and the full one in [`tests.yml`](https://github.com/FalkorDB/Auryn/blob/main/.github/workflows/tests.yml).

**`codecov.yml`:**

```yaml
flag_management:
  individual_flags:
    - name: tests
      carryforward: true
```

**The upload,** in a job of its own after the tests:

```yaml
  test:
    outputs:
      run-all: ${{ steps.auryn.outputs.run-all }}
      selected: ${{ steps.auryn.outputs.selected }}
    steps:
      # ...
      - id: auryn
        uses: FalkorDB/auryn-test-impact@v1
        continue-on-error: true   # the action failed: run every test (steps.auryn.outcome)
      # ... the tests, writing coverage.xml
      - uses: actions/upload-artifact@v4
        if: ${{ !cancelled() && hashFiles('coverage.xml') != '' }}
        with:
          name: coverage
          path: coverage.xml

  coverage-upload:
    needs: test
    # something ran: every test, or a selection (see "no tests selected" below)
    if: ${{ !cancelled() && (needs.test.outputs.run-all != 'false' || needs.test.outputs.selected != '0') }}
    runs-on: ubuntu-latest
    permissions:
      contents: read
      id-token: write   # OIDC: no token secret
    steps:
      - uses: actions/checkout@v7
      - uses: actions/download-artifact@v4
        with:
          name: coverage
      - uses: codecov/codecov-action@v7
        with:
          use_oidc: true
          fail_ci_if_error: true
          files: coverage.xml
          disable_search: true
          flags: tests${{ needs.test.outputs.run-all == 'false' && '-selected' || '' }}
```

A test run that wrote no report fails the upload job (no artifact to download): that is the
point, a missing report should show. Pin the actions by commit SHA in your own workflow.

- **A job of its own:** the job that can ask for an OIDC token runs no tests, so neither your
  tests nor their dependencies can get one. If another workflow calls this one (a release workflow
  running the test suite, say), the calling job must grant `id-token: write` too: a called workflow
  gets no more than its caller grants, even for a job it skips. With a token secret instead
  (`token: ${{ secrets.CODECOV_TOKEN }}`), the step can stay in the test job.
- **`files` and `disable_search`:** name your report. Without them Codecov searches the
  repository, and uploads any coverage-format file it finds, test fixtures included.
- **`fail_ci_if_error`:** a report Codecov didn't get shows as a failed job, not a warning.
- **Tests run in several commands** (`xargs` splitting a long selection, or one command per
  suite): make them add to one report, not overwrite it. With pytest-cov, `--cov-append`.
- **Tests split across runners:** each runner keeps its own report (`coverage-1`, `coverage-2`,
  ...), and the upload job downloads them all (`pattern: coverage-*`, each into its own
  directory) and sends them as one upload under the one flag, listing every file in `files`
  (comma-separated: `find coverage -name coverage.xml | paste -sd,` in a step before). Check that every runner's report is there first, and fail if one is missing:
  part of a run uploaded under `tests` replaces the carried-forward coverage and shows a drop the
  pull request didn't cause.
- **A merge queue:** upload on `merge_group` too, as for a pull request, if you will make Codecov's
  statuses required. The queue's commit gets no status otherwise.

- **Pushes to your default branch** run every test and upload under `tests`: each commit there
  keeps a full report to carry forward.
- **A pull request that runs every test** (`run-all` is `true`, or the action failed) uploads
  under `tests` too.
- **A selection** uploads under `tests-selected`. Codecov combines it with the `tests` coverage
  carried forward, so the project's coverage stays the default branch's, plus what the pull
  request changed.
- **Patch coverage stays honest:** the action selects the tests that ran the changed code on the
  base commit, and `codecov/patch` checks which changed lines they actually covered: a new line no
  test reaches shows as missed.
- **A pull request that selects no tests** has nothing to upload, and Codecov then posts **no
  status** on it: it carries coverage forward only onto a commit that has an upload. So a Codecov
  status you make required blocks such a pull request. The workarounds don't help: an unforced
  `empty-upload` fails both statuses when a code file changed, and an empty report is processed
  but gets no status. Make the statuses required only if your pull requests nearly always select a
  test, or leave them advisory.
- **Run the same tests on both sides.** The default branch's full run and a pull request's run of
  every test should leave out the same tests (ones that need a service the pull request's jobs
  don't start, say). Any test only one side runs shows as a small difference unrelated to the change.
- **Only suites the action selects need this.** Coverage from tests that always run all of them
  can keep its upload as it is.

**Leave the project threshold at 1% or more.** When Codecov hasn't finished processing the parent
commit's uploads, a pull request carries part of them, and shows a small drop (−0.8% on FalkorDB).

```yaml
coverage:
  status:
    project:
      default:
        threshold: 1%
```

**What carrying forward can't see:** a pull request that edits a test so it stops running some
code keeps that code's coverage from the base commit. The drop shows on the next full run on your
default branch, not on the pull request.

## Coveralls

Use parallel builds with the same two flags, and carry the full one forward when the build finishes.
`allow-empty` keeps a pull request that selects no tests from failing: it uploads no coverage,
which Coveralls rejects by default.

```yaml
      - uses: coverallsapp/github-action@v2
        with:
          parallel: true
          allow-empty: true
          flag-name: tests${{ steps.auryn.outputs.run-all == 'false' && '-selected' || '' }}

  # once every test job is done
  finish:
    needs: test
    if: ${{ !cancelled() }}
    runs-on: ubuntu-latest
    steps:
      - uses: coverallsapp/github-action@v2
        with:
          parallel-finished: true
          carryforward: tests
```

## Other gates

- **A gate on new code only,** such as SonarQube's default "Coverage on New Code" or Codecov's
  `codecov/patch`: it needs no change.
- **A gate on the whole project's coverage, with no way to carry coverage forward:** check it
  on your default branch, where every test runs, rather than on pull requests.

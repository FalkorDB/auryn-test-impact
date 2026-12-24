# Coverage gates

A pull request that runs 3% of the tests uploads about 3% of the coverage. A gate that compares it
with the default branch, such as Codecov's `codecov/project` or Coveralls' coverage change, reads
that as a drop the pull request didn't cause. On FalkorDB, pull requests that ran none of a suite's
tests showed **−24%**.

The fix is to **carry the skipped tests' coverage forward** from the base commit. A test the action
skipped runs no changed code, so its coverage is the same as on the base commit, and reusing it
is the same as running it again. The tests that did run upload their own coverage as usual.

With it, FalkorDB's pull requests show what they changed: −0.15% to +0.19% instead of −24%.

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

**The upload step,** after the tests:

```yaml
      - uses: codecov/codecov-action@v7
        if: hashFiles('coverage.xml') != ''
        with:
          token: ${{ secrets.CODECOV_TOKEN }}
          files: coverage.xml
          disable_search: true
          flags: tests${{ steps.auryn.outputs.run-all == 'false' && '-selected' || '' }}
```

- **`files` and `disable_search`:** name your report. Without them Codecov searches the
  repository, and uploads any coverage-format file it finds, test fixtures included.
- **`if: hashFiles(...)`:** a pull request that selects no tests writes no report, so there is
  nothing to upload.
- **No token secret?** Use OIDC: `use_oidc: true` instead of `token`, and `id-token: write` in the
  job's `permissions`. If another workflow calls this one (a release workflow running the test
  suite, say), the calling job must grant `id-token: write` too: a called workflow gets no more
  than its caller grants.
- **Tests run in several commands** (`xargs` splitting a long selection, or one command per
  suite): make them add to one report, not overwrite it. With pytest-cov, `--cov-append`.

- **Pushes to your default branch** run every test and upload under `tests`: each commit there
  keeps a full report to carry forward.
- **A pull request that runs every test** (`run-all` is `true`, or the action failed) uploads
  under `tests` too.
- **A selection** uploads under `tests-selected`. Codecov combines it with the `tests` coverage
  carried forward, so the project's coverage stays the default branch's, plus what the pull
  request changed.
- **Patch coverage stays honest:** the action selects the tests that run the changed code, so
  the changed lines are covered by tests that ran.
- **A pull request that selects no tests** uploads nothing, and the Codecov action only warns
  (`fail_ci_if_error` is off by default): Codecov carries all of `tests` forward.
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

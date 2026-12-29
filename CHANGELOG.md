# Changelog

Release notes are on the [releases page](https://github.com/FalkorDB/auryn-test-impact/releases).
This file lists what is merged and not yet released.

## Unreleased

- Pull requests: a graph that doesn't know its coverage's commit is never taken for one with no lag.
  Since v1.15.0, with Auryn 1.15.0+, a pull request merged onto a commit the default branch's graph
  wasn't recorded at yet (its recording still running, or failed) could miss the tests the default
  branch gained since, when the graph's coverage commit was unknown (a recording that saw an
  untracked file such as `*.egg-info`, or a test it couldn't place such as a doctest). The pull
  request is then compared with the graph's commit, as before v1.15.0; with no commit known for the
  graph at all, every test runs.

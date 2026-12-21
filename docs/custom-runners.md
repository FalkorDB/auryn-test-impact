# Custom runners

Runners are detected from `go.mod`, `Cargo.toml`, a `pom.xml` or Gradle build, a `package.json`
that uses Jest or Vitest, and a pytest configuration (`pytest.ini`, `pytest.toml`, `[tool.pytest]` or
`[tool.pytest.ini_options]` in `pyproject.toml`, `[tool:pytest]` in `setup.cfg`, `[pytest]` in
`tox.ini`, or a top-level `conftest.py`). A Python project with none of these (pytest on its
defaults, or a `unittest` suite pytest can run) names its runner in `.auryn/tests.toml`:

```toml
[[runner]]
kind = "pytest"
```

Any other test suite works too, in any language, if you can give two commands: one that lists the
tests, and one that runs a single test and writes its coverage as LCOV, Cobertura or Go coverage.
For example, a C project's suite can run each test against a binary built with `--coverage` and
convert the result with `lcov`. List the runner in `.auryn/tests.toml`:

```toml
[[runner]]
name = "integration"
kind = "command"                          # or pytest | go | cargo
root = "tests/integration"
list = "./list_tests.sh"                  # prints one test id per line
run  = "./run_one.sh {id} {coverage_out}" # runs one test, writes its coverage to {coverage_out}
format = "lcov"                           # lcov | cobertura | go
```

When no runner is found, the push run fails the job and builds no graph, so pull requests keep
running the whole suite.

If your `.gitignore` ignores `.auryn/`, let this one file through:

```gitignore
**/.auryn/*
!/.auryn/tests.toml
```

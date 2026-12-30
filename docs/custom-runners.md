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

A detected runner (`kind = "pytest"`, `jest`, `vitest`, `go`, `cargo`, `maven` or `gradle`) runs its
tool's plain command, from `node_modules/.bin` for Jest and Vitest. A suite that needs flags or a
config the tool doesn't find on its own gives its command, which replaces the tool's, flags
included; for example, Jest with a config outside the repository's root:

```toml
[[runner]]
kind = "jest"
command = "npx jest --config scripts/jest/jest.config.js"
```

When no runner is found, or most of a runner's tests fail while recording (the wrong command or a
missing dependency), the push run's Auryn step fails and records nothing, so pull requests keep
running the whole suite (or keep selecting from the previous graph). With the quick start's
`continue-on-error: true` the job stays green, so the step also writes an error annotation on the
run's page and a step summary that names the cause and the fix.

If your `.gitignore` ignores `.auryn/`, let this one file through:

```gitignore
**/.auryn/*
!/.auryn/tests.toml
```

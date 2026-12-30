# Other languages

Start from the [quick start](../README.md#quick-start) and keep its trigger, permissions,
concurrency group and Auryn's step. Swap its Python setup for your language's, and its
`Run the tests` step for the one below, `env:` included: the step reads `ALL` and `TESTS_FILE`
from Auryn's outputs. Test ids differ per runner, so each step turns them into that runner's
arguments. When Auryn selected tests and `TESTS_FILE` isn't set (the `env:` line left out), the
step fails instead of running nothing; the whole-suite path (`ALL` is `true`) doesn't read it.

<details><summary><b>Go</b>: test ids are <code>package/dir::TestName</code></summary>

```yaml
      - uses: actions/setup-go@v7
        with:
          go-version-file: go.mod
```

```yaml
      - name: Run the tests
        env:
          ALL: ${{ steps.auryn.outcome != 'success' || steps.auryn.outputs.run-all != 'false' }}   # a failure: every test
          TESTS_FILE: ${{ steps.auryn.outputs.tests-file }}
        run: |
          if [ "$ALL" = true ]; then go test ./...
          elif [ ! -s "${TESTS_FILE:?not set: add TESTS_FILE to the env}" ]; then echo "No tests affected."
          else
            for pkg in $(sed 's/::.*//' "$TESTS_FILE" | sort -u); do
              names=$(grep "^$pkg::" "$TESTS_FILE" | sed 's/.*:://' | paste -sd'|' -)
              go test "./$pkg" -run "^($names)\$"
            done
          fi
```
</details>

<details><summary><b>Rust</b>: test ids are <code>path/file.rs::module::test_fn</code></summary>

```yaml
      - uses: dtolnay/rust-toolchain@stable
        with:
          components: llvm-tools-preview      # the coverage tools
```

```yaml
      - name: Run the tests
        env:
          ALL: ${{ steps.auryn.outcome != 'success' || steps.auryn.outputs.run-all != 'false' }}   # a failure: every test
          TESTS_FILE: ${{ steps.auryn.outputs.tests-file }}
        run: |
          if [ "$ALL" = true ]; then cargo test --workspace
          elif [ ! -s "${TESTS_FILE:?not set: add TESTS_FILE to the env}" ]; then echo "No tests affected."
          else sed 's/.*:://' "$TESTS_FILE" | sort -u | xargs -r cargo test --workspace --; fi
```

cargo matches test names as substrings, so a test elsewhere with the same name also runs.
</details>

<details><summary><b>JavaScript / TypeScript (Jest or Vitest)</b>: test ids are test files, <code>src/foo.test.ts</code></summary>

A test is a whole test **file**. Install your dependencies first: the action uses the project's own
`jest` or `vitest` from `node_modules/.bin`. Vitest needs a coverage provider, such as
`@vitest/coverage-v8`.

```yaml
      - uses: actions/setup-node@v7
        with:
          node-version: 22
          cache: npm
      - run: npm ci
```

```yaml
      - name: Run the tests (Jest)
        env:
          ALL: ${{ steps.auryn.outcome != 'success' || steps.auryn.outputs.run-all != 'false' }}   # a failure: every test
          TESTS_FILE: ${{ steps.auryn.outputs.tests-file }}
        run: |
          if [ "$ALL" = true ]; then npx jest
          elif [ ! -s "${TESTS_FILE:?not set: add TESTS_FILE to the env}" ]; then echo "No tests affected."
          else xargs -r -d '\n' -a "$TESTS_FILE" npx jest --runTestsByPath; fi
```

```yaml
      - name: Run the tests (Vitest)
        env:
          ALL: ${{ steps.auryn.outcome != 'success' || steps.auryn.outputs.run-all != 'false' }}   # a failure: every test
          TESTS_FILE: ${{ steps.auryn.outputs.tests-file }}
        run: |
          if [ "$ALL" = true ]; then npx vitest run
          elif [ ! -s "${TESTS_FILE:?not set: add TESTS_FILE to the env}" ]; then echo "No tests affected."
          else xargs -r -d '\n' -a "$TESTS_FILE" npx vitest run; fi
```

**A config Jest or Vitest doesn't find on its own** (one in a subfolder,
`jest --config scripts/jest/jest.config.js`, or flags your `npm test` passes): add the same flags to both commands above, and tell Auryn's recording,
which otherwise runs plain `jest` (or `vitest`) and finds the default config, in
`.auryn/tests.toml`:

```toml
[[runner]]
kind = "jest"                                        # or vitest
command = "npx jest --config scripts/jest/jest.config.js"   # replaces the tool, flags included
```
</details>

<details><summary><b>Java (Maven or Gradle)</b>: test ids are <code>path/FooTest.java::FooTest::method</code></summary>

JUnit 5 tests (any JUnit Platform engine; JUnit 4 through `junit-vintage-engine`). While it records,
Auryn adds JaCoCo's agent and its own to the test JVMs; your build needs no change.

```yaml
      - uses: actions/setup-java@v6
        with:
          distribution: temurin
          java-version: 21        # the JDK your build already uses
          cache: maven            # or gradle
```

The ids become `-Dtest=org.ex.FooTest#a+b,org.ex.FooTest$Inner#c` (Maven) or `--tests` filters
(Gradle). The package comes from each test file's `package` line:

```yaml
      - name: Run the tests
        env:
          ALL: ${{ steps.auryn.outcome != 'success' || steps.auryn.outputs.run-all != 'false' }}   # a failure: every test
          TESTS_FILE: ${{ steps.auryn.outputs.tests-file }}
        run: |
          [ "$ALL" = true ] || : "${TESTS_FILE:?not set: add TESTS_FILE to the env}"
          ids() {  # path::Outer::Inner::method -> org.ex.Outer$Inner and method
            awk -F'::' -v fmt="$1" 'NF >= 3 {
              if (!($1 in pkg)) { pkg[$1] = ""
                while ((getline l < $1) > 0) if (l ~ /^[ \t]*package[ \t]/) {
                  sub(/^[ \t]*package[ \t]+/, "", l); sub(/[ \t;].*$/, "", l); pkg[$1] = l "."; break }
                close($1) }
              c = $2; for (i = 3; i < NF; i++) c = c "$" $i; k = pkg[$1] c
              if (fmt == "gradle") { printf "--tests\n%s.%s\n", k, $NF; next }
              if (!(k in m)) o[++n] = k; m[k] = (k in m) ? m[k] "+" $NF : $NF }
              END { if (fmt != "gradle") { for (i = 1; i <= n; i++) printf "%s%s#%s", (i > 1 ? "," : ""), o[i], m[o[i]]; print "" } }' "$TESTS_FILE"
          }
          # the build the repository has, through its wrapper when it has one
          if [ -f gradlew ] || [ -n "$(ls settings.gradle* build.gradle* 2>/dev/null)" ]; then
            GRADLE=gradle; [ -f gradlew ] && GRADLE=./gradlew
            if [ "$ALL" = true ]; then $GRADLE test
            elif [ -s "$TESTS_FILE" ]; then ids gradle | tr '\n' '\0' | xargs -0 $GRADLE test
            else echo "No tests affected."; fi
          else
            MVN=mvn; [ -f mvnw ] && MVN=./mvnw
            if [ "$ALL" = true ]; then $MVN -B test
            elif [ -s "$TESTS_FILE" ]; then
              find . -path '*/target/surefire-reports' -type d -prune -exec rm -rf {} +   # (only this run's count)
              $MVN -B test -Dtest="$(ids maven)" -Dsurefire.failIfNoSpecifiedTests=false
              # (a module without the selected tests passes; none of them run anywhere is a mismatch, not a pass)
              find . -path '*/target/surefire-reports/TEST-*.xml' -print -quit | grep -q . ||
                { echo "::error::None of the selected tests ran: their ids don't match this build."; exit 1; }
            else echo "No tests affected."; fi
          fi
```
</details>

Another runner, or another language? See [Custom runners](custom-runners.md).

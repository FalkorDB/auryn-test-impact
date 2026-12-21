# Other languages

Change step ① (setup) and step ② (run) of the [quick-start workflow](../README.md#quick-start). Test ids differ per runner, so the
run step turns them into that runner's arguments.

<details><summary><b>Go</b>: test ids are <code>package/dir::TestName</code></summary>

```yaml
      - uses: actions/setup-go@v5
        if: github.event.action != 'closed'
        with:
          go-version-file: go.mod
```

```yaml
        run: |
          if [ "$ALL" = true ]; then go test ./...
          elif [ -s "$TESTS_FILE" ]; then
            for pkg in $(sed 's/::.*//' "$TESTS_FILE" | sort -u); do
              names=$(grep "^$pkg::" "$TESTS_FILE" | sed 's/.*:://' | paste -sd'|' -)
              go test "./$pkg" -run "^($names)\$"
            done
          else echo "No tests affected."; fi
```
</details>

<details><summary><b>Rust</b>: test ids are <code>path/file.rs::module::test_fn</code></summary>

```yaml
      - uses: dtolnay/rust-toolchain@stable
        if: github.event.action != 'closed'
        with:
          components: llvm-tools-preview      # the coverage tools
```

```yaml
        run: |
          if [ "$ALL" = true ]; then cargo test --workspace
          elif [ -s "$TESTS_FILE" ]; then
            sed 's/.*:://' "$TESTS_FILE" | sort -u | xargs -r cargo test --workspace --
          else echo "No tests affected."; fi
```

cargo matches test names as substrings, so a test elsewhere with the same name also runs.
</details>

<details><summary><b>JavaScript / TypeScript (Jest or Vitest)</b>: test ids are test files, <code>src/foo.test.ts</code></summary>

A test is a whole test **file**. Install your dependencies first: the action uses the project's own
`jest` or `vitest` from `node_modules/.bin`. Vitest needs a coverage provider, such as
`@vitest/coverage-v8`.

```yaml
      - uses: actions/setup-node@v4
        if: github.event.action != 'closed'
        with:
          node-version: 22
          cache: npm
      - run: npm ci
        if: github.event.action != 'closed'
```

```yaml
        run: |   # Jest
          if [ "$ALL" = true ]; then npx jest
          elif [ -s "$TESTS_FILE" ]; then xargs -r -d '\n' -a "$TESTS_FILE" npx jest --runTestsByPath
          else echo "No tests affected."; fi
```

```yaml
        run: |   # Vitest
          if [ "$ALL" = true ]; then npx vitest run
          elif [ -s "$TESTS_FILE" ]; then xargs -r -d '\n' -a "$TESTS_FILE" npx vitest run
          else echo "No tests affected."; fi
```
</details>

<details><summary><b>Java (Maven or Gradle)</b>: test ids are <code>path/FooTest.java::FooTest::method</code></summary>

JUnit 5 tests (any JUnit Platform engine; JUnit 4 through `junit-vintage-engine`). While it records,
Auryn adds JaCoCo's agent and its own to the test JVMs; your build needs no change.

```yaml
      - uses: actions/setup-java@v4
        if: github.event.action != 'closed'
        with:
          distribution: temurin
          java-version: 21        # the JDK your build already uses
          cache: maven            # or gradle
```

The ids become `-Dtest=org.ex.FooTest#a+b,org.ex.FooTest$Inner#c` (Maven) or `--tests` filters
(Gradle). The package comes from each test file's `package` line:

```yaml
        run: |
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
            elif [ -s "$TESTS_FILE" ]; then $MVN -B test -Dtest="$(ids maven)" -Dsurefire.failIfNoSpecifiedTests=false
            else echo "No tests affected."; fi
          fi
```
</details>

Another runner, or another language? See [Custom runners](custom-runners.md).

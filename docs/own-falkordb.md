# Using your own FalkorDB

The cache keeps the graph private to CI. To use it from elsewhere too, for example from your team's
coding agents through Auryn's MCP server, keep it on a [FalkorDB](https://www.falkordb.com)
instance instead: [FalkorDB Cloud](https://app.falkordb.cloud), or your own
(`docker run -d -p 6379:6379 -v falkordb-data:/data falkordb/falkordb:latest`), reachable from your
runners. Add the host as a repository variable and the password as a secret:

```yaml
        with:
          falkordb-host: ${{ vars.FALKORDB_HOST }}
          falkordb-password: ${{ secrets.FALKORDB_PASSWORD }}
```

The default branch's graph is then `<graph>`, and each pull request gets a copy, `<graph>__pr-<n>`,
deleted when it closes; a merge queue group gets `<graph>__mq-<commit>-<run>`, deleted once its
tests are selected (or an hour later, if the run dies first). Pull requests from forks get no secrets, so they can't reach a
password-protected instance (they run the whole suite).

<details><summary>Changing the installed language plugins</summary>

When a language's plugin is no longer installed, the graph keeps that language's nodes. If its
files are gone too, or after the upgrade from v1.1 (which installed every plugin, infrastructure
ones included), those nodes can only add tests. If you leave out a language with `languages:` while
its files are still there, delete the graph so the next push rebuilds it: its nodes would stop
following edits to those files.
</details>

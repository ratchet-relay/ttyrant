# Contributing to TTYrant

Bug reports, fixes and ideas are welcome. TTYrant is a small project with one
maintainer, so a short conversation before a big change saves everyone time.

## Before you start

- **Bugs:** open an issue with the steps that reproduce it, your TTYrant
  version, your macOS version and your chip.
- **Features:** open an issue describing the problem first, before any code.
  Some features don't fit the design, and it's better to find that out before
  you've built one.
- **Security problems:** don't open an issue. See [SECURITY.md](SECURITY.md).

## Building and testing

See "Build from source" in the [README](README.md). Before you open a pull
request:

```sh
swift build --build-tests
swift test --skip-build
```

`swift test` skips the tests of the SQL Server driver that need a server, as there is none
for macOS. CI runs them on Linux, against SQL Server 2022 and 2025, when `SQLServerDriver`,
`DatabaseDriver` or something else the driver is made of changed. It builds FreeTDS from the
source in `Vendor/freetds` for that, so after a change there also run them on your Mac, with
the library that ships. Docker runs the servers:

```sh
export TTYRANT_TEST_SQLSERVER_PASSWORD='Any-Str0ng-pass'
for year in 2022 2025; do
  docker run -d --platform linux/amd64 --name "ttyrant-mssql-$year" -p "127.0.0.1:1${year}:1433" \
    -e ACCEPT_EULA=Y -e MSSQL_SA_PASSWORD="$TTYRANT_TEST_SQLSERVER_PASSWORD" \
    "mcr.microsoft.com/mssql/server:$year-latest"
done
sleep 20
TTYRANT_TEST_SQLSERVER=127.0.0.1:12022,127.0.0.1:12025 TTYRANT_TEST_SQLSERVER_REQUIRED=1 \
  swift test --filter 'SQLServerDriverTests|FreeTDSTests'
```

`TTYRANT_TEST_SQLSERVER_CANCELS=5000` stops many more queries, for a change to how that is
done. `TTYRANT_TEST_SQLSERVER_TLS` and `TTYRANT_TEST_SQLSERVER_CA` test certificates; the tests say what they need.
CI does neither.

So the driver and its tests have to build on Linux too: no `import os`, but `Mutex` for a lock.
What Glibc declares in another way than macOS goes in `Tests/Linux/Darwin`.

The sign-in with Entra ID is tested against a stand-in, which needs nothing. To try the
real one, after `az login`, name an Azure SQL database that lets your account and your
address in: `TTYRANT_TEST_AZURE_SQL=name.database.windows.net/database swift test --filter AzureSQLTests`.
Your account has to be able to make tables there. They go in a schema of their own, which is dropped after.

CI runs the same steps on a pull request, and skips them when only docs changed.
The merge queue runs them again and also builds the app with `xcodebuild`. All
checks must pass before a merge. When they fail in the queue, a comment on the pull
request says what failed.

## Pull requests

- One change per pull request. Rebase it on `main` before you open it. Fixes go to
  `main` too, even those meant for a patch release: [RELEASING.md](RELEASING.md)
  says how they get there.
- Add or update tests for what you changed. The app's logic lives in targets
  with no AppKit (`TTYrantKit`, `TerminalEngine`, `DatabaseDriver`, `PluginHost`) so that it
  can be tested.
- Describe what changed and how you tested it. The template has both headings.
- Each pull request needs one label for the release notes: `feature`, `enhancement`,
  `bug` or `internal`. [RELEASING.md](RELEASING.md) says what each one means. If you
  cannot set labels, a maintainer does it.
- Commit messages are one imperative sentence that says what the change does,
  such as "Fetch from the Git panel" or "Keep the connections file readable by
  its owner only".
- Write American English, in code and in prose.
- Only `SwiftTermEngine` may import SwiftTerm, only `PostgresDriver` may
  import libpq, and only `MySQLDriver` may import MariaDB Connector/C, using
  only the `mysql_*` calls Oracle's libmysqlclient has as well (but for `MARIADB_OPT_TLS_PEER_NAME`, which our patch to it adds). Only `SQLServerDriver`
  may import FreeTDS. A change to the vendored SwiftTerm is marked `// TTYrant:` and
  noted in `Vendor/SwiftTerm/VENDORED.md`.
- Icons come from one set, through `Icon`. To add one, name it in
  `Sources/TTYrantUI/Icon.swift` and run `Tools/fetch-icons.sh`; no SF Symbols.
- A new dependency needs a reason, a license compatible with the GPL-3.0, and an
  entry in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md), whose last paragraph
  says what else to update.

## License of contributions

TTYrant is licensed under the GPL-3.0 (see [LICENSE](LICENSE)). By opening a
pull request you agree that your contribution is licensed under the same terms,
and that you have the right to license it.

The TTYrant name and icon are not covered by that license. See
[TRADEMARKS.md](TRADEMARKS.md).

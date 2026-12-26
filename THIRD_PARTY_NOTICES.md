# Third-party notices

TTYrant includes or links the following software. Each is under its own
license, and all of them are compatible with the GPL-3.0.

| Component | Version | License | Where | License text |
|---|---|---|---|---|
| [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) | 1.99.6, patched | MIT | `Vendor/SwiftTerm`, compiled into the app | [`Vendor/SwiftTerm/LICENSE`](Vendor/SwiftTerm/LICENSE) |
| [Sparkle](https://github.com/sparkle-project/Sparkle) | 2.11.0 | MIT, with notices for its bundled parts | Swift package, embedded as `Sparkle.framework` | [LICENSE at 2.11.0](https://github.com/sparkle-project/Sparkle/blob/2.11.0/LICENSE) |
| [PostgreSQL](https://www.postgresql.org) (libpq) | 18.4 | PostgreSQL License | `Vendor/libpq`, linked statically | [`Vendor/libpq/LICENSE-PostgreSQL.txt`](Vendor/libpq/LICENSE-PostgreSQL.txt) |
| [MariaDB Connector/C](https://mariadb.com/docs/connectors/mariadb-connector-c) | 3.4.12 | LGPL-2.1-or-later, with one file under a 2-clause BSD license | `Vendor/mariadb`, linked statically | [`Vendor/mariadb/LICENSE-MariaDB-Connector-C.txt`](Vendor/mariadb/LICENSE-MariaDB-Connector-C.txt) |
| [OpenSSL](https://www.openssl.org) | 3.6.2 | Apache License 2.0 | `Vendor/openssl`, linked statically, used by libpq and Connector/C | [`Vendor/openssl/LICENSE-OpenSSL.txt`](Vendor/openssl/LICENSE-OpenSSL.txt) |
| [Swift Markdown](https://github.com/swiftlang/swift-markdown) | 0.9.0 | Apache License 2.0, with its NOTICE | Swift package, compiled into the app | [LICENSE.txt](https://github.com/swiftlang/swift-markdown/blob/0.9.0/LICENSE.txt) and [NOTICE.txt](https://github.com/swiftlang/swift-markdown/blob/0.9.0/NOTICE.txt) at 0.9.0 |
| [cmark-gfm](https://github.com/swiftlang/swift-cmark) (swift-cmark) | 0.9.0 | BSD 2-Clause, with MIT parts | Swift package Swift Markdown uses, compiled into the app | [COPYING at 0.9.0](https://github.com/swiftlang/swift-cmark/blob/0.9.0/COPYING) |
| [Iconaut](https://github.com/iconaut-design/icons) | 2.8.0 | MIT | `Sources/TTYrantUI/Resources/Icons`, the app's icons | [`Vendor/iconaut/LICENSE`](Vendor/iconaut/LICENSE) |
| [Simple Icons](https://github.com/simple-icons/simple-icons) | 16.41.0 | CC0 1.0 | `Plugins/jira/mark.svg`, the Jira mark. Jira is a trademark of Atlassian, which has nothing to do with TTYrant | [LICENSE.md at 16.41.0](https://github.com/simple-icons/simple-icons/blob/16.41.0/LICENSE.md) |

How SwiftTerm differs from upstream is described in
[`Vendor/SwiftTerm/VENDORED.md`](Vendor/SwiftTerm/VENDORED.md). OpenSSL and libpq
are built from unmodified source, and MariaDB Connector/C from source changed by
[`Vendor/mariadb/mariadb-connector-c-3.4.12-ttyrant.patch`](Vendor/mariadb/mariadb-connector-c-3.4.12-ttyrant.patch),
which keeps passwords from servers without TLS, by
`Tools/build-openssl.sh`, `Tools/build-libpq.sh` and `Tools/build-mariadb.sh`;
their versions are recorded in [`Vendor/openssl/VERSIONS`](Vendor/openssl/VERSIONS),
[`Vendor/libpq/VERSIONS`](Vendor/libpq/VERSIONS) and
[`Vendor/mariadb/VERSIONS`](Vendor/mariadb/VERSIONS). The icons are unmodified
files of the set, fetched by `Tools/fetch-icons.sh`; their version is recorded in
[`Vendor/iconaut/VERSIONS`](Vendor/iconaut/VERSIONS).

MariaDB Connector/C is under the GNU Lesser General Public License 2.1 or later.
The exact source it is built from is kept at
`Vendor/mariadb/mariadb-connector-c-3.4.12-src.tar.gz`, beside the patch, and every
release offers both for download next to its disk images. TTYrant's own source, which
the library can be relinked with, is this repository.

The app carries these license texts, and its own, in
`Sources/TTYrantUI/Resources/License-*.txt`, and its About panel has one link
that shows them all (`AboutPanel.thirdParty`), with Connector/C's copyright
notice beside the app's own. A test checks that the copies match the files
above.

When this list changes, update this file, the license texts beside the code, the
copies in the app's resources and `AboutPanel.thirdParty`.

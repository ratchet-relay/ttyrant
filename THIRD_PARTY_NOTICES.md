# Third-party notices

TTYrant includes or links the following software. Each is under its own
license, and all of them are compatible with the GPL-3.0.

| Component | Version | License | Where | License text |
|---|---|---|---|---|
| [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) | 1.99.6, patched | MIT | `Vendor/SwiftTerm`, compiled into the app | [`Vendor/SwiftTerm/LICENSE`](Vendor/SwiftTerm/LICENSE) |
| [Sparkle](https://github.com/sparkle-project/Sparkle) | 2.11.0 | MIT, with notices for its bundled parts | Swift package, embedded as `Sparkle.framework` | [LICENSE at 2.11.0](https://github.com/sparkle-project/Sparkle/blob/2.11.0/LICENSE) |
| [PostgreSQL](https://www.postgresql.org) (libpq) | 18.4 | PostgreSQL License | `Vendor/libpq`, linked statically | [`Vendor/libpq/LICENSE-PostgreSQL.txt`](Vendor/libpq/LICENSE-PostgreSQL.txt) |
| [OpenSSL](https://www.openssl.org) | 3.6.2 | Apache License 2.0 | `Vendor/libpq`, linked statically | [`Vendor/libpq/LICENSE-OpenSSL.txt`](Vendor/libpq/LICENSE-OpenSSL.txt) |
| [Swift Markdown](https://github.com/swiftlang/swift-markdown) | 0.9.0 | Apache License 2.0, with its NOTICE | Swift package, compiled into the app | [LICENSE.txt](https://github.com/swiftlang/swift-markdown/blob/0.9.0/LICENSE.txt) and [NOTICE.txt](https://github.com/swiftlang/swift-markdown/blob/0.9.0/NOTICE.txt) at 0.9.0 |
| [cmark-gfm](https://github.com/swiftlang/swift-cmark) (swift-cmark) | 0.9.0 | BSD 2-Clause, with MIT parts | Swift package Swift Markdown uses, compiled into the app | [COPYING at 0.9.0](https://github.com/swiftlang/swift-cmark/blob/0.9.0/COPYING) |

How SwiftTerm differs from upstream is described in
[`Vendor/SwiftTerm/VENDORED.md`](Vendor/SwiftTerm/VENDORED.md). The versions of
libpq and OpenSSL are recorded in [`Vendor/libpq/VERSIONS`](Vendor/libpq/VERSIONS),
and `Tools/build-libpq.sh` builds them from unmodified source.

The app carries these license texts, and its own, in
`Sources/TTYrantUI/Resources/License-*.txt`, and links each one from its About
panel (`AboutPanel.thirdParty`). A test checks that the copies match the files
above.

When this list changes, update this file, the license texts beside the code, the
copies in the app's resources and `AboutPanel.thirdParty`.

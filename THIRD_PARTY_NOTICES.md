# Third-party notices

TTYrant includes or links the following software. Each is under its own
license, and all of them are compatible with the GPL-3.0.

| Component | Version | License | Where | License text |
|---|---|---|---|---|
| [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) | 1.99.6, patched | MIT | `Vendor/SwiftTerm`, compiled into the app | [`Vendor/SwiftTerm/LICENSE`](Vendor/SwiftTerm/LICENSE) |
| [Sparkle](https://github.com/sparkle-project/Sparkle) | 2.11.0 | MIT, with notices for its bundled parts | Swift package, embedded as `Sparkle.framework` | [LICENSE at 2.11.0](https://github.com/sparkle-project/Sparkle/blob/2.11.0/LICENSE) |
| [PostgreSQL](https://www.postgresql.org) (libpq) | 18.4 | PostgreSQL License | `Vendor/libpq`, linked statically | [`Vendor/libpq/LICENSE-PostgreSQL.txt`](Vendor/libpq/LICENSE-PostgreSQL.txt) |
| [OpenSSL](https://www.openssl.org) | 3.6.2 | Apache License 2.0 | `Vendor/libpq`, linked statically | [`Vendor/libpq/LICENSE-OpenSSL.txt`](Vendor/libpq/LICENSE-OpenSSL.txt) |

How SwiftTerm differs from upstream is described in
[`Vendor/SwiftTerm/VENDORED.md`](Vendor/SwiftTerm/VENDORED.md). The versions of
libpq and OpenSSL are recorded in [`Vendor/libpq/VERSIONS`](Vendor/libpq/VERSIONS),
and `Tools/build-libpq.sh` builds them from unmodified source.

When this list changes, update this file and the license texts beside the code.

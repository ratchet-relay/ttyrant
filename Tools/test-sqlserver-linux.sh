#!/bin/bash
# Builds the SQL Server driver on Linux and runs its tests: SQL Server runs in a Linux
# container and not on macOS, and CI's Macs cannot run one. Runs as root in a throwaway
# `swift` container, as in .github/workflows/ci.yml: it installs packages there. Without the
# TTYRANT_TEST_SQLSERVER variables (CONTRIBUTING.md) only the tests with fake servers run.
#
# FreeTDS is built from the source and the patch in Vendor/freetds, but with Ubuntu's OpenSSL.
# The library that ships is the one Tools/build-freetds.sh makes; FreeTDSTests test that one,
# with fake servers, on macOS.
set -euo pipefail

[ "$(uname)" = Linux ] || { echo "this runs in a Linux container, see .github/workflows/ci.yml" >&2; exit 1; }

root=$(cd "$(dirname "$0")/.." && pwd)
vendor="$root/Vendor/freetds"
out="$root/.build/freetds"
archive=$(basename "$vendor"/freetds-*.tar.gz)
name=${archive%.tar.gz}
source="$out/$name"

# The log of a step that says too much, shown only when it fails.
quietly() {
    "$@" >"$out/log" 2>&1 || { cat "$out/log" >&2; exit 1; }
}

rm -rf "$out"
mkdir -p "$out/CFreeTDS"
quietly apt-get update
quietly apt-get install -y cmake libssl-dev patch python3
# Where macOS has the certificates of the public authorities, and the driver looks for them.
[ -e /etc/ssl/cert.pem ] || ln -s certs/ca-certificates.crt /etc/ssl/cert.pem

tar -xzf "$vendor/$archive" -C "$out"
patch -d "$source" -p1 --fuzz=0 --silent <"$vendor/$name-ttyrant.patch"
# The options that change what it does are those of Tools/build-freetds.sh.
quietly cmake -S "$source" -B "$out/cmake" -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_POSITION_INDEPENDENT_CODE=ON -DWITH_OPENSSL=ON \
    -DENABLE_ODBC_MARS=OFF -DENABLE_KRB5=OFF -DENABLE_MSDBLIB=ON
# Without OpenSSL it would build all the same, and never encrypt.
grep -q '^#define HAVE_OPENSSL 1' "$out/cmake/include/config.h" || { echo "FreeTDS did not find OpenSSL" >&2; exit 1; }
quietly cmake --build "$out/cmake" --target db-lib -j "$(nproc)"

cp "$source"/include/{sybdb,sybfront,syberror}.h "$out/cmake/include/tds_sysdep_public.h" \
    "$vendor/freetds.xcframework/macos-arm64_x86_64/Headers/CFreeTDS/CFreeTDS.h" "$out/CFreeTDS"
cat >"$out/CFreeTDS/module.modulemap" <<'MAP'
module CFreeTDS {
    header "CFreeTDS.h"
    export *
}
MAP
libraries=()
for library in dblib/libdb-lib.a tds/libtds.a utils/libtdsutils.a replacements/libreplacements.a; do
    libraries+=(-Xlinker "$out/cmake/src/$library")
done
libraries+=(-Xlinker -lssl -Xlinker -lcrypto)

cd "$root"
swift build --build-tests "${libraries[@]}"
# They take two to four minutes in CI. One that hangs should not take the job's whole time.
timeout 600 swift test --skip-build "${libraries[@]}"

#!/bin/sh
# Builds Vendor/libpq/libpq.xcframework: libpq, the Postgres client library,
# and the OpenSSL it needs, as one static library for both Mac chips. The
# result is committed, so this runs only to move to a newer libpq or OpenSSL:
# change a version and its checksum below, run it, commit what changed.
#
# Static, so the app carries no loose libraries and nobody needs Homebrew.
# No GSSAPI (Kerberos), readline, zlib or ICU: libpq needs none of them here.
#
# usage: Tools/build-libpq.sh [directory holding already downloaded sources]
set -eu

postgres=18.4
postgres_sum=81a81ec695fb0c7901407defaa1d2f7973617154cf27ba74e3a7ab8e64436094
openssl=3.6.2
openssl_sum=aaf51a1fe064384f811daeaeb4ec4dce7340ec8bd893027eee676af31e83a04f
# The app's deployment target, as in Package.swift.
macos=14.0

root=$(cd "$(dirname "$0")/.." && pwd)
out="$root/Vendor/libpq"
work=$(mktemp -d "${TMPDIR:-/tmp}/ttyrant-libpq.XXXXXX")
trap 'rm -rf "$work"' EXIT
jobs=$(sysctl -n hw.ncpu)

# fetch <file> <url> <sha256>: into $work, from the given directory when it is there.
fetch() {
    if [ -n "${downloads:-}" ] && [ -f "$downloads/$1" ]; then
        cp "$downloads/$1" "$work/$1"
    else
        curl --fail --silent --show-error --location --output "$work/$1" "$2"
    fi
    echo "$3  $work/$1" | shasum -a 256 --check --status || {
        echo "$1 does not have the checksum this script expects" >&2
        exit 1
    }
}
downloads=${1:-}
fetch "postgresql-$postgres.tar.bz2" \
    "https://ftp.postgresql.org/pub/source/v$postgres/postgresql-$postgres.tar.bz2" "$postgres_sum"
fetch "openssl-$openssl.tar.gz" \
    "https://github.com/openssl/openssl/releases/download/openssl-$openssl/openssl-$openssl.tar.gz" "$openssl_sum"

for arch in arm64 x86_64; do
    build="$work/$arch"
    mkdir -p "$build"
    echo "== OpenSSL $openssl, $arch"
    tar -xzf "$work/openssl-$openssl.tar.gz" -C "$build"
    (
        cd "$build/openssl-$openssl"
        # /etc/ssl is where macOS keeps cert.pem, which sslrootcert=system reads.
        ./Configure "darwin64-$arch-cc" no-shared no-tests no-apps no-docs no-module no-legacy \
            --prefix="$build/ssl" --openssldir=/etc/ssl "-mmacosx-version-min=$macos" >/dev/null
        make -j"$jobs" build_libs >/dev/null
        make install_dev >/dev/null 2>&1
    )

    echo "== libpq $postgres, $arch"
    tar -xjf "$work/postgresql-$postgres.tar.bz2" -C "$build"
    (
        cd "$build/postgresql-$postgres"
        # An x86_64 build on an Apple silicon Mac runs its checks under Rosetta.
        CC="clang -arch $arch" CFLAGS="-O2 -mmacosx-version-min=$macos" \
            LDFLAGS="-arch $arch -mmacosx-version-min=$macos" \
            ./configure --with-ssl=openssl --with-includes="$build/ssl/include" \
            --with-libraries="$build/ssl/lib" --without-readline --without-zlib --without-icu \
            --prefix="$build/pg" >/dev/null
        make -j"$jobs" -C src/interfaces/libpq libpq.a >/dev/null
        # What libpq leans on, in the form made for client libraries.
        libtool -static -o "$build/libpq.a" \
            src/interfaces/libpq/libpq.a src/common/libpgcommon_shlib.a src/port/libpgport_shlib.a \
            "$build/ssl/lib/libssl.a" "$build/ssl/lib/libcrypto.a" 2>/dev/null
    )
done

headers="$work/headers"
mkdir -p "$headers"
source="$work/arm64/postgresql-$postgres"
cp "$source/src/interfaces/libpq/libpq-fe.h" "$source/src/include/postgres_ext.h" "$headers/"
# Before version 18 postgres_ext.h leaned on one more header.
if [ -f "$source/src/include/pg_config_ext.h" ]; then cp "$source/src/include/pg_config_ext.h" "$headers/"; fi
cat > "$headers/module.modulemap" <<'MAP'
module CLibPQ {
    header "libpq-fe.h"
    export *
}
MAP

mkdir -p "$work/universal"
lipo -create "$work/arm64/libpq.a" "$work/x86_64/libpq.a" -output "$work/universal/libpq.a"

rm -rf "$out/libpq.xcframework"
mkdir -p "$out"
xcodebuild -create-xcframework -library "$work/universal/libpq.a" -headers "$headers" \
    -output "$out/libpq.xcframework" >/dev/null
cp "$source/COPYRIGHT" "$out/LICENSE-PostgreSQL.txt"
cp "$work/arm64/openssl-$openssl/LICENSE.txt" "$out/LICENSE-OpenSSL.txt"
cat > "$out/VERSIONS" <<VERSIONS
Built by Tools/build-libpq.sh. Do not edit by hand.
PostgreSQL (libpq) $postgres
OpenSSL $openssl
macOS $macos and later, arm64 and x86_64
VERSIONS
echo "built $out/libpq.xcframework"

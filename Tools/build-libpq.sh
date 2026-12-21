#!/bin/sh
# Builds Vendor/libpq/libpq.xcframework: libpq, the Postgres client library,
# as one static library for both Mac chips. It links the OpenSSL in
# Vendor/openssl, made by Tools/build-openssl.sh, and does not carry a copy.
# The result is committed, so this runs only to move to a newer libpq or
# OpenSSL: change the version and its checksum below, run it, commit what
# changed.
#
# Static, so the app carries no loose libraries and nobody needs Homebrew.
# No GSSAPI (Kerberos), readline, zlib or ICU: libpq needs none of them here.
#
# usage: Tools/build-libpq.sh [directory holding already downloaded sources]
set -eu
# Archives carry no build times, so the same sources make the same bytes.
export ZERO_AR_DATE=1

postgres=18.4
postgres_sum=81a81ec695fb0c7901407defaa1d2f7973617154cf27ba74e3a7ab8e64436094
# The app's deployment target, as in Package.swift.
macos=14.0

root=$(cd "$(dirname "$0")/.." && pwd)
out="$root/Vendor/libpq"
work=$(mktemp -d "${TMPDIR:-/tmp}/ttyrant-libpq.XXXXXX")
trap 'rm -rf "$work"' EXIT
ssl="$root/Vendor/openssl/openssl.xcframework/macos-arm64_x86_64"
openssl=$(sed -n 's/^OpenSSL //p' "$root/Vendor/openssl/VERSIONS")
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

for arch in arm64 x86_64; do
    build="$work/$arch"
    mkdir -p "$build"
    # configure looks for -lssl and -lcrypto: both name the one archive.
    mkdir -p "$build/ssl/lib"
    lipo -thin "$arch" "$ssl/libopenssl.a" -output "$build/ssl/lib/libssl.a"
    cp "$build/ssl/lib/libssl.a" "$build/ssl/lib/libcrypto.a"

    echo "== libpq $postgres, $arch"
    tar -xjf "$work/postgresql-$postgres.tar.bz2" -C "$build"
    (
        cd "$build/postgresql-$postgres"
        # An x86_64 build on an Apple silicon Mac runs its checks under Rosetta.
        CC="clang -arch $arch" CFLAGS="-O2 -mmacosx-version-min=$macos" \
            LDFLAGS="-arch $arch -mmacosx-version-min=$macos" \
            ./configure --with-ssl=openssl --with-includes="$ssl/Headers" \
            --with-libraries="$build/ssl/lib" --without-readline --without-zlib --without-icu \
            --prefix="$build/pg" >/dev/null
        make -j"$jobs" -C src/interfaces/libpq libpq.a >/dev/null
        # What libpq leans on, in the form made for client libraries.
        libtool -static -o "$build/libpq.a" \
            src/interfaces/libpq/libpq.a src/common/libpgcommon_shlib.a src/port/libpgport_shlib.a 2>/dev/null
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
cat > "$out/VERSIONS" <<VERSIONS
Built by Tools/build-libpq.sh. Do not edit by hand.
PostgreSQL (libpq) $postgres
linked with OpenSSL $openssl from Vendor/openssl
macOS $macos and later, arm64 and x86_64
VERSIONS
echo "built $out/libpq.xcframework"

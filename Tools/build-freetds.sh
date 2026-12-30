#!/bin/sh
# Builds Vendor/freetds/freetds.xcframework: FreeTDS's db-lib, the client
# library for SQL Server, as one static library for both Mac chips. It links
# the OpenSSL in Vendor/openssl, made by Tools/build-openssl.sh, and macOS's
# own iconv. The result is committed, so this runs only to move to a newer
# FreeTDS or OpenSSL: change the version and its checksum below, run it,
# commit what changed, and put the new source archive on the next release
# (see RELEASING.md).
#
# FreeTDS's libraries are LGPL-2.0-or-later. The exact source archive this
# builds from is kept as Vendor/freetds/freetds-<version>.tar.gz, and each
# release offers it next to the disk images, with the changes made to it:
# freetds-<version>-ttyrant.patch, which says what each is for. For a newer
# version, see whether it still needs them, and name the file for that version.
#
# usage: Tools/build-freetds.sh [directory holding already downloaded sources]
set -eu
# Archives carry no build times, so the same sources make the same bytes.
export ZERO_AR_DATE=1

freetds=1.6.7
freetds_sum=bff196766bcc5943722df7b0df0b1652b79285b5bdf586548f3999578dc2afd2
# The day of that release. FreeTDS makes the day of the build part of its
# version, so without this each day's build would have other bytes.
released=2026-12-26
SOURCE_DATE_EPOCH=$(date -j -u -f '%Y-%m-%d %H:%M' "$released 12:00" +%s)
export SOURCE_DATE_EPOCH
# The app's deployment target, as in Package.swift.
macos=15.0

root=$(cd "$(dirname "$0")/.." && pwd)
out="$root/Vendor/freetds"
ssl="$root/Vendor/openssl/openssl.xcframework/macos-arm64_x86_64"
changes="$out/freetds-$freetds-ttyrant.patch"
openssl=$(sed -n 's/^OpenSSL //p' "$root/Vendor/openssl/VERSIONS")
# Without doubled slashes, so the prefix map below matches the paths the
# compiler records.
work=$(mktemp -d "${TMPDIR:-/tmp}/ttyrant-freetds.XXXXXX" | tr -s /)
trap 'rm -rf "$work"' EXIT
# Both chips are built at once, each with half the cores.
jobs=$((($(sysctl -n hw.ncpu) + 1) / 2))
prefix=/nonexistent/ttyrant/freetds

downloads=${1:-}
file="freetds-$freetds.tar.gz"
if [ -n "$downloads" ] && [ -f "$downloads/$file" ]; then
    cp "$downloads/$file" "$work/$file"
else
    curl --fail --silent --show-error --location --output "$work/$file" \
        "https://www.freetds.org/files/stable/$file"
fi
echo "$freetds_sum  $work/$file" | shasum -a 256 --check --status || {
    echo "$file does not have the checksum this script expects" >&2
    exit 1
}

build_for() {
    arch=$1
    build="$work/$arch"
    source="$build/freetds-$freetds"
    mkdir -p "$build/ssl/lib"
    # CMake's FindOpenSSL looks for two libraries: both name the one archive.
    lipo -thin "$arch" "$ssl/libopenssl.a" -output "$build/ssl/lib/libssl.a"
    cp "$build/ssl/lib/libssl.a" "$build/ssl/lib/libcrypto.a"
    ln -s "$ssl/Headers" "$build/ssl/include"

    echo "== FreeTDS $freetds, $arch"
    tar -xzf "$work/$file" -C "$build"
    patch -d "$source" -p1 --fuzz=0 --silent <"$changes" || {
        echo "$changes does not apply" >&2
        exit 1
    }
    # MARS off: with it on, a cancel in the middle of a result hangs until the
    # timeout and loses the connection. No Kerberos, as for libpq. MSDBLIB
    # gives dates and errors the shape Microsoft's own db-lib has.
    # The install prefix, where freetds.conf would be, points nowhere.
    cmake -S "$source" -B "$build/cmake" \
        -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES="$arch" \
        -DCMAKE_C_FLAGS="-ffile-prefix-map=$build/=" \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="$macos" -DCMAKE_INSTALL_PREFIX="$prefix" \
        -DWITH_OPENSSL=ON -DOPENSSL_ROOT_DIR="$build/ssl" -DOPENSSL_USE_STATIC_LIBS=ON \
        -DENABLE_ODBC_MARS=OFF -DENABLE_KRB5=OFF -DENABLE_MSDBLIB=ON \
        >"$build/cmake.log" 2>&1 || { cat "$build/cmake.log" >&2; exit 1; }
    # Without OpenSSL it would build all the same, and never encrypt.
    grep -q '^#define HAVE_OPENSSL 1' "$build/cmake/include/config.h" || {
        echo "FreeTDS did not find the OpenSSL in Vendor/openssl" >&2
        exit 1
    }
    cmake --build "$build/cmake" --target db-lib -j "$jobs" >"$build/make.log" 2>&1 || {
        cat "$build/make.log" >&2
        exit 1
    }
    (cd "$build/cmake/src" && libtool -static -no_warning_for_no_symbols -o "$build/libfreetds.a" \
        dblib/libdb-lib.a tds/libtds.a utils/libtdsutils.a replacements/libreplacements.a)

    # The patch takes out every environment variable, configuration file and
    # log. A newer version may have a new one: fopen is left to bulk copy and
    # dbrecftos, which the driver does not use.
    nm -A -u "$build/libfreetds.a" 2>/dev/null >"$build/undefined"
    if grep -E '[ _]getenv$' "$build/undefined" >&2 ||
        grep -E ' _(fopen|open)(\$.*)?$' "$build/undefined" | grep -v -E ':(bcp|dblib)\.c\.o:' >&2; then
        echo "FreeTDS reads the environment or a file, see above: $changes should stop that" >&2
        exit 1
    fi

    mkdir -p "$build/headers"
    cp "$source/include/sybdb.h" "$source/include/sybfront.h" "$source/include/syberror.h" \
        "$build/cmake/include/tds_sysdep_public.h" "$build/headers"
}
build_for arm64 &
arm64=$!
build_for x86_64 &
x86_64=$!
wait "$arm64" || failed=1
wait "$x86_64" || failed=1
[ -z "${failed:-}" ] || exit 1

# One set of headers serves both chips only while they match.
diff -r "$work/arm64/headers" "$work/x86_64/headers" >&2 || {
    echo "FreeTDS's headers differ between arm64 and x86_64" >&2
    exit 1
}
# The headers and their module map sit in a folder of their own, so they
# do not land on libpq's module map in the build's shared include folder.
headers="$work/headers"
mkdir -p "$headers"
cp -R "$work/arm64/headers" "$headers/CFreeTDS"
cat > "$headers/CFreeTDS/CFreeTDS.h" <<'HEADER'
/* The library is built this way, and the headers have to be read this way. */
#define MSDBLIB 1
#include "sybfront.h"
#include "sybdb.h"
#include "syberror.h"
HEADER
cat > "$headers/CFreeTDS/module.modulemap" <<'MAP'
module CFreeTDS {
    header "CFreeTDS.h"
    link "iconv"
    export *
}
MAP

mkdir -p "$work/universal"
lipo -create "$work/arm64/libfreetds.a" "$work/x86_64/libfreetds.a" -output "$work/universal/libfreetds.a"

rm -rf "$out/freetds.xcframework" "$out"/freetds-*.tar.gz
xcodebuild -create-xcframework -library "$work/universal/libfreetds.a" -headers "$headers" \
    -output "$out/freetds.xcframework" >/dev/null
cp "$work/$file" "$out/$file"
# The copyright lines of the source this builds from, which the LGPL asks
# the app to show with its own; then the LGPL; then the notice of the part
# under other terms that is built in: bjoern-utf8.c (MIT).
source="$work/arm64/freetds-$freetds"
{
    printf 'FreeTDS %s\n\n' "$freetds"
    printf 'Copyright notices in its source (include, src/dblib, src/tds, src/utils and\n'
    printf 'src/replacements):\n\n'
    (cd "$source" && grep -hoiE 'copyright \(c\)[^*|]*' include/*.h include/freetds/*.h include/freetds/*/*.h \
        src/dblib/*.[ch] src/tds/*.[ch] src/utils/*.[ch] src/replacements/*.[ch]) |
        sed -E 's/[[:space:],;]+$//; s/[[:space:]]+/ /g' | sort -u | sed 's/^/  /'
    printf '\nIts libraries are free software under the GNU Library General Public License,\n'
    printf 'version 2 or (at your option) any later version, which follows.\n\n'
    printf -- '----------------------------------------------------------------------\n\n'
    cat "$source/COPYING_LIB.txt"
    printf '\n\n----------------------------------------------------------------------\n'
    printf 'src/utils/bjoern-utf8.c is under these terms:\n\n'
    sed -n '1,/\*\//p' "$source/src/utils/bjoern-utf8.c"
} > "$out/LICENSE-FreeTDS.txt"
cat > "$out/VERSIONS" <<VERSIONS
Built by Tools/build-freetds.sh. Do not edit by hand.
FreeTDS $freetds, changed by freetds-$freetds-ttyrant.patch
linked with OpenSSL $openssl from Vendor/openssl and the system iconv
macOS $macos and later, arm64 and x86_64
VERSIONS
echo "built $out/freetds.xcframework"

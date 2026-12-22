#!/bin/sh
# Builds Vendor/mariadb/mariadb.xcframework: MariaDB Connector/C, the client
# library the MySQL driver uses, as one static library for both Mac chips.
# It links the OpenSSL in Vendor/openssl, made by Tools/build-openssl.sh, and
# macOS's own zlib. The result is committed, so this runs only to move to a
# newer Connector/C or OpenSSL: change the version and its checksum below,
# run it, commit what changed, and put the new source archive on the next
# release (see RELEASING.md).
#
# Connector/C is LGPL-2.1-or-later. The exact source archive this builds
# from is kept as Vendor/mariadb/mariadb-connector-c-<version>-src.tar.gz,
# and each release offers it next to the disk images, with the changes made
# to it: mariadb-connector-c-<version>-ttyrant.patch, which says what each is
# for. For a newer version, see whether it still needs them, and name the file
# for that version.
#
# usage: Tools/build-mariadb.sh [directory holding already downloaded sources]
set -eu
# Archives carry no build times, so the same sources make the same bytes.
export ZERO_AR_DATE=1

connector=3.4.12
connector_sum=212f15c99175e4b167c765576bec69f893809099957f78fca29b4f1b921c09d7
# The app's deployment target, as in Package.swift.
macos=14.0

root=$(cd "$(dirname "$0")/.." && pwd)
out="$root/Vendor/mariadb"
ssl="$root/Vendor/openssl/openssl.xcframework/macos-arm64_x86_64"
changes="$out/mariadb-connector-c-$connector-ttyrant.patch"
openssl=$(sed -n 's/^OpenSSL //p' "$root/Vendor/openssl/VERSIONS")
# Without doubled slashes, so the prefix map below matches the paths the
# compiler records.
work=$(mktemp -d "${TMPDIR:-/tmp}/ttyrant-mariadb.XXXXXX" | tr -s /)
trap 'rm -rf "$work"' EXIT
jobs=$(sysctl -n hw.ncpu)
prefix=/nonexistent/ttyrant/mariadb

downloads=${1:-}
file="mariadb-connector-c-$connector-src.tar.gz"
if [ -n "$downloads" ] && [ -f "$downloads/$file" ]; then
    cp "$downloads/$file" "$work/$file"
else
    curl --fail --silent --show-error --location --output "$work/$file" \
        "https://archive.mariadb.org/connector-c-$connector/$file"
fi
echo "$connector_sum  $work/$file" | shasum -a 256 --check --status || {
    echo "$file does not have the checksum this script expects" >&2
    exit 1
}

for arch in arm64 x86_64; do
    build="$work/$arch"
    mkdir -p "$build/ssl/lib"
    # CMake's FindOpenSSL looks for two libraries: both name the one archive.
    lipo -thin "$arch" "$ssl/libopenssl.a" -output "$build/ssl/lib/libssl.a"
    cp "$build/ssl/lib/libssl.a" "$build/ssl/lib/libcrypto.a"
    ln -s "$ssl/Headers" "$build/ssl/include"

    echo "== MariaDB Connector/C $connector, $arch"
    tar -xzf "$work/$file" -C "$build"
    patch -d "$build/mariadb-connector-c-$connector-src" -p1 --fuzz=0 --silent <"$changes" || {
        echo "$changes does not apply" >&2
        exit 1
    }
    # Plugins are built in (STATIC) or left out (OFF), never loaded from
    # disk: caching_sha2_password and sha256_password for MySQL 8 and later,
    # client_ed25519 and parsec for MariaDB. Out: dialog (PAM prompts),
    # mysql_clear_password (sends the password as typed), GSSAPI (no
    # Kerberos, as for libpq), zstd (Homebrew's would leak in), remote_io.
    # The install prefix is also the folder plugins would be loaded from
    # (MARIADB_PLUGINDIR): it points nowhere, and the install goes under
    # DESTDIR. The driver names a plugin folder of its own as well.
    cmake -S "$build/mariadb-connector-c-$connector-src" -B "$build/cmake" \
        -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES="$arch" \
        -DCMAKE_C_FLAGS="-ffile-prefix-map=$build/=" \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="$macos" -DCMAKE_INSTALL_PREFIX="$prefix" \
        -DWITH_SSL=OPENSSL -DOPENSSL_ROOT_DIR="$build/ssl" -DOPENSSL_USE_STATIC_LIBS=ON \
        -DWITH_EXTERNAL_ZLIB=ON -DWITH_UNIT_TESTS=OFF -DWITH_CURL=OFF -DWITH_MYSQLCOMPAT=OFF \
        -DCLIENT_PLUGIN_CACHING_SHA2_PASSWORD=STATIC -DCLIENT_PLUGIN_SHA256_PASSWORD=STATIC \
        -DCLIENT_PLUGIN_CLIENT_ED25519=STATIC -DCLIENT_PLUGIN_PARSEC=STATIC \
        -DCLIENT_PLUGIN_DIALOG=OFF -DCLIENT_PLUGIN_MYSQL_CLEAR_PASSWORD=OFF \
        -DCLIENT_PLUGIN_AUTH_GSSAPI_CLIENT=OFF -DCLIENT_PLUGIN_ZSTD=OFF -DCLIENT_PLUGIN_REMOTE_IO=OFF \
        >"$build/cmake.log" 2>&1 || { cat "$build/cmake.log" >&2; exit 1; }
    grep -q 'SSL support: OPENSSL' "$build/cmake.log" || {
        echo "Connector/C did not find the OpenSSL in Vendor/openssl" >&2
        exit 1
    }
    cmake --build "$build/cmake" -j "$jobs" >/dev/null
    cp "$build/cmake/libmariadb/libmariadbclient.a" "$build/libmariadb.a"
done

# One set of headers serves both chips only while they match.
for arch in arm64 x86_64; do
    DESTDIR="$work/$arch/install" cmake --install "$work/$arch/cmake" >/dev/null
done
diff -r "$work/arm64/install$prefix/include" "$work/x86_64/install$prefix/include" >&2 || {
    echo "Connector/C's headers differ between arm64 and x86_64" >&2
    exit 1
}
# The headers and their module map sit in a folder of their own, so they
# do not land on libpq's module map in the build's shared include folder.
headers="$work/headers"
mkdir -p "$headers"
cp -R "$work/arm64/install$prefix/include/mariadb" "$headers/CMariaDB"
cat > "$headers/CMariaDB/module.modulemap" <<'MAP'
module CMariaDB {
    header "mysql.h"
    link "z"
    export *
}
MAP

mkdir -p "$work/universal"
lipo -create "$work/arm64/libmariadb.a" "$work/x86_64/libmariadb.a" -output "$work/universal/libmariadb.a"

rm -rf "$out/mariadb.xcframework" "$out"/mariadb-connector-c-*-src.tar.gz
mkdir -p "$out"
xcodebuild -create-xcframework -library "$work/universal/libmariadb.a" -headers "$headers" \
    -output "$out/mariadb.xcframework" >/dev/null
cp "$work/$file" "$out/$file"
# The copyright lines of the source this builds from, which the LGPL asks
# the app to show with its own; then the LGPL; then the notices of the
# parts under other terms that are built in: mariadb_dyncol.c (2-clause
# BSD), and a word on the ed25519 code.
source="$work/arm64/mariadb-connector-c-$connector-src"
{
    printf 'MariaDB Connector/C %s\n\n' "$connector"
    printf 'Copyright notices in its source (libmariadb, include and the plugins):\n\n'
    (cd "$source" && grep -rhoiE 'copyright \(c\)[^*|]*' libmariadb include plugins) |
        sed -E 's/[[:space:],;]+$//' | sort -u | sed 's/^/  /'
    printf '\nIt is free software under the GNU Lesser General Public License, version\n'
    printf '2.1 or (at your option) any later version, which follows.\n\n'
    printf -- '----------------------------------------------------------------------\n\n'
    cat "$source/COPYING.LIB"
    printf '\n\n----------------------------------------------------------------------\n'
    printf 'libmariadb/mariadb_dyncol.c is under these terms:\n\n'
    sed -n '1,/\*\//p' "$source/libmariadb/mariadb_dyncol.c"
    printf '\n----------------------------------------------------------------------\n'
    printf 'plugins/auth/ref10, the ed25519 reference code (ref10) the client_ed25519 and parsec\n'
    printf 'sign-ins use, carries no copyright or license notice of its own in this source.\n'
} > "$out/LICENSE-MariaDB-Connector-C.txt"
cat > "$out/VERSIONS" <<VERSIONS
Built by Tools/build-mariadb.sh. Do not edit by hand.
MariaDB Connector/C $connector, changed by mariadb-connector-c-$connector-ttyrant.patch
linked with OpenSSL $openssl from Vendor/openssl and the system zlib
macOS $macos and later, arm64 and x86_64
VERSIONS
echo "built $out/mariadb.xcframework"

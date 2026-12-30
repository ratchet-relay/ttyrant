#!/bin/sh
# Builds Vendor/openssl/openssl.xcframework: OpenSSL's libssl and libcrypto
# as one static library for both Mac chips. libpq, MariaDB Connector/C
# and FreeTDS all link this one copy: two clients each carrying its own OpenSSL
# would put every OpenSSL symbol in the app twice. The result is committed, so
# this runs only to move to a newer OpenSSL: change the version and its
# checksum below, run it, then run Tools/build-libpq.sh,
# Tools/build-mariadb.sh and Tools/build-freetds.sh, and commit what changed.
#
# usage: Tools/build-openssl.sh [directory holding already downloaded sources]
set -eu
# Archives carry no build times, so the same sources make the same bytes.
export ZERO_AR_DATE=1

# The long-term line, with security fixes until 2030-04-08. The lines between
# two of those get them for about a year.
openssl=3.5.10
openssl_sum=809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03
# The app's deployment target, as in Package.swift.
macos=15.0

root=$(cd "$(dirname "$0")/.." && pwd)
out="$root/Vendor/openssl"
work=$(mktemp -d "${TMPDIR:-/tmp}/ttyrant-openssl.XXXXXX")
trap 'rm -rf "$work"' EXIT
jobs=$(sysctl -n hw.ncpu)

downloads=${1:-}
file="openssl-$openssl.tar.gz"
if [ -n "$downloads" ] && [ -f "$downloads/$file" ]; then
    cp "$downloads/$file" "$work/$file"
else
    curl --fail --silent --show-error --location --output "$work/$file" \
        "https://github.com/openssl/openssl/releases/download/openssl-$openssl/$file"
fi
echo "$openssl_sum  $work/$file" | shasum -a 256 --check --status || {
    echo "$file does not have the checksum this script expects" >&2
    exit 1
}

for arch in arm64 x86_64; do
    build="$work/$arch"
    mkdir -p "$build"
    echo "== OpenSSL $openssl, $arch"
    tar -xzf "$work/$file" -C "$build"
    (
        cd "$build/openssl-$openssl"
        # /etc/ssl is where macOS keeps cert.pem, which sslrootcert=system reads.
        # no-atexit: OpenSSL would free its state as the process exits, while
        # other threads still use it or end, and that crashes. The system takes
        # the memory back anyway.
        ./Configure "darwin64-$arch-cc" no-shared no-tests no-apps no-docs no-module no-legacy no-atexit \
            --prefix="$build/ssl" --openssldir=/etc/ssl "-mmacosx-version-min=$macos" >/dev/null
        make -j"$jobs" build_libs >/dev/null
        make install_dev >/dev/null 2>&1
    )
    libtool -static -o "$build/libopenssl.a" "$build/ssl/lib/libssl.a" "$build/ssl/lib/libcrypto.a"
done

# One set of headers serves both chips only while they match.
diff -r "$work/arm64/ssl/include" "$work/x86_64/ssl/include" >/dev/null || {
    echo "OpenSSL's headers differ between arm64 and x86_64" >&2
    exit 1
}
headers="$work/headers"
# No module map: nothing imports OpenSSL from Swift, and one at the top of
# the headers would land on libpq's in the build's shared include folder.
cp -R "$work/arm64/ssl/include" "$headers"

mkdir -p "$work/universal"
lipo -create "$work/arm64/libopenssl.a" "$work/x86_64/libopenssl.a" -output "$work/universal/libopenssl.a"

rm -rf "$out/openssl.xcframework"
mkdir -p "$out"
xcodebuild -create-xcframework -library "$work/universal/libopenssl.a" -headers "$headers" \
    -output "$out/openssl.xcframework" >/dev/null
cp "$work/arm64/openssl-$openssl/LICENSE.txt" "$out/LICENSE-OpenSSL.txt"
cat > "$out/VERSIONS" <<VERSIONS
Built by Tools/build-openssl.sh. Do not edit by hand.
OpenSSL $openssl
macOS $macos and later, arm64 and x86_64
VERSIONS
echo "built $out/openssl.xcframework"

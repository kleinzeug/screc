#!/bin/bash
#
# Writes Packages/ScrecRTC/Vendor from the official upstream repositories.
#
#   tools/vendor-rtc.sh            # refresh the package in this checkout
#   tools/vendor-rtc.sh <dir>      # write a complete copy of the package there
#
# Every component is fetched by commit id, so the result does not depend on
# tags or branches. Upstream files are copied unmodified, with one exception:
# MBEDTLS_SSL_DTLS_SRTP is switched on in mbedtls_config.h. The module maps and
# libSRTP's config.h, which upstream generates with configure, are written here.
#
# To check that the committed sources are what upstream published (Xcode leaves an
# empty .swiftpm folder behind):
#   tools/vendor-rtc.sh /some/empty/dir && diff -r -x .swiftpm Packages/ScrecRTC /some/empty/dir
#
set -euo pipefail

PACKAGE="$(cd "$(dirname "$0")/.." && pwd)/Packages/ScrecRTC"
DEST="${1:-$PACKAGE}"
mkdir -p "$DEST"
DEST="$(cd "$DEST" && pwd)"

fail() { printf 'error: %s\n' "$1" >&2; exit 1; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/screc-vendor.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# name | version | commit | repository
COMPONENTS="\
libdatachannel|v0.25.0|af4d275e6a61ba3da7ed83dec8d2edb63f51a2bc|https://github.com/paullouisageneau/libdatachannel.git
libjuice|submodule of libdatachannel|9924b454794e00237192c799b7d07d9c7b00af2e|https://github.com/paullouisageneau/libjuice.git
libsrtp|submodule of libdatachannel|d33b8ffb1491a0b4b58a206889f09800cf7310ab|https://github.com/cisco/libsrtp.git
usrsctp|submodule of libdatachannel|6a768c4618ca2442cfda21064075f84ff94c1863|https://github.com/paullouisageneau/usrsctp.git
plog|submodule of libdatachannel|94899e0b926ac1b0f4750bfbd495167b4a6ae9ef|https://github.com/SergiusTheBest/plog.git
mbedtls|v3.6.8|82e69999f91126589a28b70dd75b69fbcabe2711|https://github.com/Mbed-TLS/mbedtls.git
secp256k1|v0.7.1|1a53f4961f337b4d166c25fce72ef0dc88806618|https://github.com/bitcoin-core/secp256k1.git"

while IFS='|' read -r name version commit url; do
  echo "fetching $name $commit"
  git init -q "$WORK/$name"
  git -C "$WORK/$name" fetch -q --depth 1 "$url" "$commit"
  git -C "$WORK/$name" -c advice.detachedHead=false -c core.autocrlf=false checkout -q FETCH_HEAD
  [[ "$(git -C "$WORK/$name" rev-parse HEAD)" == "$commit" ]] || fail "$name: wrong commit"
done <<< "$COMPONENTS"

# The submodule commits above have to be the ones libdatachannel asks for.
for name in libjuice libsrtp usrsctp plog; do
  wanted="$(git -C "$WORK/libdatachannel" rev-parse "HEAD:deps/$name")"
  grep -q "^$name|.*|$wanted|" <<< "$COMPONENTS" || fail "$name: libdatachannel wants $wanted"
done

# Only our own files survive outside Vendor, and Vendor is rebuilt from nothing.
if [[ "$DEST" != "$PACKAGE" ]]; then
  cp "$PACKAGE/Package.swift" "$DEST/"
  rm -rf "$DEST/Sources"
  cp -R "$PACKAGE/Sources" "$DEST/Sources"
fi
V="$DEST/Vendor"
rm -rf "$V"
mkdir -p "$V"

# copy <component> <directory>...: C and C++ files only, keeping the layout
copy() {
  local name="$1" dir; shift
  for dir in "$@"; do
    mkdir -p "$V/$name/$dir"
    rsync -a --prune-empty-dirs --include='*/' --include='*.c' --include='*.h' \
      --include='*.cpp' --include='*.hpp' --exclude='*' \
      "$WORK/$name/$dir/" "$V/$name/$dir/"
  done
}

copy mbedtls include library 3rdparty/everest 3rdparty/p256-m
rm -rf "$V/mbedtls/3rdparty/everest/library/"{legacy,kremlib,Hacl_Curve25519.c}
copy libsrtp include srtp crypto
rm -rf "$V/libsrtp/crypto/test"
copy usrsctp usrsctplib
copy libjuice include src
copy libdatachannel include src
copy plog include
copy secp256k1 include src
rm -rf "$V/secp256k1/src/"{wycheproof,asm}
rm -f "$V/secp256k1/src/"{bench*,tests*,ctime_tests,unit_test,precompute_ecmult*,testrand*,testutil}.[ch]

cp "$WORK/mbedtls/LICENSE" "$V/mbedtls/"
cp "$WORK/libsrtp/LICENSE" "$V/libsrtp/"
cp "$WORK/usrsctp/LICENSE.md" "$V/usrsctp/LICENSE"
cp "$WORK/libjuice/LICENSE" "$V/libjuice/"
cp "$WORK/libdatachannel/LICENSE" "$V/libdatachannel/"
cp "$WORK/plog/LICENSE" "$V/plog/"
cp "$WORK/secp256k1/COPYING" "$V/secp256k1/LICENSE"

# WebRTC negotiates its media keys inside DTLS.
CONFIG="$V/mbedtls/include/mbedtls/mbedtls_config.h"
sed -i '' 's|^//#define MBEDTLS_SSL_DTLS_SRTP$|#define MBEDTLS_SSL_DTLS_SRTP|' "$CONFIG"
grep -q '^#define MBEDTLS_SSL_DTLS_SRTP$' "$CONFIG" || fail "MBEDTLS_SSL_DTLS_SRTP was not switched on"
[[ "$(diff "$WORK/mbedtls/include/mbedtls/mbedtls_config.h" "$CONFIG" | grep -c '^>')" == 1 ]] \
  || fail "mbedtls_config.h differs in more than one line"

cat > "$V/libsrtp/crypto/include/config.h" <<'C'
/* Written by tools/vendor-rtc.sh; upstream generates this file with configure. */
#define PACKAGE_VERSION "2"
#define PACKAGE_STRING "libsrtp2"
#define MBEDTLS 1
#define GCM 1
#define CPU_CISC 1
#define HAVE_ARPA_INET_H 1
#define HAVE_INTTYPES_H 1
#define HAVE_MACHINE_TYPES_H 1
#define HAVE_NETINET_IN_H 1
#define HAVE_STDINT_H 1
#define HAVE_STDLIB_H 1
#define HAVE_SYS_SOCKET_H 1
#define HAVE_SYS_TYPES_H 1
#define HAVE_UNISTD_H 1
#define HAVE_INET_ATON 1
#define HAVE_INET_PTON 1
#define HAVE_SIGACTION 1
#define HAVE_USLEEP 1
#define HAVE_UINT8_T 1
#define HAVE_UINT16_T 1
#define HAVE_UINT32_T 1
#define HAVE_UINT64_T 1
#define HAVE_INT32_T 1
#define SIZEOF_UNSIGNED_LONG 8
#define SIZEOF_UNSIGNED_LONG_LONG 8
#define HAVE_INLINE 1
C

# One header per module: umbrella modules trip over the many private headers.
modulemap() { mkdir -p "$V/$2"; printf 'module %s { header "%s" export * }\n' "$1" "$3" > "$V/$2/module.modulemap"; }
modulemap CMbedTLS mbedtls/include mbedtls/version.h
modulemap CSRTP libsrtp/include srtp.h
mkdir -p "$V/usrsctp/include"
mv "$V/usrsctp/usrsctplib/usrsctp.h" "$V/usrsctp/include/"
modulemap CUSRSCTP usrsctp/include usrsctp.h
modulemap CJuice libjuice/include juice/juice.h
modulemap CDataChannel libdatachannel/include rtc/rtc.h
modulemap CSecp secp256k1/include secp256k1.h

{
  echo "# Written by tools/vendor-rtc.sh: component | version | commit | repository"
  echo "$COMPONENTS"
} > "$V/VERSIONS"

find "$V" -type f -exec chmod 644 {} +
echo "wrote $V"

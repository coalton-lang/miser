#!/bin/sh
# build-libffi.sh -- Build a pinned static libffi.a for portable VM binaries.
#
#   sh tools/build-libffi.sh [PREFIX]
#
# Installs include/ffi.h and lib/libffi.a under PREFIX (default: build/libffi).
# Skips building if both already exist.

set -eu

VERSION="3.4.8"
SHA256="bc9842a18898bfacb0ed1252c4febcc7e78fa139fd27fdc7a3e30d9d9356119b"
URL="https://github.com/libffi/libffi/releases/download/v${VERSION}/libffi-${VERSION}.tar.gz"

prefix_arg="${1:-build/libffi}"
mkdir -p "$prefix_arg"
prefix=$(cd "$prefix_arg" && pwd)

if [ -f "$prefix/include/ffi.h" ] && [ -f "$prefix/lib/libffi.a" ]; then
    exit 0
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/miser-libffi.XXXXXX")
trap 'rm -rf "$work"' EXIT

tarball="$work/libffi-${VERSION}.tar.gz"
curl -fsSL --retry 3 -o "$tarball" "$URL"

if command -v sha256sum >/dev/null 2>&1; then
    printf '%s  %s\n' "$SHA256" "$tarball" | sha256sum -c -
else
    printf '%s  %s\n' "$SHA256" "$tarball" | shasum -a 256 -c -
fi

tar -xzf "$tarball" -C "$work"
cd "$work/libffi-${VERSION}"

./configure \
    --prefix="$prefix" \
    --disable-shared \
    --enable-static \
    --disable-docs \
    --disable-multi-os-directory \
    --enable-portable-binary \
    --with-pic

jobs=$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 2)
make -j"$jobs"
make install

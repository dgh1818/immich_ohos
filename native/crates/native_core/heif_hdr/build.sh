#!/bin/sh
set -eu

prefix=$1
script_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
export CMAKE_BUILD_PARALLEL_LEVEL=2

archive="$scratch/libultrahdr.tar.gz"
wget --no-hsts --timeout=30 --tries=2 -q -O "$archive" \
  https://codeload.github.com/google/libultrahdr/tar.gz/refs/tags/v2.0.2
printf '%s  %s\n' aa8d193bb887c348c419780511dd03b374f4e07af8812b6d3f80c8537cf1ef2c "$archive" | sha256sum -c -
mkdir "$scratch/src"
tar -xzf "$archive" -C "$scratch/src" --strip-components=1
cp "$script_dir/libheif.patch" "$scratch/src/cmake/patches/immich-libheif.patch"
cp "$script_dir/icc.h" "$scratch/src/lib/src/immich-icc.h"
git -C "$scratch/src" apply "$script_dir/libultrahdr.patch"

cmake -S "$scratch/src" -B "$scratch/build" -G Ninja \
  -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=ON \
  -DUHDR_BUILD_DEPS=ON -DUHDR_ENABLE_HEIF=ON -DUHDR_BUILD_EXAMPLES=OFF
cmake --build "$scratch/build" --parallel 2 --target uhdr-static

mkdir -p "$prefix/lib"
${CXX:-c++} -std=c++17 -O2 -shared -fPIC -fvisibility=hidden \
  -I "$scratch/src" "$script_dir/decode.cc" \
  "$scratch/build/libuhdr.a" \
  "$scratch/build/libheif/src/libheif-build/libheif/libheif.a" \
  "$scratch/build/turbojpeg/src/turbojpeg-build/libjpeg.a" \
  -Wl,--exclude-libs,ALL -Wl,-z,defs -Wl,-soname,libimmich_heif_hdr.so \
  -lde265 -laom -llcms2 -ldl -pthread -o "$prefix/lib/libimmich_heif_hdr.so"

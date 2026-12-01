#!/bin/sh
set -eu

export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
project_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
version=1.6.1
checksum=6ffcb593207be92584df15b32466ed64bbec99109f007c82205f0194572411a1
cache="$project_dir/.build/opus"
archive="$cache/opus-$version.tar.gz"
source_dir="$cache/opus-$version"
library="$cache/lib/libopus.a"
if [ -f "$library" ] && [ -f "$cache/include/opus.h" ] && [ -f "$cache/version-$version" ]; then
    exit 0
fi
mkdir -p "$cache/lib" "$cache/include"
if [ ! -f "$archive" ]; then
    curl --fail --location --silent --show-error --retry 2 \
        "https://downloads.xiph.org/releases/opus/opus-$version.tar.gz" -o "$archive.download"
    mv "$archive.download" "$archive"
fi
if ! printf '%s  %s\n' "$checksum" "$archive" | shasum -a 256 -c -; then
    rm -f "$archive"
    exit 1
fi
tar -xzf "$archive" -C "$cache"
sdk=$(xcrun --sdk macosx --show-sdk-path)
for arch in arm64 x86_64; do
    cmake -S "$source_dir" -B "$cache/$arch" \
        -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES="$arch" \
        -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 -DCMAKE_OSX_SYSROOT="$sdk" \
        -DOPUS_BUILD_SHARED_LIBRARY=OFF -DOPUS_BUILD_TESTING=OFF \
        -DOPUS_BUILD_PROGRAMS=OFF -DOPUS_X86_MAY_HAVE_AVX2=OFF \
        -DOPUS_DNN_FLOAT_DEBUG=OFF -DOPUS_DRED=OFF -DOPUS_OSCE=OFF \
        -DOPUS_DISABLE_INTRINSICS=ON
    cmake --build "$cache/$arch" --parallel 6
done
xcrun lipo -create "$cache/arm64/libopus.a" "$cache/x86_64/libopus.a" -output "$library"
cp "$source_dir"/include/*.h "$cache/include/"
cp "$source_dir/COPYING" "$cache/COPYING"
touch "$cache/version-$version"

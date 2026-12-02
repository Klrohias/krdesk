#!/bin/sh
set -eu

export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
project_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
version=1.6.1
checksum=6ffcb593207be92584df15b32466ed64bbec99109f007c82205f0194572411a1
cache="$project_dir/.build/opus"
archive="$cache/opus-$version.tar.gz"
case "${1:-macosx}" in
    macosx) sdk_name=macosx; system=Darwin; minimum=14.0; architectures="arm64;x86_64" ;;
    iphoneos) sdk_name=iphoneos; system=iOS; minimum=17.0; architectures=arm64; cache="$cache/iphoneos" ;;
    iphonesimulator) sdk_name=iphonesimulator; system=iOS; minimum=17.0; architectures="arm64;x86_64"; cache="$cache/iphonesimulator" ;;
    *) printf 'Unsupported Opus SDK: %s\n' "$1" >&2; exit 2 ;;
esac
source_dir="$cache/opus-$version"
library="$cache/lib/libopus.a"
if [ -f "$library" ] && [ -f "$cache/include/opus.h" ] && [ -f "$cache/version-$version" ]; then
    exit 0
fi
mkdir -p "$cache/lib" "$cache/include"
if [ ! -f "$archive" ]; then
    download=$(mktemp "$archive.XXXXXX")
    trap 'rm -f "$download"' EXIT HUP INT TERM
    curl --fail --location --silent --show-error --retry 2 \
        "https://downloads.xiph.org/releases/opus/opus-$version.tar.gz" -o "$download"
    printf '%s  %s\n' "$checksum" "$download" | shasum -a 256 -c -
    mv "$download" "$archive"
fi
printf '%s  %s\n' "$checksum" "$archive" | shasum -a 256 -c -
tar -xzf "$archive" -C "$cache"
sdk=$(xcrun --sdk "$sdk_name" --show-sdk-path)
cmake -S "$source_dir" -B "$cache/cmake" \
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_SYSTEM_NAME="$system" \
    -DCMAKE_OSX_ARCHITECTURES="$architectures" -DCMAKE_OSX_DEPLOYMENT_TARGET="$minimum" \
    -DCMAKE_OSX_SYSROOT="$sdk" -DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY \
    -DOPUS_BUILD_SHARED_LIBRARY=OFF -DOPUS_BUILD_TESTING=OFF \
    -DOPUS_BUILD_PROGRAMS=OFF -DOPUS_X86_MAY_HAVE_AVX2=OFF \
    -DOPUS_DNN_FLOAT_DEBUG=OFF -DOPUS_DRED=OFF -DOPUS_OSCE=OFF \
    -DOPUS_DISABLE_INTRINSICS=ON
cmake --build "$cache/cmake" --parallel 6
cp "$cache/cmake/libopus.a" "$library"
cp "$source_dir"/include/*.h "$cache/include/"
cp "$source_dir/COPYING" "$cache/COPYING"
touch "$cache/version-$version"

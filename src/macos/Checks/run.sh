#!/bin/sh
set -eu

usage() {
    printf 'Usage: %s media | transport [--load]\n' "$0" >&2
    exit 2
}

check=${1:-}
case "$check" in
    media) [ "$#" -eq 1 ] || usage ;;
    transport)
        if [ "$#" -ne 1 ]; then
            [ "$#" -eq 2 ] && [ "$2" = --load ] || usage
        fi
        ;;
    *) usage ;;
esac
shift

project_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
output="$project_dir/.build/checks/$check"
mkdir -p "$output"
target="$(uname -m)-apple-macosx14.0"
cache="$output/modules"
app="$project_dir/KRDesk"
core="$output/libKRDeskCore.a"
xcrun swiftc -swift-version 6 -target "$target" -module-cache-path "$cache" \
    -emit-library -static -emit-module -module-name KRDeskCore "$project_dir"/KRDeskCore/*.swift -o "$core"

compile_probe() {
    xcrun swiftc -swift-version 6 -target "$target" -module-cache-path "$cache" -I "$output" \
        "$app/Transport/Identity.swift" "$app/Transport/QUIC.swift" "$@" "$core" -o "$output/probe"
}

if [ "$check" = media ]; then
    "$project_dir/Scripts/prepare-opus.sh"
    compile_probe -I "$project_dir/Configuration/COpus" -Xcc "-I$project_dir/.build/opus/include" \
        "$app/Media/Video.swift" "$app/Media/Audio.swift" "$project_dir/Checks/MediaProbe.swift" \
        "$project_dir/.build/opus/lib/libopus.a"
else
    compile_probe "$project_dir/Checks/TransportProbe.swift"
fi

exec "$output/probe" "$@"

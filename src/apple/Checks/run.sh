#!/bin/sh
set -eu

usage() {
    printf 'Usage: %s media | transport [--load] | p2p | files\n' "$0" >&2
    exit 2
}

check=${1:-}
case "$check" in
    media|p2p|files) [ "$#" -eq 1 ] || usage ;;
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
app="$project_dir/macOS"
client="$project_dir/KRDeskClient"
swift build --package-path "$project_dir" --product KRDeskCore
products=$(swift build --package-path "$project_dir" --show-bin-path)
modules="$products"
if [ -d "$products/Modules" ]; then modules="$products/Modules"; fi
core="$products/libKRDeskCore.a"

compile_probe() {
    xcrun swiftc -swift-version 6 -target "$target" -module-cache-path "$cache" -I "$modules" \
        "$client"/Transport/*.swift "$app/Security/Identity.swift" "$app/Connections/QUICListener.swift" \
        "$@" "$core" -o "$output/probe"
}

if [ "$check" = p2p ]; then
    compile_probe "$app/Connections/P2P/P2PNetwork.swift" "$app/Connections/P2P/P2PBridge.swift" "$project_dir/Checks/P2PProbe.swift"
elif [ "$check" = files ]; then
    compile_probe "$app/Host/Files/SharedFiles.swift" "$client/Files/FileTransferClient.swift" "$project_dir/Checks/FileTransferProbe.swift"
elif [ "$check" = media ]; then
    "$project_dir/Scripts/prepare-opus.sh"
    compile_probe -I "$project_dir/Configuration/COpus" -Xcc "-I$project_dir/.build/opus/include" \
        "$app/Host/Media/AudioEncoder.swift" "$app/Host/Media/VideoEncoder.swift" \
        "$client"/Media/*.swift "$project_dir/Checks/MediaProbe.swift" \
        "$project_dir/.build/opus/lib/libopus.a"
else
    compile_probe "$project_dir/Checks/TransportProbe.swift"
fi

exec "$output/probe" "$@"

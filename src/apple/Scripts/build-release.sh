#!/bin/sh
set -eu

project_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
derived="$project_dir/.build/release-xcode"
output="$project_dir/../../dist"
xcodebuild -project "$project_dir/KRDesk.xcodeproj" -scheme krdesk -configuration Release \
    -destination 'generic/platform=macOS' -derivedDataPath "$derived" build "$@"
app="$derived/Build/Products/Release/krdesk.app"
mkdir -p "$output"
architectures=$(xcrun lipo -archs "$app/Contents/MacOS/krdesk")
for arch in arm64 x86_64; do
    case " $architectures " in
        *" $arch "*) ;;
        *) printf 'Missing %s in the release binary\n' "$arch" >&2; exit 1 ;;
    esac
done
codesign --verify --strict --verbose=2 "$app"
ditto -c -k --sequesterRsrc --keepParent "$app" "$output/krdesk-macos.zip"
printf '%s\n' "$output/krdesk-macos.zip"

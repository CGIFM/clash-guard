#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

OUT="$PWD/out"
APP="$OUT/Clash Guard.app"
EXECUTABLE="$APP/Contents/MacOS/ClashGuard"
SDK="$(xcrun --sdk macosx --show-sdk-path)"

mkdir -p "$APP/Contents/MacOS"
cp Info.plist "$APP/Contents/Info.plist"

for arch in arm64 x86_64; do
    xcrun swiftc -O -sdk "$SDK" -target "$arch-apple-macos13.0" Sources/*.swift \
        -o "$OUT/ClashGuard-$arch"
done

xcrun lipo -create "$OUT/ClashGuard-arm64" "$OUT/ClashGuard-x86_64" -output "$EXECUTABLE"
/usr/bin/codesign --force --sign - "$APP"
/usr/bin/ditto -c -k --keepParent "$APP" "$OUT/Clash-Guard-macOS.zip"
printf '%s\n' "$APP" "$OUT/Clash-Guard-macOS.zip"

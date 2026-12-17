#!/bin/sh
set -eu
cd "$(dirname "$0")"

app=build/AudioHub.app
mkdir -p "$app/Contents/MacOS"
cp Info.plist "$app/Contents/Info.plist"
swiftc -O -parse-as-library -target arm64-apple-macos14.2 Sources/*.swift -o "$app/Contents/MacOS/AudioHub"

iconset=build/AppIcon.iconset
mkdir -p "$iconset" "$app/Contents/Resources"
for size in 16 32 128 256 512; do
    sips -z "$size" "$size" AppIcon.png --out "$iconset/icon_${size}x${size}.png" >/dev/null
    sips -z "$((size * 2))" "$((size * 2))" AppIcon.png --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$app/Contents/Resources/AppIcon.icns"
codesign --force --sign - "$app"
echo "built $app"

#!/bin/sh
set -eu
cd "$(dirname "$0")"

app=build/AudioHub.app
mkdir -p "$app/Contents/MacOS"
cp Info.plist "$app/Contents/Info.plist"
swiftc -O -parse-as-library -target arm64-apple-macos14.2 Sources/*.swift -o "$app/Contents/MacOS/AudioHub"
codesign --force --sign - "$app"
echo "built $app"

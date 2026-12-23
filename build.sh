#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
app="build/镜舟.app"
mkdir -p "$app/Contents/MacOS"
cp Info.plist "$app/Contents/Info.plist"
swiftc -parse-as-library -O -target "$(uname -m)-apple-macos13.0" Sources/MirrorBoatApp.swift -o "$app/Contents/MacOS/MirrorBoat"
codesign --force --sign - "$app"

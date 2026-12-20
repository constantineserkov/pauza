#!/bin/bash
set -euo pipefail

src="$(cd "$(dirname "$0")" && pwd)"
app="${1:-"$src/build/Pauza.app"}"
staging="$(mktemp -d "${TMPDIR:-/tmp}/pauza.XXXXXXXX")"
trap 'rm -rf "$staging"' EXIT
bundle="$staging/Pauza.app"
mkdir -p "$bundle/Contents/MacOS"

xcrun swiftc -swift-version 5 -O -target "$(uname -m)-apple-macosx13.0" \
    "$src/main.swift" "$src/Playback.swift" "$src/Spotify.swift" "$src/AdFileWatcher.swift" \
    -Xlinker -dead_strip -o "$bundle/Contents/MacOS/Pauza"
xcrun strip -x "$bundle/Contents/MacOS/Pauza"
cp "$src/Info.plist" "$bundle/Contents/Info.plist"
codesign --force --sign - --options runtime --entitlements "$src/Entitlements.plist" "$bundle"
codesign --verify --strict "$bundle"

mkdir -p "$(dirname "$app")"
ditto --noextattr --norsrc "$bundle" "$app"

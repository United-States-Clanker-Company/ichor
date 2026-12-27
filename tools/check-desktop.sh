#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
tools/build-desktop.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
app=.build/Ichor.app/Contents
engine="$app/MacOS/Bloodletter"
xcrun swiftc -parse-as-library -swift-version 6 -target "$(uname -m)-apple-macosx14.0" \
    apps/desktop/macOS/Browser.swift apps/desktop/macOS/Renderer.swift \
    apps/desktop/macOS/ChatGPT.swift apps/desktop/macOS/WebPage.swift tests/integration/DesktopTests.swift -o "$work/test"
python3 tests/integration/desktop_server.py "$work/test" .build/Ichor.app
for page in "$app"/Resources/Examples/*.html; do
    "$engine" render 960 < "$page" > "$work/frame.ppm"
    test -s "$work/frame.ppm"
done
echo "Bundled sample pages rendered"

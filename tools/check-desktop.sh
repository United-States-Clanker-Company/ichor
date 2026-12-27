#!/bin/sh
# Build the signed app and test it. Everything runs on loopback. No test takes the keyboard.
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
xcrun swiftc -parse-as-library -swift-version 6 -target "$(uname -m)-apple-macosx14.0" -Onone \
    $(find apps/desktop/macOS -name '*.swift' ! -name Ichor.swift) tests/integration/DesktopTests.swift -o "$work/test" &
tests=$!
tools/build-desktop.sh
wait "$tests"
app=.build/Ichor.app/Contents
python3 tests/integration/desktop_server.py "$work/test" .build/Ichor.app
for page in "$app"/Resources/Examples/*.html; do
    "$app/MacOS/Bloodletter" render 960 < "$page" > "$work/frame.ppm"
    test -s "$work/frame.ppm"
done
echo "Bundled sample pages rendered"

tests/intelligence/run.sh
python3 -B tests/integration/test_reader.py "$app/MacOS/BloodletterReader"
tests/recall/run.sh --offline || [ $? -eq 3 ]

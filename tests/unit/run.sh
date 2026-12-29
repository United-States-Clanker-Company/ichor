#!/bin/sh
# Test the browser's rules without opening the app.
set -eu
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
xcrun swiftc -parse-as-library -swift-version 6 -target "$(uname -m)-apple-macosx14.0" -Onone \
    $(find apps/desktop/macOS -name '*.swift' ! -name Ichor.swift) tests/unit/BrowserTests.swift -o "$work/test"
ICHOR_APP_BUNDLE="$PWD/.build/Ichor.app" "$work/test"

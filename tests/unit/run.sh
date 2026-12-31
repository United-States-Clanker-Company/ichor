#!/bin/sh
# Test the browser's rules without opening the app.
set -eu
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
tools/swift-mac.sh -Onone \
    $(find apps/macos -name '*.swift' ! -name Ichor.swift) tests/unit/BrowserTests.swift -o "$work/test"
ICHOR_APP_BUNDLE="$PWD/.build/Ichor.app" "$work/test"

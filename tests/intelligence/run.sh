#!/bin/sh
# Test page context, provider delivery and automation on loopback with synthetic keys.
# With a folder argument, also save pictures of the views there.
set -eu
cd "$(dirname "$0")/../.."
export PATH="$PATH:$HOME/.blood/bin"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
native=apps/desktop/macOS
xcrun swiftc -parse-as-library -swift-version 6 -target "$(uname -m)-apple-macosx14.0" -O \
    "$native"/Core/PageDocument.swift "$native"/Recall/KeptAddress.swift "$native"/Intelligence/*.swift tests/intelligence/*.swift -o "$work/test" &
compiler=$!
python3 tests/intelligence/server.py "$work" build
wait "$compiler"
python3 tests/intelligence/server.py "$work" run "$@"

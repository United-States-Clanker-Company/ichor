#!/bin/sh
# Test page context, provider delivery and automation on loopback with synthetic keys.
# With a folder argument, also save pictures of the views there.
set -eu
cd "$(dirname "$0")/../.."
export PATH="$PATH:$HOME/.blood/bin"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
native=apps/macos
tools/swift-mac.sh -O \
    $(find "$native" -name '*.swift' ! -name Ichor.swift) tests/intelligence/*.swift -o "$work/test" &
compiler=$!
python3 tests/intelligence/server.py "$work" build
wait "$compiler"
ICHOR_APP_BUNDLE="$PWD/.build/Ichor.app" python3 tests/intelligence/server.py "$work" run "$@"

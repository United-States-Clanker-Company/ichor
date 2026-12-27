#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
export PATH="$PATH:$HOME/.blood/bin"
root=$PWD
native=apps/desktop/macOS
mkdir -p .build
work=$(mktemp -d "$root/.build/desktop.XXXXXX")
trap 'rm -rf "$work"' EXIT
bundle="$work/Ichor.app/Contents"
mkdir -p "$bundle/MacOS" "$bundle/Resources/Examples"
cp "$native/Info.plist" "$bundle/Info.plist"
cp "$native/Artwork/ChatGPT.png" "$bundle/Resources/"
cp examples/*.html "$bundle/Resources/Examples/"
(
    cd "$work"
    xcrun swift "$root/$native/Artwork/Icon.swift"
    iconutil -c icns Ichor.iconset
    cp Ichor.icns Mark.png "$bundle/Resources/"
)
blood build desktop.main --opt 3 -o "$bundle/MacOS/Bloodletter"
xcrun swiftc -parse-as-library -swift-version 6 -target "$(uname -m)-apple-macosx14.0" -O \
    "$native"/*.swift -o "$bundle/MacOS/Ichor"
codesign --force --sign - "$bundle/MacOS/Bloodletter"
codesign --force --sign - "$work/Ichor.app"
codesign --verify --deep --strict "$work/Ichor.app"
if [ -e .build/Ichor.app ]; then mv .build/Ichor.app "$work/previous.app"; fi
mv "$work/Ichor.app" .build/
echo "Built $root/.build/Ichor.app"

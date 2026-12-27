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
cp "$native"/Artwork/Etching/* "$bundle/Resources/"
cp -R "$native/Fonts" "$bundle/Resources/"
cp examples/*.html "$bundle/Resources/Examples/"
icons="$work/Ichor.iconset"
mkdir "$icons"
for size in 16 32 128 256 512; do
    base="$icons/icon_${size}x${size}"
    sips -Z "$size" "$native/Artwork/Ichor.png" --out "$base.png" >/dev/null
    sips -Z "$((size * 2))" "$native/Artwork/Ichor.png" --out "$base@2x.png" >/dev/null
done
iconutil -c icns "$icons" -o "$bundle/Resources/Ichor.icns"
blood build desktop.main --opt 3 -o "$bundle/MacOS/Bloodletter"
blood build reader.main --opt 3 -o "$bundle/MacOS/BloodletterReader"
xcrun swiftc -parse-as-library -swift-version 6 -target "$(uname -m)-apple-macosx14.0" -O \
    "$native"/*.swift "$native"/*/*.swift -o "$bundle/MacOS/Ichor"
codesign --force --sign - "$bundle/MacOS/Bloodletter"
codesign --force --sign - "$bundle/MacOS/BloodletterReader"
codesign --force --sign - "$work/Ichor.app"
codesign --verify --deep --strict "$work/Ichor.app"
if [ -e .build/Ichor.app ]; then mv .build/Ichor.app "$work/previous.app"; fi
mv "$work/Ichor.app" .build/
echo "Built $root/.build/Ichor.app"

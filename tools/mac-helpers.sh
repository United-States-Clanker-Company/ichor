#!/bin/sh
# Both distribution and the Xcode app target ship these confined executables.
set -eu
cd "$(dirname "$0")/.."
export PATH="$PATH:$HOME/.blood/bin"
bundle=${1:?pass the application Contents directory}
mkdir -p "$bundle/MacOS"
tools/apple-resources.sh "$bundle/Resources"
icons=$(mktemp -d)
trap 'rm -rf "$icons"' EXIT
mkdir "$icons/Ichor.iconset"
for size in 16 32 128 256 512; do
    base="$icons/Ichor.iconset/icon_${size}x${size}"
    sips -Z "$size" assets/icons/Ichor.icon/Assets/Ichor.png --out "$base.png" >/dev/null
    sips -Z "$((size * 2))" assets/icons/Ichor.icon/Assets/Ichor.png --out "$base@2x.png" >/dev/null
done
iconutil -c icns "$icons/Ichor.iconset" -o "$bundle/Resources/Ichor.icns"
blood build desktop.main --opt 3 -o "$bundle/MacOS/Bloodletter"
blood build reader.main --opt 3 -o "$bundle/MacOS/BloodletterReader"
identity=${ICHOR_SIGN_IDENTITY:-${EXPANDED_CODE_SIGN_IDENTITY:--}}
for binary in Bloodletter BloodletterReader; do
    codesign --force --options runtime --sign "$identity" "$bundle/MacOS/$binary"
done

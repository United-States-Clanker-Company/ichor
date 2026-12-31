#!/bin/sh
# Lay out the resources that Ichor looks up by name on both platforms.
set -eu
cd "$(dirname "$0")/.."
resources=${1:?pass the application resources directory}
mkdir -p "$resources/Fonts" "$resources/Examples"
cp assets/artwork/Etching/* "$resources/"
# Show the engraving immediately while the full still and movie are opening.
sips -Z 512 assets/artwork/Etching/Pass.jpg --out "$resources/Pass-preview.jpg" >/dev/null
cp assets/fonts/* "$resources/Fonts/"
cp examples/*.html "$resources/Examples/"

# Xcode ships the offline Metal compiler as an optional component.
# SwiftPM also embeds this source so a build can run without that tool.
sdk=${PLATFORM_NAME:-macosx}
case "$sdk" in
    macosx) target=air64-apple-macos14.0 ;;
    iphoneos) target=air64-apple-ios17.0 ;;
    iphonesimulator) target=air64-apple-ios17.0-simulator ;;
    *) echo "Unknown Metal platform $sdk" >&2; exit 1 ;;
esac
if xcrun --sdk "$sdk" metal --version >/dev/null 2>&1; then
    xcrun --sdk "$sdk" metal -target "$target" apple/Sources/IchorMetal/Ichor.metal -o "$resources/Ichor.metallib"
else
    rm -f "$resources/Ichor.metallib"
    echo "Building with embedded Metal source. For faster launch, run xcodebuild -downloadComponent metalToolchain."
fi

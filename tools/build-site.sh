#!/bin/sh
# Build the disk image locally, or reuse the published one for a web deploy.
set -eu
cd "$(dirname "$0")/.."
mode=${1:-}
icon=assets/icons/Ichor.icon/Assets/Ichor.png
set -- "assets/artwork/Etching/Pass.jpg" "assets/artwork/Etching/Pass.mp4" "assets/fonts/GrenzeGotisch.ttf" "assets/fonts/OFL.txt"

case "$mode" in
    --unchanged)
        # Vercel skips a build only on success. Build if the base is missing.
        previous=${VERCEL_GIT_PREVIOUS_SHA:-}
        [ -n "$previous" ] || exit 1
        git diff --quiet "$previous" HEAD -- site tools/build-site.sh vercel.json "$icon" "$@" || exit 1
        exit 0 ;;
    --web)
        if ! read -r digest image < site/download.sha256 ||
            ! printf '%s\n' "$digest" | grep -Eq '^[0-9a-f]{64}$' ||
            ! printf '%s  %s\n' "$digest" "$image" | cmp -s - site/download.sha256; then
            echo "Invalid download checksum in site/download.sha256" >&2
            exit 1
        fi ;;
    '')
        if [ "$(uname -m)" != arm64 ]; then echo "Build the release on an Apple silicon Mac." >&2; exit 1; fi
        tools/build-desktop.sh
        version=$(plutil -extract CFBundleShortVersionString raw .build/Ichor.app/Contents/Info.plist)
        image="Ichor-$version-macos-arm64.dmg" ;;
    *) echo "Usage: tools/build-site.sh [--web | --unchanged]" >&2; exit 2 ;;
esac

if ! printf '%s\n' "$image" | grep -Eq '^Ichor-[0-9]+\.[0-9]+\.[0-9]+-macos-arm64\.dmg$'; then
    echo "Invalid Mac download name: $image" >&2
    exit 1
fi
site=.build/site
rm -rf "$site"
mkdir -p "$site"
cp site/pass.js "$@" "$site/"
sed "s/@MAC_DMG@/$image/g" site/index.html > "$site/index.html"
if command -v sips >/dev/null; then
    sips -Z 256 "$icon" --out "$site/icon.png" >/dev/null
else
    convert "$icon" -resize 256 "$site/icon.png"
fi
if [ "$mode" = --web ]; then
    store=https://nmndrlykheoooha2.public.blob.vercel-storage.com
    curl -fsS --retry 3 "$store/$digest/$image" -o "$site/$image"
    cp site/download.sha256 "$site/$image.sha256"
    (cd "$site" && sha256sum -c "$image.sha256")
else
    stage=$(mktemp -d "$PWD/.build/dmg.XXXXXX")
    trap 'rm -rf "$stage"' EXIT
    ditto .build/Ichor.app "$stage/Ichor/Ichor.app"
    ln -s /Applications "$stage/Ichor/Applications"
    diskutil image create from "$stage/Ichor" "$site/$image"
    (cd "$site" && shasum -a 256 "$image" > "$image.sha256")
fi
echo "Built $PWD/$site/$image"

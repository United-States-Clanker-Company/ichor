#!/bin/sh
# Build the app locally, or reuse the published archive for a web deploy.
set -eu
cd "$(dirname "$0")/.."
mode=${1:-}
native=apps/desktop/macOS
icon=$native/Artwork/Ichor.png
set -- "$native/Artwork/Etching/Pass.jpg" "$native/Artwork/Etching/Mark.png" \
    "$native/Fonts/GrenzeGotisch.ttf" "$native/Fonts/OFL.txt"

case "$mode" in
    --unchanged)
        # Vercel skips a build only on success. Build if the base is missing.
        previous=${VERCEL_GIT_PREVIOUS_SHA:-}
        [ -n "$previous" ] || exit 1
        git diff --quiet "$previous" HEAD -- site tools/build-site.sh vercel.json "$icon" "$@" || exit 1
        exit 0 ;;
    --web) ;;
    '')
        if [ "$(uname -m)" != arm64 ]; then echo "The page promises an Apple silicon app. Build it on one." >&2; exit 1; fi
        tools/build-desktop.sh ;;
    *) echo "Usage: tools/build-site.sh [--web | --unchanged]" >&2; exit 2 ;;
esac

site=.build/site
rm -rf "$site"
mkdir -p "$site"
cp -R site/. "$site/"
cp "$@" "$site/"
if command -v sips >/dev/null; then
    sips -Z 128 "$icon" --out "$site/icon.png" >/dev/null
else
    convert "$icon" -resize 128 "$site/icon.png"
fi
if [ "$mode" = --web ]; then
    store=https://nmndrlykheoooha2.public.blob.vercel-storage.com
    digest=$(cut -d ' ' -f 1 site/Ichor.zip.sha256)
    curl -fsS --retry 3 "$store/$digest/Ichor.zip" -o "$site/Ichor.zip"
    (cd "$site" && sha256sum -c Ichor.zip.sha256)
else
    # ditto keeps the signature intact.
    ditto -c -k --keepParent .build/Ichor.app "$site/Ichor.zip"
    (cd "$site" && shasum -a 256 Ichor.zip > Ichor.zip.sha256)
fi
echo "Built $PWD/$site"

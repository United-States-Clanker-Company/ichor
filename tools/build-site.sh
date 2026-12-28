#!/bin/sh
# Build the disk image locally, or reuse the published one for a web deploy.
set -eu
cd "$(dirname "$0")/.."
mode=${1:-}
native=apps/desktop/macOS
icon=$native/Artwork/Ichor.png
set -- "$native/Artwork/Etching/Pass.jpg" "$native/Artwork/Etching/Pass.mp4" "$native/Fonts/GrenzeGotisch.ttf" "$native/Fonts/OFL.txt"

case "$mode" in
    --unchanged)
        # Vercel skips a build only on success. Build if the base is missing.
        previous=${VERCEL_GIT_PREVIOUS_SHA:-}
        [ -n "$previous" ] || exit 1
        git diff --quiet "$previous" HEAD -- site tools/build-site.sh vercel.json "$icon" "$@" || exit 1
        exit 0 ;;
    --web) ;;
    '')
        if [ "$(uname -m)" != arm64 ]; then echo "Build the release on an Apple silicon Mac." >&2; exit 1; fi
        tools/build-desktop.sh ;;
    *) echo "Usage: tools/build-site.sh [--web | --unchanged]" >&2; exit 2 ;;
esac

site=.build/site
rm -rf "$site"
mkdir -p "$site"
cp -R site/. "$site/"
cp "$@" "$site/"
if command -v sips >/dev/null; then
    sips -Z 256 "$icon" --out "$site/icon.png" >/dev/null
else
    convert "$icon" -resize 256 "$site/icon.png"
fi
image=Ichor.dmg
if [ "$mode" = --web ]; then
    store=https://nmndrlykheoooha2.public.blob.vercel-storage.com
    digest=$(cut -d ' ' -f 1 "$site/$image.sha256")
    curl -fsS --retry 3 "$store/$digest/$image" -o "$site/$image"
    (cd "$site" && sha256sum -c "$image.sha256")
else
    stage=$(mktemp -d "$PWD/.build/dmg.XXXXXX")
    trap 'rm -rf "$stage"' EXIT
    ditto .build/Ichor.app "$stage/Ichor/Ichor.app"
    ln -s /Applications "$stage/Ichor/Applications"
    diskutil image create from "$stage/Ichor" "$site/$image"
    (cd "$site" && shasum -a 256 "$image" > "$image.sha256")
fi
echo "Built $PWD/$site"

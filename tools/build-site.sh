#!/bin/sh
# Build the download page and the app it offers into .build/site, ready for any static host.
set -eu
cd "$(dirname "$0")/.."
if [ "$(uname -m)" != arm64 ]; then echo "The page promises an Apple silicon app. Build it on one." >&2; exit 1; fi
tools/build-desktop.sh
native=apps/desktop/macOS
site=.build/site
rm -rf "$site"
mkdir "$site"
cp site/index.html "$native/Artwork/Etching/Pass.jpg" "$native/Artwork/Etching/Mark.png" \
    "$native/Fonts/GrenzeGotisch.ttf" "$native/Fonts/OFL.txt" "$site/"
sips -Z 128 "$native/Artwork/Ichor.png" --out "$site/icon.png" >/dev/null
# ditto keeps the signature intact.
ditto -c -k --keepParent .build/Ichor.app "$site/Ichor.zip"
echo "Built $PWD/$site"

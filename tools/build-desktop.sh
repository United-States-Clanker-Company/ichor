#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
export PATH="$PATH:$HOME/.blood/bin"
root=$PWD
native=apps/macos
mkdir -p .build
work=$(mktemp -d "$root/.build/desktop.XXXXXX")
trap 'rm -rf "$work"' EXIT
bundle="$work/Ichor.app/Contents"
mkdir -p "$bundle/MacOS" "$bundle/Resources/Examples"
cp "$native/Info.plist" "$bundle/Info.plist"
tools/mac-helpers.sh "$bundle" &
helpers=$!
# Guard against forbidden embedded web engines or SwiftUI returning to Ichor.
set -- "$native" apple/Sources/IchorCore apple/Sources/IchorMetal apple/Sources/IchorReader apple/Sources/IchorUI apple/Sources/BloodletterWeb
if grep -rnE '(^|[^[:alnum:]_])(import[[:space:]]+(WebKit|SwiftUI|JavaScriptCore)|WKWebView|WKNavigation|NSHostingView|NSHostingController)([^[:alnum:]_]|$)' "$@" >/dev/null; then
    echo "FAIL: forbidden WebKit/SwiftUI/JavaScriptCore reference found in $native" >&2
    grep -rnE '(^|[^[:alnum:]_])(import[[:space:]]+(WebKit|SwiftUI|JavaScriptCore)|WKWebView|WKNavigation|NSHostingView|NSHostingController)([^[:alnum:]_]|$)' "$@" >&2
    exit 1
fi
tools/swift-mac.sh -O -wmo -num-threads 4 \
    $(find "$native" -name '*.swift') -o "$bundle/MacOS/Ichor"
if otool -L "$bundle/MacOS/Ichor" | grep -E 'WebKit|SwiftUI|JavaScriptCore|WebCore|libswiftWebKit' >/dev/null; then
    echo "FAIL: forbidden framework linked into Ichor binary:" >&2
    otool -L "$bundle/MacOS/Ichor" | grep -E 'WebKit|SwiftUI|JavaScriptCore|WebCore|libswiftWebKit' >&2
    exit 1
fi
if ! otool -L "$bundle/MacOS/Ichor" | grep -F 'Metal.framework' >/dev/null; then
    echo "FAIL: Metal.framework is not linked into Ichor binary" >&2
    exit 1
fi
wait "$helpers"
# Ad hoc by default. A real identity lets macOS remember permissions between builds.
# The hardened runtime keeps other programs from loading code into Ichor and borrowing its permissions.
identity=${ICHOR_SIGN_IDENTITY:--}
if [ -n "${ICHOR_PROFILE:-}" ]; then cp "$ICHOR_PROFILE" "$bundle/embedded.provisionprofile"; fi
codesign --force --options runtime --sign "$identity" \
    --entitlements "${ICHOR_ENTITLEMENTS:-$native/Ichor.entitlements}" "$work/Ichor.app"
codesign --verify --deep --strict "$work/Ichor.app"
if [ -e .build/Ichor.app ]; then mv .build/Ichor.app "$work/previous.app"; fi
mv "$work/Ichor.app" .build/
echo "Built $root/.build/Ichor.app"

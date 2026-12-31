#!/bin/sh
# Test the extension with a temporary inbox on the given simulator or on macOS.
set -eu
cd "$(dirname "$0")/../.."
if [ "$#" -gt 1 ]; then
    echo "usage: $0 [booted-simulator-udid]" >&2
    exit 2
fi
device=${1-}
work=.build/share-tests
mkdir -p "$work"
plutil -lint apps/ios/Config/Sharing.entitlements apps/ios/Share/Info.plist apps/ios/Exchange/PrivacyInfo.xcprivacy
set -- -swift-version 6 -application-extension -warnings-as-errors -parse-as-library \
    apps/ios/Exchange/ShareInbox.swift apps/ios/Share/ShareViewController.swift
for platform in iphoneos iphonesimulator; do
    target=arm64-apple-ios17.0
    if [ "$platform" = iphonesimulator ]; then target="$target-simulator"; fi
    sdk=$(xcrun --sdk "$platform" --show-sdk-path)
    xcrun --sdk "$platform" swiftc "$@" -target "$target" -sdk "$sdk" -module-name IchorShare \
        -emit-executable -Xlinker -e -Xlinker _NSExtensionMain -o "$work/$platform"
    echo "Linked the Share extension for $target."
    if [ -n "$device" ] && [ "$platform" = iphonesimulator ]; then
        xcrun --sdk "$platform" swiftc "$@" -target "$target" -sdk "$sdk" \
            tests/share/InboxTests.swift -o "$work/InboxTests-sim"
    fi
done
if [ -n "$device" ]; then
    exec xcrun simctl spawn "$device" "$work/InboxTests-sim"
fi
xcrun swiftc "$@" tests/share/InboxTests.swift -o "$work/InboxTests"
exec "$work/InboxTests"

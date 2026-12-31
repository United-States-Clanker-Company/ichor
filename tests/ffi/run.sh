#!/bin/sh
# Build all native transports and test the simulator slice on the specified booted device.
set -eu
cd "$(dirname "$0")/../.."
export PATH="$PATH:$HOME/.blood/bin"
if [ "$#" -gt 1 ]; then
    echo "usage: $0 [booted-simulator-udid]" >&2
    exit 2
fi
tools/build-bloodletter.sh all
work=$(mktemp -d "$PWD/.build/test-ffi.XXXXXX")
trap 'rm -rf "$work"' EXIT
blood build reader.main --opt 3 -o "$work/helper"
check_imports() {
    xcrun nm -u "$1" > "$work/imports"
    if grep -E '___ulock_(wait|wake)' "$work/imports"; then
        echo "The iOS runtime must use public synchronization APIs." >&2
        exit 1
    fi
    xcrun nm -m "$1" | grep -q 'weak external _os_sync_wait_on_address'
}
link_abi_host() {
    sdk=$1 triple=$2 platform=$3
    lib=".build/bloodletter/$sdk"
    xcrun --sdk "$sdk" clang -target "$triple" -isysroot "$(xcrun --sdk "$sdk" --show-sdk-path)" \
        -O2 -Wall -Wextra -Werror -I "$lib" tests/ffi/host.c "$lib/libBloodletter.a" -o "$work/$sdk"
    xcrun vtool -show-build "$work/$sdk" | grep -E "platform $platform$"
    if [ "$sdk" != macosx ]; then check_imports "$work/$sdk"; fi
}
build_reader() {
    sdk=$1 triple=$2
    shift 2
    sysroot=$(xcrun --sdk "$sdk" --show-sdk-path)
    build_reader_module() {
        swift build --package-path apple --scratch-path "$work/shared-$sdk" -c release --target IchorReader \
            --triple "$triple" --sdk "$sysroot" "$@"
    }
    build_reader_module
    products=$(build_reader_module --show-bin-path)
    xcrun --sdk "$sdk" swiftc -O -swift-version 6 -parse-as-library -target "$triple" -sdk "$sysroot" \
        -I "$products" "$products/IchorCore.o" "$products/IchorMetal.o" "$products/IchorReader.o" "$@" \
        tests/ffi/Reader.swift tests/ffi/Profile.swift -o "$work/reader-$sdk"
}

host="$(uname -m)-apple-macosx15.0"
simulator=arm64-apple-ios17.0-simulator
link_abi_host macosx "$host" MACOS
link_abi_host iphoneos arm64-apple-ios17.0 IOS
link_abi_host iphonesimulator "$simulator" IOSSIMULATOR
"$work/macosx" --stress
if [ "$#" -eq 1 ]; then
    xcrun simctl spawn "$1" "$work/iphonesimulator" --stress
    build_reader macosx "$host"
    build_reader iphonesimulator "$simulator" -I apple/Sources/CBloodletter -L .build/bloodletter/iphonesimulator -lBloodletter
    check_imports "$work/reader-iphonesimulator"
    fonts=$(python3 -B -c 'import sys; sys.path.insert(0, "tests/visual/document"); import client; print(client.FONTS)')
    corpus="$PWD/tests/visual/document/corpus"
    MTL_DEBUG_LAYER=1 NSUnbufferedIO=YES "$work/reader-macosx" "$fonts" "$corpus" "$work/helper" > "$work/mac.log" || {
        cat "$work/mac.log"
        exit 1
    }
    cat "$work/mac.log"
    SIMCTL_CHILD_MTL_DEBUG_LAYER=1 SIMCTL_CHILD_NSUnbufferedIO=YES xcrun simctl spawn \
        "$1" "$work/reader-iphonesimulator" "$fonts" "$corpus" > "$work/sim.log" || {
        cat "$work/sim.log"
        exit 1
    }
    cat "$work/sim.log"
    grep '^Metal pixel digest' "$work/mac.log" > "$work/mac.digest"
    grep '^Metal pixel digest' "$work/sim.log" > "$work/sim.digest"
    cmp "$work/mac.digest" "$work/sim.digest"
    echo "Mac and simulator Metal pixels matched exactly"
    if [ "${ICHOR_READER_PROFILE:-0}" = 1 ]; then
        echo "Mac, sandboxed reader"
        "$work/reader-macosx" "$fonts" "$corpus" "$work/helper" --profile
        echo "iOS simulator, native reader"
        xcrun simctl spawn "$1" "$work/reader-iphonesimulator" "$fonts" "$corpus" --profile
        xcrun simctl spawn "$1" "$work/reader-iphonesimulator" "$fonts" "$corpus" --memory
    fi
    set -- "$work/iphonesimulator" "$1"
else
    echo "Pass a booted simulator UDID to also run the iOS slice."
fi
python3 -B tests/ffi/compare.py "$work/helper" "$work/macosx" "$@"
python3 -B tests/visual/document/fuzz.py "$work/macosx" 1 300

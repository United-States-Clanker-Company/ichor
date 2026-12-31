#!/bin/sh
# Build Bloodletter's native transport. The Mac browser keeps its separate reader process.
set -eu
cd "$(dirname "$0")/.."
export PATH="$PATH:$HOME/.blood/bin"
case "${1:-${PLATFORM_NAME:-all}}" in
    iphoneos|ios-arm64) sdk=iphoneos; target=ios-arm64; triple=arm64-apple-ios17.0 ;;
    iphonesimulator|ios-sim-arm64) sdk=iphonesimulator; target=ios-sim-arm64; triple=arm64-apple-ios17.0-simulator ;;
    macos|macosx) sdk=macosx; target=; triple="$(uname -m)-apple-macosx15.0" ;;
    all)
        for slice in ios-arm64 ios-sim-arm64 macos; do tools/build-bloodletter.sh "$slice"; done
        exit 0 ;;
    *) echo "usage: $0 [ios-arm64|ios-sim-arm64|macos|all]" >&2; exit 2 ;;
esac

dir=".build/bloodletter/$sdk"
mkdir -p "$dir"
work=$(mktemp -d "$dir/tmp.XXXXXX")
trap 'rm -rf "$work"' EXIT
sysroot=$(xcrun --sdk "$sdk" --show-sdk-path)
set --
if [ -n "$target" ]; then set -- --target "$target"; fi
# The workspace's incremental history can change generated private symbol names. Keep the
# archive independent of prior edits and of concurrent builds of the other Apple targets.
blood --db "$PWD/$work/store" build reader_ffi --opt 3 --emit staticlib "$@" \
    --emit-header "$work/Bloodletter.h" -o "$work/libBloodletter.a"

if [ -n "$target" ]; then
    # Resolve the pinned runtime's Darwin waits locally against public iOS APIs.
    xcrun --sdk "$sdk" clang -target "$triple" -isysroot "$sysroot" -O2 -Wall -Wextra -Werror \
        -fvisibility=hidden -c packages/reader-ffi/AppleWait.c -o "$work/AppleWait.o"
    mv "$work/libBloodletter.a" "$work/reader.a"
    xcrun --sdk "$sdk" libtool -static -D -o "$work/libBloodletter.a" "$work/reader.a" "$work/AppleWait.o"
fi

# A stable module map lets SwiftPM resolve the package before the native build. A missing symbol
# fails before we include our header. A changed signature produces a conflicting declaration.
xcrun --sdk "$sdk" clang -target "$triple" -isysroot "$sysroot" \
    -x c -fsyntax-only -Werror -I "$work" - <<'SOURCE'
#include "Bloodletter.h"
void check_abi(void) {
    (void)blood_thread_enter;
    (void)blood_thread_leave;
    (void)blood_last_trap_code;
    (void)ichor_reader_create;
    (void)ichor_reader_request;
    (void)ichor_reader_copy;
    (void)ichor_reader_destroy;
}
#include "apple/Sources/CBloodletter/include/Bloodletter.h"
SOURCE
for file in Bloodletter.h libBloodletter.a; do
    if ! cmp -s "$work/$file" "$dir/$file"; then mv "$work/$file" "$dir/$file"; fi
done
echo "Built $dir/libBloodletter.a"

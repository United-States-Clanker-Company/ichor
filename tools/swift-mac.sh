#!/bin/bash
# Compile one Mac host or test driver against the same SwiftPM modules as Xcode.
set -eu
cd "$(dirname "$0")/.."
package=apple
if [[ -n "${ICHOR_SWIFT_PACKAGE:-}" ]]; then package="$ICHOR_SWIFT_PACKAGE"; fi
swift build --package-path "$package" -c release -j 4 >&2
bin=$(swift build --package-path "$package" -c release --show-bin-path)
flags=()
if [[ -d "$bin/Modules" ]]; then
    # SwiftPM's native backend emits an object per source or module.
    flags+=(-I "$bin/Modules")
    for module in IchorCore IchorMetal IchorUI IchorReader BloodletterWeb; do
        flags+=("$bin/$module.build/"*.o)
    done
else
    flags+=(-I "$bin" "$bin"/{IchorCore,IchorMetal,IchorUI,IchorReader,BloodletterWeb}.o)
fi
exec xcrun swiftc -parse-as-library -swift-version 6 -target "$(uname -m)-apple-macosx14.0" "${flags[@]}" "$@"

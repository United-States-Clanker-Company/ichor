#!/bin/sh
# Run the real WebKit XCTest bundle on an already booted, caller-selected simulator.
set -eu
cd "$(dirname "$0")/.."
sim=${1:-${SIM_ID:-}}
if [ "$#" -gt 1 ] || ! printf '%s\n' "$sim" | grep -Eq '^[[:xdigit:]]{8}(-[[:xdigit:]]{4}){3}-[[:xdigit:]]{12}$'; then
    echo "usage: SIM_ID=booted-ios-simulator-udid $0" >&2
    exit 2
fi
xcrun simctl list devices booted --json | python3 -c '
import json, sys
if not any(device["udid"].lower() == sys.argv[1].lower() and device["state"] == "Booted"
           for runtime, devices in json.load(sys.stdin)["devices"].items() if ".iOS-" in runtime
           for device in devices):
    sys.exit("SIM_ID must be the UDID of a booted iOS simulator.")
' "$sim"

tools/build-bloodletter.sh ios-sim-arm64
lib="$PWD/.build/bloodletter/iphonesimulator"
derived="$PWD/.build/webkit-tests"
# The standalone library scheme has no test plan. Select the package test target.
(
    cd apple
    xcodebuild -scheme Ichor-Package -only-testing:WebKitWebTests -configuration Debug \
        -destination "platform=iOS Simulator,id=$sim" -derivedDataPath "$derived" \
        -jobs 1 -parallel-testing-enabled NO -quiet \
        'LIBRARY_SEARCH_PATHS=$(inherited) "'"$lib"'"' 'OTHER_LDFLAGS=$(inherited) -lBloodletter' build-for-testing
)

# Running the bundle directly leaves the current app and simulator settings alone.
dev="$(xcrun --sdk iphonesimulator --show-sdk-platform-path)/Developer"
bundle="$derived/Build/Products/Debug-iphonesimulator/WebKitWebTests.xctest"
test -x "$bundle/WebKitWebTests"
log="$derived/last-test.log"
result=0
SIMCTL_CHILD_DYLD_FRAMEWORK_PATH="$dev/Library/Frameworks:$dev/Library/PrivateFrameworks" \
SIMCTL_CHILD_DYLD_LIBRARY_PATH="$dev/usr/lib" \
    xcrun simctl spawn "$sim" "$dev/Library/Xcode/Agents/xctest" "$bundle" >"$log" 2>&1 || result=$?
cat "$log"
[ "$result" -eq 0 ] || exit "$result"
grep -Eq 'Executed [1-9][0-9]* tests?, with 0 failures' "$log"

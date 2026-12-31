#!/bin/sh
# Build in a known location. Signing and provisioning for a phone belong to Xcode.
set -eu
cd "$(dirname "$0")/.."
scheme="Ichor iOS"
name=Ichor
sdk=iphonesimulator
destination="generic/platform=iOS Simulator"
run=
configuration=Debug
while [ "$#" -gt 0 ]; do
    case "$1" in
        --experimental) scheme="Ichor iOS Experimental"; name="Ichor Experimental" ;;
        --device) sdk=iphoneos; destination="generic/platform=iOS" ;;
        --run) shift; run=${1:?pass a simulator UDID} ;;
        --release) configuration=Release ;;
        *) echo "usage: $0 [--experimental] [--release] [--device | --run simulator-udid]" >&2; exit 2 ;;
    esac
    shift
done
set --
if [ "$sdk" = iphoneos ]; then
    [ -z "$run" ] || { echo "Use Xcode with your team to install on a device." >&2; exit 2; }
    set -- CODE_SIGNING_ALLOWED=NO
elif [ -n "$run" ]; then
    destination="platform=iOS Simulator,id=$run"
fi
if [ -n "${ICHOR_APP_ID:-}" ]; then
    set -- "$@" "ICHOR_APP_ID=$ICHOR_APP_ID"
fi
derived="$PWD/.build/xcode"
xcodebuild -project Ichor.xcodeproj -scheme "$scheme" -configuration "$configuration" \
    -destination "$destination" -derivedDataPath "$derived" -jobs 4 -quiet "$@" build
app="$derived/Build/Products/$configuration-$sdk/$name.app"
test -x "$app/$name"
echo "Built $app"
if [ -n "$run" ]; then
    id=$(plutil -extract CFBundleIdentifier raw -o - "$app/Info.plist")
    xcrun simctl bootstatus "$run" -b
    xcrun simctl install "$run" "$app"
    xcrun simctl launch --terminate-running-process "$run" "$id"
fi

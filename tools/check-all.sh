#!/bin/sh
# Local verification. Use --matrix for every mobile simulator size.
set -eu
cd "$(dirname "$0")/.."
case "${1:-}" in
  -h|--help)
    echo 'Verify Blood, macOS, the shared Apple libraries, the local site and iOS.'
    echo 'Options below apply to the iOS phase.'
    exec python3 -B tests/ios/run.py --help ;;
esac
export PATH="$PATH:$HOME/.blood/bin"
mkdir -p .build/verify-ichor
work=$(mktemp -d "$PWD/.build/verify-ichor/workspace.XXXXXX")
echo "Saving verification output in $work"
python3 -B .agents/skills/verify-ichor/test_verify.py
python3 -B tests/apple/test_tools.py
tools/check.sh
tools/check-desktop.sh "$work/mac"
ICHOR_APP_BUNDLE="$PWD/.build/Ichor.app" swift test --package-path apple -j 3
xcodebuild -project Ichor.xcodeproj -scheme "Ichor Mac" -configuration Debug \
    -destination 'platform=macOS,arch=arm64' -derivedDataPath "$PWD/.build/xcode" -jobs 3 -quiet CODE_SIGN_IDENTITY=- build
tools/check-products.sh .build/Ichor.app .build/xcode/Build/Products/Debug/Ichor.app
tools/build-site.sh
tools/check-products.sh --site .build/site .build/Ichor.app
tools/check-ios.sh --output "$work/ios" "$@"
echo "Workspace verified. See $work"

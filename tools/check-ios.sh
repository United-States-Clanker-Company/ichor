#!/bin/sh
# Run the two mobile products and real engine tests without signing or a phone.
set -eu
cd "$(dirname "$0")/.."
case "${1:-}" in
  -h|--help) exec python3 -B tests/ios/run.py --help ;;
esac
tools/build-ios.sh --device --release
tools/build-ios.sh --experimental --device --release
products=.build/xcode/Build/Products
tools/check-products.sh "$products/Release-iphoneos/Ichor.app" "$products/Release-iphoneos/Ichor Experimental.app"
python3 -B tests/ios/run.py --engines "$@"

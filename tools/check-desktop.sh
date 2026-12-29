#!/bin/sh
# Build the signed app and test it. Everything runs on loopback. No test takes the keyboard.
# With a folder argument, also save pictures of the app there.
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
xcrun swiftc -parse-as-library -swift-version 6 -target "$(uname -m)-apple-macosx14.0" -Onone \
    $(find apps/desktop/macOS -name '*.swift' ! -name Ichor.swift) tests/integration/DesktopTests.swift -o "$work/test" &
tests=$!
tools/build-desktop.sh
wait "$tests"
app=.build/Ichor.app/Contents
python3 tests/integration/desktop_server.py "$work/test" .build/Ichor.app
for page in "$app"/Resources/Examples/*.html; do
    "$app/MacOS/Bloodletter" render 960 < "$page" > "$work/frame.ppm"
    test -s "$work/frame.ppm"
done
echo "Bundled sample pages rendered"

# Verify Metal GPU rendering matches Bloodletter's CPU software renderer bit-for-bit.
xcrun swiftc -parse-as-library -swift-version 6 -target "$(uname -m)-apple-macosx14.0" -O \
    $(find apps/desktop/macOS -name '*.swift' ! -name Ichor.swift) \
    tests/visual/document/verify_metal_parity.swift -o "$work/metal_parity"
"$work/metal_parity" "$app/MacOS/BloodletterReader" "$app/MacOS/Bloodletter" "$app/Resources/Fonts" tests/visual/document/corpus examples
echo "Metal GPU vs Bloodletter CPU parity passed"

# Independent suites share the machine. Each writes its own log.
start() { name=$1; shift; (set +e; "$@" > "$work/$name.log" 2>&1; echo $? > "$work/$name.status") & }
start unit tests/unit/run.sh
start intelligence tests/intelligence/run.sh
start reader python3 -B tests/integration/test_reader.py "$app/MacOS/BloodletterReader"
if [ $# -gt 0 ]; then start ui python3 -B tests/ui/test_app.py --shots "$1"; else start ui python3 -B tests/ui/test_app.py; fi
wait
failed=0
for name in unit intelligence reader ui; do
    status=$(cat "$work/$name.status")
    echo "== $name: exit $status"
    if [ "$status" -eq 0 ]; then tail -12 "$work/$name.log"; else cat "$work/$name.log"; failed=1; fi
done
# Timing needs the machine to itself. Search quality needs a corpus fetched by tests/recall/run.sh.
tests/recall/run.sh --offline || [ $? -eq 3 ] || failed=1
exit $failed

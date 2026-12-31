#!/bin/sh
# Tests the memory. Behaviour and search quality run together, then timing runs alone.
# The labelled pages are fetched once into .perf/recall-corpus. With --offline and no pages, quality is not tested and this exits 3.
set -eu
root=$(cd "$(dirname "$0")/../.." && pwd)
cd "$root"
corpus=${RECALL_CORPUS:-$root/.perf/recall-corpus}
missing=
if [ "$(ls "$corpus" 2>/dev/null | grep -c '\.json$' || true)" -lt "$(($(wc -l < tests/recall/pages.tsv) - 1))" ]; then
    if [ "${1:-}" = --offline ]; then missing=1; else python3 tests/recall/fetch.py "$corpus"; fi
fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
xcrun swiftc -parse-as-library -swift-version 6 -warnings-as-errors -target arm64-apple-macosx14.0 -O \
    apple/Sources/IchorCore/*.swift apple/Sources/IchorCore/Recall/*.swift \
    tests/recall/Checks.swift tests/recall/Corpus.swift tests/recall/*Tests.swift -o "$work/recall-tests"
status=0
"$work/recall-tests" behaviour "$work" > "$work/behaviour.log" 2>&1 & behaviour=$!
quality=
if [ -z "$missing" ]; then
    "$work/recall-tests" quality "$work" "$corpus" tests/recall > "$work/quality.log" 2>&1 & quality=$!
fi
wait "$behaviour" || status=1
cat "$work/behaviour.log"
if [ -n "$quality" ]; then
    wait "$quality" || status=1
    cat "$work/quality.log"
fi
uptime
"$work/recall-tests" scale "$work" || status=1
if [ -n "$missing" ]; then
    echo "quality: not run, because $corpus has no pages. Run tests/recall/fetch.py."
    [ "$status" -ne 0 ] || status=3
fi
exit "$status"

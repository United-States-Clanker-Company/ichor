#!/bin/sh
# Compares lexical, semantic and combined search on the labelled pages. The first run makes vectors and takes about 20 minutes.
# usage: tests/recall/compare.sh [--held-out] [--once] [--failures <method>], or --scale
set -eu
root=$(cd "$(dirname "$0")/../.." && pwd)
cd "$root"
corpus=${RECALL_CORPUS:-$root/.perf/recall-corpus}
work=$root/.perf/recall-comparison
mkdir -p "$work"
xcrun swiftc -parse-as-library -swift-version 6 -target arm64-apple-macosx14.0 -O \
    apple/Sources/IchorCore/*.swift apple/Sources/IchorCore/Recall/*.swift \
    tests/recall/Checks.swift tests/recall/Corpus.swift tests/recall/DateTests.swift tests/recall/BehaviourTests.swift \
    tests/recall/ScaleTests.swift tests/recall/Comparison.swift -o "$work/comparison"
if [ "${1:-}" = --scale ]; then exec "$work/comparison" --scale "$work"; fi
python3 tests/recall/fetch.py "$corpus"
exec "$work/comparison" "$corpus" tests/recall "$work" "$@"

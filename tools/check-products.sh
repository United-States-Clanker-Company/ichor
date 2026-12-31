#!/bin/sh
# Audit existing products and download assets offline. Never signs, builds or launches them.
set -eu
cd "$(dirname "$0")/.."
exec python3 -B tests/apple/products.py "$@"

#!/bin/sh
# Run from any directory with Blood 0.0.22, Python 3 and unzip on PATH.
set -eu
cd "$(dirname "$0")/.."
export PATH="$PATH:$HOME/.blood/bin"
if [ -e .git ]; then .githooks/commit-msg --history; fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

blood check
blood lint
blood test
blood build headless.main --opt 3 -o "$work/ichor"
blood build reader.main --opt 3 -o "$work/reader"

# Bloodletter must also work without the browser, plugins or workspace.
cp -R engine/bloodletter "$work/bloodletter"
(cd "$work/bloodletter" && blood check && blood test --release)

unzip -q tests/visual/baselines/Flint-0.3.0.zip -d "$work"
(cd "$work/Flint" && blood build --opt 3 -o flint)
old="$work/Flint/flint"
new="$work/ichor"
python3 tests/visual/compare_pixels.py "$old" "$new"

for binary in "$old" "$new"; do
    "$binary" --frames examples/field.html 12 'A train' 12 'B train' > "$binary.ppm"
    for provider in chatgpt claude; do
        # The old build names a model its provider has retired. Everything else must match.
        env -i FLINT_OPENAI_MODEL=gpt-6.1-terra "$binary" --ask "$provider" examples/field.html 'Where did the light disappear?' --preview > "$binary.$provider"
    done
done
for suffix in ppm chatgpt claude; do
    cmp "$old.$suffix" "$new.$suffix"
done
echo "Frame stream and both offline previews matched"
python3 tests/integration/test_plugins.py .

python3 -B tests/integration/test_reader.py "$work/reader"

python3 -B -m unittest discover -s tests/integration -p 'test_benchmarks.py'
mkdir -p .perf
echo "Checking retained edits against Flint 0.1.0 (report in .perf/benchmark.json)"
python3 -B tools/compare.py --check > .perf/benchmark.json

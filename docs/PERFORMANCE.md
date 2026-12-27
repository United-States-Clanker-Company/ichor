# Bloodletter performance

## Regression checks

Run `tools/check.sh` from the repository root. It runs the allocation test for the headless writer, tests the benchmark command, then compares release builds. The full report goes to `.perf/benchmark.json`. Run on an otherwise quiet machine when possible.

To repeat only the release comparison, use

```sh
python3 tools/compare.py --check > report.json
```

The [runner](../tools/compare.py) rebuilds the [Flint 0.1.0 baseline](../benchmarks/baselines/Flint-0.1.0.zip) and the working tree with the same Blood compiler and optimization flags. It discards a warmup pair, then alternates seven pairs. Each trial applies 6,000 edits per workload to a warm 360 × 600 surface containing 1,024 paragraphs. Each of the following medians must be at most **1% of its corresponding baseline median**. A faster result on one metric cannot offset a regression on another.

| JSON metric | Work measured |
|---|---|
| `letter_ns` | Nanoseconds per edit alternating “A train” and “B train” |
| `letter_new_bytes` | New heap bytes per edit for the same letter change |
| `reflow_new_bytes` | New heap bytes per edit alternating a short paragraph and a wrapping one |

The check verifies the archive digest, edit count and [recorded pixel checksums](../benchmarks/results.json). It compares the two rendered states, a running pixel sample from every edit, the final frame checksum and the full CLI image across both builds. Historical timings never determine a pass. The JSON includes raw trials, ranges, medians, ratios, compiler version, logical CPU count and system load.

The command exits **0** when all three budgets hold, **1** for a measured regression listed in `failures`, and **2** when the run is invalid. A failed build, incorrect pixels or a nonpositive timer or allocation counter invalidates the comparison. Without `--check`, the runner reports measurements without enforcing thresholds.

The [band writer test](../apps/headless/stream.blood) separately caps new heap bytes during a 960 × 600 export at 17,280 bytes, 1% of the full RGB buffer. It writes to the null device so the destination does not retain the output. To run it alone, use `blood test --release -k '960x600 band writer'`.

Allocation counts exclude memory already held by the live surface. Peak RSS, reflow time and CLI latency are diagnostics. The one-shot CLI uses a streaming writer and the desktop app launches a helper for each render. Neither path performs the warm edits measured here.

## Historical Flint 0.2 comparison

**The 100× goal holds for single-character edit time and new allocations per edit. It does not hold for general rendering or peak process memory.** The original reflow workload improved 5.19×. A complete single-file export took about the same wall time and used 49% less peak memory.

## Measurements

Medians with minimum–maximum in parentheses. Seven alternating pairs of optimized Blood 0.0.22 builds on the same Apple M5 Mac. [Raw runs and checksums](../benchmarks/results.json) include every measured trial. The baseline is the packaged 0.1.0 renderer with retained layout, rebuilt alongside 0.2.0.

| Work | Original | Updated | Result |
|---|---:|---:|---|
| Single letter, µs/edit | 53.383 (53.247–54.166) | 0.215 (0.211–0.229) | 248× faster |
| Paragraph reflow, µs/edit | 54.141 (53.455–62.041) | 10.437 (10.371–10.534) | 5.19× faster |
| Single-file command, ms | 10.754 (9.683–11.550) | 10.783 (9.532–11.297) | No measurable difference |
| Single-file peak RSS, bytes | 3,457,024 (3,440,640–3,457,024) | 1,753,088 (1,736,704–1,753,088) | 49% lower |
| Reflow process peak RSS, bytes | 4,112,384 (3,440,640–4,112,384) | 3,375,104 (3,375,104–3,375,104) | Smaller, baseline varies |
| Single-letter process peak RSS, bytes | 3,440,640 (3,424,256–4,112,384) | 3,375,104 (3,358,720–3,375,104) | Difference smaller than baseline spread |
| Single letter, new heap bytes/edit | 655,167 (constant) | 104 (constant) | 6,300× less allocated |
| Reflow, new heap bytes/edit | 655,295 (constant) | 296 (constant) | 2,214× less allocated |

**Memory accounting.** RSS is peak resident memory of the measured process, including runtime, document and pixels. Heap counters measure cumulative bytes newly allocated during warm edits divided by edit count. They exclude the existing surface. The CLI's RGB scratch drops from 960 × 600 × 3 to 960 × 5 × 3 bytes, a 120× reduction. A live surface still needs a full RGB viewport. A 100× CLI RSS target would be 34,570 bytes. Even `/usr/bin/time -l ./flint --help` measured 1,589,248 bytes in each of five runs.

## What limits speed

- A separate one-second macOS `sample` profile put 814 of 827 baseline samples in the call to rasterize. Updated single-character edits repaint just the changed cells. The glyph painting call accounted for 373 of 847 samples in the updated single-letter run.
- The original paragraph workload alternates one and two lines at the top of the viewport. Each transition moves 568 × 360 × 3 = 613,440 bytes. In a separate updated run, 566 of 750 samples were in the overlap-safe row move in [surface.blood](../engine/bloodletter/paint/surface.blood). Keeping a contiguous ready-to-read frame makes those moves expensive. A 100× result would require completing the whole edit in 0.54 µs, over 1 TB/s just to move that many bytes.
- The CLI writes and synchronizes a 1,728,015-byte file. Median process CPU time was 1.760 ms before and 1.743 ms after, much smaller than elapsed time. Both builds preserve file replacement and durability. The run does not isolate individual sources of waiting. A separate comparison of 6, 16, 32 and 64 KiB strip budgets showed overlapping wall-time ranges. 16 KiB fits five rows and avoids the 300 write calls needed with two rows.

## Run the workloads against Ichor

The table above records the original Flint 0.2 run. These commands compare the 0.1 baseline with the current workspace. Run them from the repository root with Blood 0.0.22 and Python 3 on macOS. Only benchmark trusted builds.

```sh
python3 tools/compare.py benchmarks/baselines/Flint-0.1.0.zip > rerun.json
blood build headless.main --opt 3 -o ichor
base=$(mktemp -d)
unzip -q benchmarks/baselines/Flint-0.1.0.zip -d "$base"
(cd "$base/Flint" && blood build --opt 3 -o flint)
python3 tests/visual/compare_pixels.py "$base/Flint/flint" ./ichor
```

[The driver](../tools/driver.blood.in) performs 6,000 edits per trial on 1,024 paragraphs in 32 groups. It changes the first text node at 360 × 600. One workload alternates a short and a wrapping paragraph. The other alternates “A train” and “B train”. The timed region includes editing through a complete contiguous PPM in memory, sampling pixels every iteration. It excludes page loading, first layout, full-frame checksum verification, file output and presentation. [The baseline adapter](../tools/baseline.blood.in) uses the original retained layout, visible display list and full rasterization. It releases the previous result first. The new path borrows bytes from one persistent surface.

[The runner](../tools/compare.py) uses the same compiler, `--opt 3 --symbols`, and discards one warmup pair. It checks both states, per-iteration sample accumulators and the final image checksum. The end-to-end trial launches the real executable for the 960 × 600 edited example and waits for durable output and exit. All measured pairs matched and no commands failed. The machine had 10 cores and a one-minute load average of 3.61 at the start. These synthetic results do not predict full browser performance.

## Correctness

The release binaries agreed on 69 full PPM images and five rejected inputs in [the comparison corpus](../tests/visual/compare_pixels.py). Six consecutive frames from `--frames` also matched independent renders by the original binary. The 14 Blood tests passed in debug, release and AddressSanitizer builds. The live comparison ran 128 seeds of 35 consecutive edits each, covering hidden elements, backgrounds, clipped words, shrinkage and growth. The tests compare every output byte.

## Engineering decisions

- **Explain the number** separated the new bytes allocated per edit from peak RSS and required a fresh release baseline. The earlier standalone benchmark uses a different timing harness.
- **Smallest change** and **One home** kept both export modes on one glyph renderer and reused the existing layout algorithm for text measurement.
- **Named shape** made the layout and its complete pixel buffer private fields of one live surface. Callers borrow a frame until the next mutation.
- **Parent owns fan-out** kept the streaming writer and the independent pixel comparison in separate work directories until integration.
- **Test behavior** and **Prove on the artifact** led to byte comparisons on the packaged CLI, including a failed write and preservation of existing file modes.
- **Build the lever** produced the repeatable two-build comparison in the tools directory.

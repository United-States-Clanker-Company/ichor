# Performance

[The browser](#the-browser) covers Ichor as a whole. The rest covers Bloodletter.

## The browser

Measured on 27 December 2026 on an Apple M5 with 10 cores and 24 GB, macOS 27.3, against revision 1781d32. Both sides are release builds that differ from the shipped source only by a [trial](../tools/BrowserTrial.swift) compiled in. Trials alternate, and each waits until at least 55% of the CPU is idle, or gives up waiting after about a minute. Pages come from a loopback server that forbids caching.

### Targets

| Target | Result | Met |
|---|---:|---|
| Warm tab switch under 16 ms | 10.5 ms, p95 17.4 (120 switches, 3 trials) | Median only |
| Archived tab preview under 50 ms | 41.0 ms, p95 46.0, worst 48.5 (50 tabs, 5 trials) | Yes |
| Launch under 300 ms | 254 ms, worst 277 (5 trials) | Yes, with a warm disk cache |
| 1,000 archived tabs under 100 MiB more | 9 MiB more, 68.8 against 59.7 (5 trials) | Yes |
| Interface response under 8 ms | Palette key press 4.2 ms, collapsing tabs 7.1 ms | Median only |
| | Opening the palette 10.1 ms, closing a pane 10.1 ms, new tab 15 to 21 ms, splitting 18 ms | No |

- **The preview is a picture, not the page.** The page itself answers a click after 91.6 ms, p95 100.8, from the loopback server. A real site adds its own network time.
- **Launch** was timed from process start to the first committed frame, after earlier launches had filled the disk cache. A launch after a restart was not measured.
- **Response** is the time until Core Animation commits the finished change on the main thread. The display adds up to one refresh. Actions that miss 8 ms build new views in SwiftUI, and a sampled profile of tab switches spent most of its time in SwiftUI’s graph update, not in WebKit.

### Against the previous version

| Measure | Before | After | |
|---|---:|---:|---|
| 100 tabs, 75 s after opening, MiB | 2,248 (2,234–2,275) | 431 (405–457) | 81% less |
| Their CPU while idle, % of one core | 7.0 (6.3–7.7) | 1.0 (1.0–1.6) | 86% less |
| Their power while idle, mW | 7.5 (7.3–9.0) | 1.3 (0.8–1.5) | 83% less |
| 10 tabs, idle, MiB | 248 (247–263) | 303 (291–308) | **22% more** |
| 1 tab, MiB | 159 (159–174) | 186 (185–186) | **17% more** |
| After closing all tabs, MiB | 84 (83–90) | 94 (93–95) | **12% more** |
| New tab, ms | 30.3 (p95 54.9) | 18.7 (p95 26.8) | 38% faster |
| Warm switch, ms | 11.8 (p95 15.7) | 10.5 (p95 17.4) | No clear difference |
| Repeat navigation, ms | 63.4 (p95 68.2) | 68.4 (p95 77.7) | **5 ms slower** |
| First navigation, ms | 227 (144–246) | 217 (157–293) | No clear difference |
| Launch, ms | 261 (238–386) | 254 (247–277) | No clear difference |
| Scrolling, ms between frames | 17 (p95 18) | 17 (p95 18) | Same, worst gap 46 against 21 |

- **The saving comes from resting.** The policy keeps at most 12 hidden tabs live, so 100 tabs settle at 16 processes instead of 103. In the first seconds after opening 100 tabs, before the policy acts, Ichor uses about 7% more memory than before.
- **The cost of remembering.** A variant without page capture used about 60 MiB less with ten tabs. That is what reading each page for recall costs until its tab rests. Turning off **Remember pages I read** avoids it.
- **Navigation** gained three hooks: response policy, for downloads, and history and session saving. The 5 ms was not divided among them.
- Memory is `phys_footprint` summed over Ichor and every WebKit helper in its process group. Power is the energy macOS attributes to those processes over about six seconds. Neither covers the display or window server.
- The table mixes two runs. The 100-tab, ten-tab, one-tab, new tab and switch rows use three trials of the final code. The others use five trials taken before the last three changes, which touched tab rows, the start page picture and the capture script.

### Against other browsers

The same ten loopback pages, three trials each, in throwaway profiles.

| Browser | 1 tab, MiB | 10 tabs, idle, MiB | Idle CPU |
|---|---:|---:|---:|
| Ichor | 186 | 303 | 4.3% |
| Brave | 223 | 554 | 7.7% |
| Chrome | 335 | 645 | 3.9% |

Chrome and Brave were driven through their debugging port, so launch and switching were not compared. Safari was left out because it has no throwaway profile and would have mixed with real browsing. Arc is not installed.

### Not measured

Real websites, a cold disk, battery drain, hour-long sessions, and Instruments traces. 1,000 live tabs were not attempted, because the previous version would need more memory than this Mac has.

Run it with `python3 tools/compare-browser.py 1781d32 > .perf/browser.jsonl`. Add `--only settled` for one suite.

## Bloodletter

### Regression checks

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

## Document engine

[`measure.swift`](../tests/visual/document/measure.swift) times [`DocumentRenderer`](../apps/desktop/macOS/Reader/DocumentRenderer.swift) driving the sandboxed helper. Medians of 15 runs with minimum–maximum, release builds, Apple M5, macOS 27.3, one uncounted warmup. The machine was busy with other work (load average 111–120 on 10 cores), so helper CPU time is listed beside wall time. The viewport is 704 × 800 points at 2×.

| Work | 900 words, 73 lines | 11,500 words, 960 lines |
|---|---:|---:|
| Launch to first band, ms (target 50) | 14.7 (11.8–23.1) | 16.8 (14.7–19.4) |
| · validate in Swift | 0.3 | 2.6 |
| · launch, load 7 fonts, decode | 10.4 | 8.8 |
| · first layout | 0.3 | 1.8 |
| · first 1408 × 1600 band | 3.6 | 3.3 |
| Helper CPU to first band, ms | 11.7 (9.4–17.7) | 12.1 (10.3–14.1) |
| Relayout at another width, ms | 0.30 (0.20–0.70) | 1.67 (1.63–1.90) |
| Band after a jump, ms | 2.55 (1.98–6.03) | 2.17 (1.91–2.63) |
| Geometry for one screen, ms | 0.63 (0.46–1.24) | 0.44 (0.39–0.48) |
| PDF export, ms | 0.93 (0.78–1.52) | 6.12 (5.93–7.10) |
| PDF size, KiB | 20 | 110 |
| Helper peak RSS at first band, MiB | 10.3 (10.3–10.3) | 10.8 (10.8–10.8) |

**Launch is the limiter.** Starting and stopping the helper on empty input took 2.3 ms bare and 7.4 ms through `sandbox-exec`. `/usr/bin/true` took 1.7 and 7.0. Most of the rest is reading fonts and moving 6.4 MB of pixels through a pipe. Starting the helper before the page is extracted hides the launch. With the load average near 300 the same medians were 22.6 and 36.7 ms, with single runs up to 120 ms.

Five live pages passed through a rough extractor made documents of 3–64% of their HTML: MDN 11 of 316 KiB, Wikipedia 78 of 311, Python 53 of 114, the Go blog 17 of 44 and the Rust book 35 of 55. Ichor's own extractor will differ.

### Fidelity

[`compare.py`](../tests/visual/document/compare.py) renders the [36-document corpus](../tests/visual/document/corpus) in Bloodletter and in WebKit, with the same fonts and equivalent CSS. It compares where each line begins, where blocks and lines sit, and coverage in 8 × 8 point cells.

| Result | Documents |
|---|---:|
| Within limits | 29 |
| Different by design | 2 |
| Left to WebKit: missing characters or a 40-column table | 5 |

- Every line in the 29 begins at the same character, 1,440 lines in all. The largest block offset is 0.47 points and the largest line-edge difference 1.05. WebKit moves padded code to whole points, which accounts for the latter. Mean coverage differs by at most 0.004.
- `code-long` breaks a path after its slashes, as UAX #14 allows, where WebKit splits a word. `table-digest` breaks a 128-digit word that WebKit lets overflow the page.
- The limits are 99% of line starts, 0.6 points per block, 1.25 points per edge and 0.006 mean coverage. They sit just above the worst accepted result, so a new difference fails.

[`wpt.py`](../tests/visual/document/wpt.py) reads 1,230 tests in seven `css/css-text` directories of web-platform-tests at `4ad746aa`. It can express 243 of them, as 355 line-breaking cases that run in `blood test`. All 243 pass. The other 987 are unsupported, mostly because they need another font, script, a missing CSS property or a picture as reference. None of the 395 `css-tables` tests can be expressed, since they depend on CSS widths, borders or script. Table layout is checked against WebKit instead. [`check_fonts.py`](../tests/visual/document/check_fonts.py) matches fontTools on 4,778 advances and 7,553 kerning pairs in 68 web-platform-tests fonts.

### Hostile input

[`fuzz.py`](../tests/visual/document/fuzz.py) damages fonts, documents, settings, pictures and frames from a seed. 9,000 cases produced replies or clean refusals, with no trap, hang or process above 44 MiB. `tools/check.sh` repeats 300. Documents built to reach each limit lay out in under 0.2 seconds and use less than 100 MiB.

```sh
python3 tests/integration/test_reader.py READER            # protocol, goldens, sandbox, Swift client
python3 tests/integration/test_reader.py READER --record   # after an intended visual change
python3 tests/visual/document/fuzz.py READER 1 1500
python3 tests/visual/document/compare.py READER WEBKIT OUT  # needs Pillow and NumPy
```

Build `READER` with `blood build reader.main --opt 3 -o READER` and `WEBKIT` with `swiftc -O tests/visual/document/webkit.swift -o WEBKIT`.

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

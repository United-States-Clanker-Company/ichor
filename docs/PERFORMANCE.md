# Performance

[The browser](#the-browser) covers Ichor as a whole. The rest covers Bloodletter.

## The browser

The independent Mac build and both mobile editions use the shared Metal
renderer. Use the current [measurement procedure](#apple-measurement-procedure)
when comparing changes to these apps.

### Apple measurement procedure

Build the desktop bundle, then run
`python3 tools/compare-browser.py c75d08d --trials 3` to alternate the
pre-extraction and working builds. The browser trial creates its own
temporary libraries. Measure against the same local pages and build
configuration on an otherwise idle host.

Run `tools/check-ios.sh --release --test Performance` for the scrolling,
Reader, rotation and backgrounding workload on a fresh simulator. Each
result directory contains the raw events in `timings.json` and the report in
`summary.json`. Timing starts at app delegate initialization. Submission,
command completion and physical presentation are different events. The
intervals measure submission or scroll delegate callbacks. Memory samples
cover the app process. Byte counts cover the Metal buffers and textures
Ichor creates, excluding borrowed video frames and drawables. Weak references
track the lifetime of artwork textures, including the borrowed frames.
Simulator readings cannot establish battery life, physical display rate or
GPU memory limits on a phone.

### Choosing the Apple hosts

The simulator comparisons below used an Apple M5 with 24 GB, macOS
27.3 and iOS 27.3 Simulator. Other work shared the host. They guided
implementation choices and do not set device performance targets.

On an iPhone 17 simulator, the same scene and renderer ran on a
`UIView` backed by `CAMetalLayer`, then an explicitly drawn `MTKView`,
then in reverse order. Each run warmed up for 15 draws and measured
120 more. Both produced zero draws at rest. The 95th percentile draw
times were 734 and 665 µs for the layer and 707 and 704 µs for the view.
Neither had a consistent speed advantage. The layer shares submission
and drawable handling with the Mac host and lets UIKit own scheduling.

An optimized Mac comparison used the same renderer and a 1,150 × 710
point window with Etching next to a loopback article. Earlier code
invalidated both panes at display refresh. Invalidating just the
backdrop for each new video frame changed median submissions from
59.96 to 19.81 per second, matching the 20 fps source. App CPU fell
from 5.57% to 1.87% of one core across three 1.6-second samples.
The static article alone submitted zero frames in both runs. These
figures exclude video decoder and GPU time.

### First frame and artwork lifetime

These trials used the iPhone 17 Pro Max simulator and optimized builds.
Each observation reinstalled the app in an empty container. The variants
rotated order. OS and driver caches persisted. Times below start at app
delegate initialization and end when the first frame containing artwork
was submitted. They exclude process creation, display latency and any
work remaining before the app responds to input.

| Median milliseconds | Standard | Experimental |
|---|---:|---:|
| Compile on first use | 650 | 658 |
| Start compiling while the library opens | 591 | 615 |
| Also show the small preview immediately | 552 | 571 |

Four runs per cell. The full still followed the preview by about 74 ms.
Generating a 512-pixel preview from the original image at run time cost
11.7 ms in a separate Mac decode test. Loading the same size from the
bundle took 1.31 ms. The packaging step derives it from the original.

A second comparison isolated shader compilation. Across three fresh
installs per variant, packaging a compiled Metal library cut median time
to that frame from 594 to 201 ms in the standard build and from 611 to
209 ms in Experimental. The first standard run with the compiled library
took 445 ms. Loading the library itself took a median 0.6 ms, down from
492 and 514 ms. Creating the three pipelines then accounted for most
of the remaining startup time. Standalone builds can still compile the
same source at run time.

A Reader GPU capture after leaving Start showed six 1,664 × 1,248 video
surfaces even after the renderer flushed its shared texture cache. The
simulator observed seven surviving textures without capture. Moving the
cache to the player lifetime reduced both counts to zero. The check
observes live texture objects at rest and after background cleanup.
Capture file size and virtual address mappings do not measure physical
GPU memory.

The 9.05-second Etching film contains 181 frames. Two 20.8-second
runs per variant on the same simulator covered four loop boundaries.
With one video output attached as the current player item changed, the
longest submission interval near each boundary was 150–201 ms. Preparing
outputs on the queued replicas brought that to 101–102 ms. Sampling at
the display link timestamp brought it to 51–53 ms. The next display
target can fall beyond the end of the current item. The final two runs
averaged 20.0 submissions per second after warmup. These times describe
CPU submissions on the simulator.

### Releasing the movie

After repeated trips through Start, neither app retained an AVQueuePlayer
at rest, but memory graphs showed more Core Media timebases on every trip.
In an isolated comparison, each player ran for 250 ms with the same clip.
Each process created 12 players. The table counts remaining timebases
one second after the last release. Each looper had three replicas.

| Cleanup | Mac | iPhone 17 Pro Max simulator |
|---|---:|---:|
| Pause, disable looping, clear queue | 174 | 144 |
| Release looper before clearing queue | 172 | 144 |
| Leave cleanup to object destruction | 179 | 110 |
| Attach only to the playing item, clear queue | 60 | 48 |
| Detach every output before clearing queue | 0 | 0 |

The last approach preserves decoding ahead of the loop boundary. The
[playback test](../apple/Tests/IchorUITests/EtchingTests.swift) checks
for a decoded frame, one output on each replica, removal of every
output at stop and release of the movie. The test uses the public
player interface and does not depend on a system class name.

### Repeated tab closure

On an iPhone 17 Pro Max simulator each loop opened a local article in
Reader and swiped the tab closed, once in regular browsing and once in
private browsing. The trial then switched to a second workspace and
back. We took five memory graphs of each Release app while it showed
the same local index page. Values are the app's physical footprint in
MiB. WebKit content processes are outside this measurement.

| Live engine | Start | 2 loops | 6 | 10 | 20 | Peak |
|---|---:|---:|---:|---:|---:|---:|
| WebKit | 41.43 | 51.50 | 51.68 | 51.71 | 51.75 | 125.44 |
| Bloodletter | 47.02 | 48.47 | 49.55 | 49.36 | 49.38 | 120.18 |

All ten graphs had one live page and no Reader page, presented sheet or
movie timebase. The visible index matched pixel for pixel within each
app. Measuring an attached stack view for the form on that page had
left 12 extra Auto Layout observations per loop in the experimental
app. Measuring the native controls directly kept the count at 68.

Some allocations remain unexplained. The leaks tool reported 56 blocks
in the standard app and 52 in the experimental app, all 32 bytes, at
every checkpoint. Standard also accumulated 40 WebKit history items.
A separate UIKit app that created 80 nonpersistent web views and
verified each view's release still held 80 history items. Repeated
system keyboard and sheet transitions also grew UIKit caches in
isolated controls. These tests cover 40 closures in one simulator
process per edition. Device measurements and longer runs remain open.

### Mobile reading and restoration

The following optimized iPhone 17 Pro Max simulator runs used the same
loopback article. Each run exercised four live swipes, eight Reader
swipes, four returns to Reader, four orientation changes and three
background transitions. Each edition submitted 1,187 frames during
the Reader scrolling interval. Both reused the document layout and
submitted zero new glyph masks during that interval. One earlier run
uploaded a single additional mask in the moving domain label. The toolbar
now moves the entire line by device pixels, preserving glyph positions
within the line.

| Measurement | Standard | Experimental |
|---|---:|---:|
| Reader submission interval, p95 | 17.42 ms | 17.31 ms |
| Reader CPU draw time while scrolling, p95 | 0.302 ms | 0.335 ms |
| Layout and geometry, median of nine | 8.66 ms | 8.10 ms |
| Idle intervals with no submissions or uploads | 11 of 11 | 9 of 9 |
| Idle app CPU, median share of one core | 0.13% | 0.06% |
| Peak sampled resident memory | 479.7 MiB | 468.1 MiB |
| Peak sampled physical footprint | 65.8 MiB | 62.3 MiB |
| Tracked texture bytes during the first Reader scroll | 4.9 MiB | 5.1 MiB |

The app samples memory at phase boundaries. The simulator reported
zero for Metal’s device allocation counter. Texture sizes come from
dimensions and pixel formats, without padding. Resident memory includes
shared mappings. Separate web processes and the system compositor are
outside these app samples. A background sweep reduced the first sampled
footprint from 49.1 to 48.0 MiB in standard Ichor and 35.8 to 34.6 MiB
in Experimental. The selected document stayed open. The second sweep
left both footprints unchanged at 0.1 MiB precision.

The separate `ProcessLaunch` test starts a fresh process with warm OS
caches four times. XCTest measured median launch times of 1.24 s and
1.25 s, and responsive first frames at 1.44 s and 1.46 s respectively.
The launch harness includes work outside the in-app timer.

### Pictures in articles

On the M5, the optimized Mac reader loaded a dozen 768 × 512 JPEGs from
loopback with a 45 ms delay per response. Median time through RGB decode
was 739 ms with serial requests, 392 ms in pairs, 344 ms with two requests
kept in flight, 244 ms with three and 190 ms with four. Each measurement
used seven fresh processes in shuffled order. All variants had to return
the same 12 picture IDs, dimensions and byte counts in order.

The shared loader keeps at most four requests or completed files waiting
for decode. It releases each slot after processing the image. A second set
of seven runs compared it directly with the original loader.

| Workload | Serial | Four slots |
|---|---:|---:|
| One image, no delay | 9.47 ms | 9.34 ms |
| 12 images, 45 ms each | 697 ms | 195 ms |
| 12 images, 15–220 ms each | 748 ms | 423 ms |
| 35 images, no delay | 129 ms | 106 ms |

With eight 11.3 MiB responses and a 20 ms delay, median peak process
residency over five runs was 138 MiB for serial and 107 MiB with four
slots. These were 340,560-byte test JPEGs padded after the image data
to stress the download path. The numbers exclude layout, Metal and the
rest of the browser. They do not predict memory usage on iPhone.

### Moving browser controls

Run `python3 -B tests/ios/run.py --device tablet --test ToolbarMotion`.
The loopback page moves under the app's toolbar. The test scrolls both
ways three times, checks the visible address and restored controls,
then measures the final second before leaving the foreground.

Resizing the Metal surface with a bounds animation stretched the domain
and briefly squeezed the buttons. The current toolbar keeps its drawable
size fixed and updates geometry and touch targets together. A display
link runs for the transition and stops at either endpoint.

The following Debug measurements use the standard app on the 11-inch
iPad Pro simulator with Metal validation off. Each row covers all six
transitions. Draw time includes composition, waiting for the drawable
and CPU encoding. It excludes Core Animation compositing.

| Approach | Metal draws | Median draw | Median total draw time per transition | 95th percentile WebKit scroll callback gap |
| --- | ---: | ---: | ---: | ---: |
| Animated surface bounds | 6 | 1.753 ms | 1.753 ms | 16.83 ms |
| Fixed surface, moving controls | 85 | 0.206 ms | 2.868 ms | 16.86 ms |

The extra work keeps text the same size and position relative to the
address hit area. Both runs stopped drawing at rest. A screen recording
of a separate run confirmed the change frame by frame.

We also compared the same long WKWebView article with the toolbar
hidden, held open and allowed to contract. These Release trials used an
iPhone 17 simulator on iOS 27.3, with validation off. We ran all six
orders of the three conditions. Each launch used ten alternating drags
of 327 points at 560 points per second. The measurement window started
at pan recognition and ended 250 ms after release, about 1.03 s in all.

| Toolbar | Drags | Median app CPU per drag | Median Metal draws | Median draw time per drag | Median GPU time per drag | p95 scroll callback gap |
|---|---:|---:|---:|---:|---:|---:|
| Hidden | 60 | 109.09 ms | 0 | 0 | 0 | 33.21 ms |
| Held open | 60 | 119.59 ms | 0 | 0 | 0 | 17.28 ms |
| Moving | 60 | 124.98 ms | 15 | 5.13 ms | 3.02 ms | 17.28 ms |

Pairing each set of three launch medians gave 6.03 ms of additional app
CPU per drag for moving controls over fixed controls. The six differences
ranged from −1.34 to 19.37 ms. All 180 drags reused the existing glyph
masks. No toolbar frames arrived between 500 and 1,200 ms after the
last sample. Callback gaps exclude the final stationary finger hold.
Their median was about 16.7 ms in each condition. The app CPU counter
excludes the web content and display compositor processes. Instruments
could trace presentation requests on this simulator but had no display
compositor intervals or Animation Hitches support. The callback timings
cannot establish display smoothness, battery use or a hardware frame rate.

### Large collections

Run `python3 -B tests/ios/run.py --device tablet --product standard
--test LargeCollection`. The 11-inch iPad Pro simulator starts with a
selected Start page and 1,000 archived tabs. Five drags precede a
search and activation. The runner checks that only the requested
archived page loads. These ranges cover two Debug runs per layout with
Metal validation. Draw time sums the list's host work during the drags,
including waits for drawables. Footprint is the peak sampled process
footprint across the test.

| Drawing strategy | Submissions | Draw time | Footprint |
| --- | ---: | ---: | ---: |
| Redraw the entire visible list on scroll | 693–695 | 808–844 ms | 85–89 MB |
| Attach a surface as each cell enters display | 207–224 | 191 ms | 145–146 MB |
| Attach surfaces to visible cells after layout | 79–80 | 60–67 ms | 85–90 MB |

UIKit can request many intermediate cells as it resolves offsets.
Attaching Metal surfaces after layout avoided their allocations and
kept labels attached to the moving cells during swipe and reorder.
The 95th percentile scroll callback gap stayed near 33 ms in all three
versions. The improvement measured here is reduced work per gesture.

In a separate Release comparison on the iPhone 17 Pro Max simulator,
recycling a row sometimes put the address action in the open tab’s
position for a frame. Presenting row pixels with the layer transaction
prevented that swap across nine recorded entries. Five drags through
the same 1,001 tabs took 77–79 row submissions per run. Across three
runs per method, median per-row host time rose from 0.43 to 1.02 ms
and the median 95th percentile scroll callback gap stayed at 17.27 ms.
The row renderer waits for scheduling. This cost applies only to
list cells. Other surfaces keep asynchronous presentation.

Two paired trials typed a loopback address nine times while another tab
from that site was open. Keeping the same tab matches and redrawing only
the changing action reduced row submissions from 724 and 728 to 334 and
335. Total time in the row renderer went from 511 and 536 ms to 368 and
349 ms. Both pairs used synchronized presentation. The
`AddressWithOpenTab` UI test checks the position of the action, wrapping
and navigation as matches change.

An optimized Swift test isolated the cost of changing the shared
session on the main actor, with no web pages or disk writes. Inserting
1,000 background tabs into a session with 20 groups took a median
23.60 s in the first extraction and 29.87 ms after removing redundant
sorting and per-property observation, with five runs each. Selecting
the previous tab 30 times took 2,090 ms initially and 6.28 ms after
resolving the focused tab once per selection, with three runs each.

### HTML extraction

We measured an optimized Mac reader helper with synthetic local HTML,
including both the article and full-page JSON in the reply. Each case
used six alternating pairs of helper launches, one warm-up and three
timed exchanges per launch. Indexing label associations during form
discovery removed a scan of the whole tree for each control ID.
All paired replies were byte-identical.

| Page | Median with repeated scans | Median with an index |
|---|---:|---:|
| 3,200 anchors with IDs | 25.54 ms | 3.53 ms |
| 3,200 labelled fields | 31.74 ms | 3.33 ms |
| 800 articles | 1.11 ms | 1.10 ms |
| 200 ordinary links | 0.21 ms | 0.20 ms |

Using a 3,750-character directory with 3,200 relative links produced
a 37,635,466-byte reply from 112,999 bytes of HTML. Swift would reject
it above 32 MiB. Charging expanded references while extracting each
document reduced peak helper RSS on that fixture from 118.3 MiB to
10.5 MiB. The engine now returns a limit error before serializing the
oversized document. The [transport test](../tests/ffi/compare.py)
reuses the same session for a valid form after that refusal.

### Mac before and after extraction

We used the same [trial](../tools/BrowserTrial.swift) and separate
optimized app bundles for revision `c75d08d` and the shared build. Eight
workloads ran three times per build on the M5 Mac. We reversed the order
on the second pass. At least 70% of host CPU time was idle in the second
before each launch. Only the loopback server supplied pages.

| Measurement | Samples per build | Original median | Shared median | Original p95 | Shared p95 |
|---|---:|---:|---:|---:|---:|
| Process start to first forced commit, ms | 24 | 215.42 | 214.87 | 235.22 | 226.82 |
| Repeat navigation to 800 articles, ms | 30 | 99.65 | 86.93 | 106.47 | 114.35 |
| Force a blank tab frame, ms | 660 | 2.64 | 16.11 | 11.04 | 16.59 |
| Same tab through its first local page, ms | 660 | 50.03 | 33.32 | 66.44 | 35.66 |
| Switch live tabs, ms | 120 | 2.70 | 2.75 | 5.21 | 3.10 |
| Wake an archived tab, ms | 30 | 66.65 | 33.23 | 83.53 | 33.91 |
| Open palette, ms | 72 | 17.78 | 13.50 | 33.50 | 22.16 |
| Type in palette, ms | 288 | 17.29 | 4.47 | 33.47 | 28.82 |
| Remove a split, ms | 72 | 24.18 | 12.23 | 33.46 | 32.76 |
| Gap between scroll submissions, ms | 720 | 10.66 | 6.77 | 16.55 | 11.04 |
| Scroll CPU encoding, µs | 720 | 253.56 | 102.96 | 312.71 | 121.17 |
| Scroll GPU execution, µs | 720 | 227.12 | 224.48 | 234.50 | 230.63 |

The driver forces a draw after each change and waits for the main loop
to reach its next idle boundary. It excludes display latency. In the
back-to-back tab workload, the blank frame spent longer waiting in
`CAMetalLayer.nextDrawable()`. A timing probe put tab creation itself
near 0.1 ms. The full open finished earlier in the shared build. The
next section measures ordinary input without these forced draws.

An additional 20 trials per condition used `--only thousand,empty`.
The first shared version took 228.87 ms to start with 1,000 archived
tabs, compared with 221.06 ms for the original. Each tab held five
addresses. Validating the 5,000 host names took 6.71 ms in isolation.
A single pass over ordinary ASCII labels brought this to 0.74 ms.
IPv6 and decoded Unicode still use the original checks. In the repeated
browser trial, median launch with 1,000 tabs was 221.50 ms for the
original and 217.58 ms for the shared build. Empty libraries took
213.64 and 211.80 ms. These are new processes with warm system caches.

The original Mac sometimes displayed corrupt glyphs after switching
pages. Scrolling it reported zero atlas uploads. The shared renderer
uploaded 26 newly visible masks in each first pass. Scrolling back and
forward over the same range uploaded zero in all trials. Both builds
submitted zero frames during each static one-second interval.

For 100 tabs, median physical footprint across the browser and helpers
was 520.47 MiB before extraction and 509.53 MiB after. After five idle
seconds it was 477.77 and 466.95 MiB. A separate trial let tabs rest for
75 seconds. Each build then had 14 processes. Footprint varied with the
sample time. It was 121.88 and 121.75 MiB at 75 seconds and 112.91 and
119.52 MiB at 80 seconds. CPU use over those five seconds was 0.23% and
0.07% of one core. Each memory figure has only three runs per build.

### Reading positions during navigation and scrolling

During extraction, some first visits to the 800-article page stalled
after the first Metal submission. The navigation test waits for the
main loop and forces a second submission. The wait exposed work that
also delayed the next input. Recall was building 1,600 passage anchors
on the main actor. In a separate optimized comparison, normalizing their
first lines took a median 22.84 ms with a regular expression and 3.05 ms
with a character scan. The scan now runs away from the main actor and
checks for cancellation. It produced the same bytes in 25,725 comparisons
including combining marks and whitespace at the truncation boundary.

Two instrumented builds each loaded 42 pages in 14 processes. Median
time to submit the first page frame was 90.44 and 90.72 ms. The 95th
percentile time from the page completion callback to the forced frame
fell from 30.03 to 1.88 ms.

The Mac live page also used to walk the document on every scroll
event to find the top paragraph. It now resolves that paragraph when
the host asks for a reading position or a failed reflow would discard
the layout. In six alternating trials per build the median cost of
changing the offset and invalidating the view fell from 554 to 110 µs
over 2,880 events per build. Reading the position itself took 442 and
505 µs respectively. The 300 sampled fractions and anchors matched.
These are CPU timings on the Mac.

### Mac redraw scheduling

An optimized, instrumented build on the 60 Hz Mac display compared six
ways to schedule the next draw. Each variant ran three times in rotating
order with the same loopback pages. The trial measured ordinary input
without forcing a draw, then checked the submitted pane geometry after
20 sidebar toggles. Scroll events arrived at 60 Hz for two seconds and
120 Hz for another two seconds. The app submitted no frames during the
one-second static intervals.

| Scheduling after input | Ordinary new tab, median ms | Sidebar change, median ms | 60 Hz input, draws/s | 60 Hz input to submission, median ms |
|---|---:|---:|---:|---:|
| Main queue, one outstanding request | 2.31 | 0.68 | 60 | 1.59 |
| End of run loop | 2.33 | 0.70 | 60 | 1.55 |
| Wait one refresh interval since the last draw | 2.32 | 1.98 | 53 | 10.43 |
| Wait half an interval | 2.36 | 0.72 | 60 | 1.56 |
| Wait one interval outside animation | 2.32 | 2.04 | 54 | 10.02 |
| Wait for the next display tick after a recent draw | 2.32 | 9.00 | 59 | 8.23 |

The direct main-queue request also submitted 120 draws/s during the
120 Hz stream. The half-interval timer submitted 98 and increased median
input to submission time from 1.58 to 5.98 ms. The screen can display
only 60 of those frames each second. Ichor keeps the main-queue request
for input and uses the display link for animation.

## Historical desktop measurements

The following comparisons predate the Mac migration away from SwiftUI and
WebKit. They describe the earlier builds only.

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

The original driver at that revision used `1781d32` as its comparison point.
The current trial measures the Metal application.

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

Allocation counts exclude memory already held by the live surface. Peak RSS, reflow time and CLI latency are diagnostics. The one-shot CLI uses a streaming writer. On Mac the local file renderer launches a helper per render. Live pages and Reader keep their own document sessions across reflows. None of these paths perform the warm edits measured here.

## Document engine

[`measure.swift`](../tests/visual/document/measure.swift) times [`DocumentRenderer`](../apple/Sources/IchorReader/DocumentRenderer.swift) driving the sandboxed helper. Medians of 15 runs with minimum–maximum, release builds, Apple M5, macOS 27.3, one uncounted warmup. The machine was busy with other work (load average 111–120 on 10 cores), so helper CPU time is listed beside wall time. The viewport is 704 × 800 points at 2×.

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

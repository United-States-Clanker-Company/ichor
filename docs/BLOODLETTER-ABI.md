# Bloodletter on Apple platforms

Both transports call the same [reader session](../packages/reader-session/session.blood).
It owns one document, its fonts, decoded pictures, layout and CPU glyph cache. It
has no system capabilities. The engine in `engine/bloodletter` still builds on
its own. The Apple host supplies all data, including HTML and pictures.

The Mac browser launches `apps/reader` under its existing deny-by-default
sandbox. Each pipe frame has a big-endian 32-bit payload length, one kind byte
and that many bytes. A broken frame terminates the helper. The host can kill
a slow or broken process. Both iOS targets link `packages/reader-ffi` and call
it from [NativeSession](../apple/Sources/IchorReader/NativeSession.swift).
The macOS static library is for comparison tests only.

## Build and verify

Use an Apple silicon Mac, the Blood version in `workspace.blood`, and Xcode
with the iOS SDK. Run these commands at the repository root.

```sh
export PATH="$HOME/.blood/bin:$PATH"
blood guide ffi
tools/build-bloodletter.sh ios-arm64
tools/build-bloodletter.sh ios-sim-arm64
tools/build-bloodletter.sh macos
tests/ffi/run.sh
tools/build-desktop.sh
MTL_DEBUG_LAYER=1 swift test --package-path apple -j 2 --filter 'Ichor(Reader|Metal)Tests'
xcrun simctl list devices booted
ICHOR_READER_PROFILE=1 tests/ffi/run.sh "$BOOTED_SIMULATOR_UDID"
```

Set `BOOTED_SIMULATOR_UDID` to a booted arm64 iOS simulator from that list.
The build script also accepts `all` or the Xcode `PLATFORM_NAME`. Each build
produces `.build/bloodletter/<sdk>/libBloodletter.a` and a compiler-generated
`Bloodletter.h`. The SDK names are `iphoneos`, `iphonesimulator` and `macosx`.
Clang checks the [Swift import declarations](../apple/Sources/CBloodletter/include/Bloodletter.h)
against that header before installing either output. The two arm64 iOS
archives target different platforms and must stay separate.

Each archive build uses a temporary Blood compiler store because an existing
store's edit history can change generated private symbols. The build discards
the store and preserves the output timestamps when the bytes are unchanged.

Blood 0.0.22 emits Darwin wait and wake references that would import private
OS routines. [AppleWait.c](../packages/reader-ffi/AppleWait.c) resolves those
two references inside the iOS archive. It uses the public `os_sync` address
operations on iOS 17.4 and later and a pthread condition variable on earlier
iOS 17 releases. Recheck these call forms when changing compilers. The test
links both iOS slices and rejects unresolved `__ulock_wait` and `__ulock_wake`
imports. This addresses a specific [public API requirement under App Review
Guideline 2.5.1](https://developer.apple.com/app-store/review/guidelines/#software-requirements).
It establishes no entitlement or App Store eligibility.

## Call contract

Use one serial owner per session. Each synchronous sequence on a foreign
thread starts with `blood_thread_enter()` returning zero and ends with
`blood_thread_leave()` on that thread. After each exported call, check
`blood_last_trap_code()` immediately on the same thread. A trapped call
returns zero. Discard its outputs and end the session.

1. `ichor_reader_create()` returns a nonzero, generation-checked handle. Zero
   indicates failure, including exhaustion of the runtime's handle table.
2. `ichor_reader_request(handle, kind, input, count, &length)` borrows the
   caller's immutable bytes until return. It stores one reply in the session,
   returns the reply kind and writes its exact payload length. The length
   pointer must be writable and disjoint from the input.
3. `ichor_reader_copy(handle, output, length)` writes into an exclusively
   borrowed, exactly sized caller allocation. A return value of one consumes
   the reply. The caller owns the copy. A wrong size leaves the reply pending.
   Copy even a zero-length acknowledgement. A null slice is valid only at
   length zero.
4. `ichor_reader_destroy(handle)` returns one on success, releasing the
   session and any unread reply. Destroy only after the last in-flight call.
   A retired handle cannot name its replacement.

No borrowed pointer survives a call. An exclusive lease rejects stale or
concurrent access with zero. A new request also returns zero while a reply is
pending. Ordinary input errors use a nonzero `E` reply carrying a JSON
`code` and `reason`. The session may recover, for example by requesting a
smaller range after a size refusal.

| Kind | Request payload | Reply |
| --- | --- | --- |
| F | Role byte and up to 8 MiB of font data | K |
| I | Three big-endian 32-bit values for id, width and height, followed by RGB bytes. The engine allows 128 MiB total. | K |
| D | PageDocument v1 JSON up to 4 MiB | K |
| H | Big-endian 32-bit URL length, up to 4096 URL bytes and 4 MiB of HTML | H, up to 32 MiB of extracted JSON |
| L | Style JSON up to 4096 bytes | M, layout summary |
| B | Big-endian 32-bit first row and row count | P, RGB band |
| G | Same range as B | T, text geometry |
| S | Same range as B or count zero for the entire document | S, BLSC v1 scene |
| X | Sheet JSON up to 4096 bytes | X, PDF |

The iOS queue allows 64 outstanding calls and 64 MiB of outstanding input
per session. Its largest permitted reply copy is 64 MiB, including PDFs.
Individual operations have lower limits. Closing rejects new calls, drops
queued work and discards results of work in progress. Swift cancellation is
checked before submission and after the reply. A native call already inside
Blood runs to completion. These checks bound transport buffers. They cannot
isolate a process crash, preempt a running native call or guarantee that the
engine's working set fits under the OS memory limit.

HTML can repeat one long base address across many short links.
Bloodletter allows 4 MiB of resolved link and picture URLs per document.
It charges each retained span and image before copying the URL. The
article and full page have separate budgets. Exceeding either budget
returns a limit error. The caller can use the same session again.

## Layout and presentation

Every successful layout invalidates the previous revision. Its first scene
carries a complete mask set, so a superseded layout can be discarded before
it reaches the GPU. Later range requests in that layout use deltas. A range
client must retain prior coverage for that epoch or ask for a fresh layout.
Both apps retain the first whole scene and scroll it locally. If Bloodletter
recycles mask IDs while building one scene, the session retries with empty
ink. A second overflow returns a limit error.

The shared scene decoder checks bounds before each unaligned read, owns its
mask bytes and indexes short runs of glyphs without changing paint order.
Only visible glyphs and a 128-pixel margin need Metal uploads. Each batch
keeps the texture it sampled. If the atlas fills partway through a frame,
earlier commands stay valid and subsequent glyphs can use a new texture.

The [Mac Reader tests](../apple/Tests/IchorReaderTests) use the helper and
fonts in `.build/Ichor.app`. Set `ICHOR_APP_BUNDLE` to test a different build.
The [renderer tests](../apple/Tests/IchorMetalTests) retain one glyph
across seven atlas rollovers and check that unused textures are released.
Reader tests verify nested selections and reflow. They compare wrapped
highlights against Bloodletter CPU bands drawn on the
expected background colors. This preserves an independent check of ink,
link underlines, inline code and antialiasing without storing new pixel
baselines. They also check picture outlines, clipping, retained scrolling
and upload counts as marks change.

The host-only test compares the native ABI with the helper and the existing
CPU goldens, exercises stale handles, malformed and oversized requests,
concurrent calls, traps, exhausted handles and 300 seeded malformed inputs.
The simulator run adds the real iOS library and compares Mac and simulator
Metal output with API Validation enabled. It checks three viewports per
supported document against CPU pixels with a one-channel-unit tolerance,
then requires identical aggregate GPU pixel digests. It also checks expected
font and table refusals, links, carets, images, cancellations, PDF and both
cache rollover paths.

With `ICHOR_READER_PROFILE=1`, a separate run reports layout, scene generation,
initial uploads and warm CPU command preparation. It advances 16 device
pixels per viewport for 1,024 iterations at 390 points and 3× scale and omits
the first 24 from the warm percentiles. A fresh simulator process also logs
memory while it opens, lays out and closes 500 sessions. These measurements
cover work before GPU execution and presentation. Physical-device frame
pacing requires separate measurement.

### Why drawing is indexed

In five alternating release runs on an Apple M5 with Xcode 27.3 and the
iOS 27.3 simulator, lazy uploads alone fixed the missing glyphs, but scanning
the entire document still doubled the work on the longer article. The table
shows medians of the per-run warm percentiles in microseconds.

| Command preparation | 4,131 glyphs p50 / p95 | 53,976 glyphs p50 / p95 |
| --- | ---: | ---: |
| Eager upload and full scan | 58 / 63 | 114 / 121 |
| Visible uploads and full scan | 58 / 68 | 115 / 164 |
| Visible uploads and 128-glyph runs | 53 / 64 | 55 / 97 |
| Runs and one atlas lookup per visible mask | 43 / 70 | 42 / 80 |

On the long article, first-viewport uploads fell from 332 to 153. Preparing
that viewport took 6.2 ms with the final approach and 11.7 ms with eager
uploads. The shorter article's warm p95 increased by about 7 microseconds.

# Feature: Start page & animated etching backdrop

## What it is

Every new or empty tab shows the Etching start page (`ichor://start`) with
the looping moonlit pass animation (`Pass.mp4`) layered over `Pass.jpg`,
the Grenze Gotisch wordmark, search button (`⌘L`), file opener, and sample
pages (or recently read pages). Playback is muted, does not prevent display
sleep, pauses when hidden or navigated away, and falls back to `Pass.jpg`
under Reduce Motion or playback failure.

## How a user reaches it

1. Launch Ichor with an empty session (or press `⌘T` to open a new tab).
2. Press `⌘D` to open a split pane showing a second start page.
3. Navigate to a website via `⌘L` and observe playback pause; press `⌘T` to
   return to an animated start page.

## How the harness drives it

- Live runtime and screenshot proof:
  ```sh
  .agents/skills/verify-ichor/verify.py startpage --out .build/verify-ichor/<run-id>
  ```
- Bundle asset & 4:3 aspect-ratio parity check:
  `tests/integration/DesktopTests.swift` (`checkArtwork(in:)`), run via
  `tools/check-desktop.sh`.
- Reduced-motion, occlusion, multi-window, and failure state rules:
  `tests/unit/BrowserTests.swift` (`etching()`), run via `tests/unit/run.sh`.

## Observable end state

- `.build/verify-ichor/<run-id>/report.json` shows:
  - `start_initial`: `hasPlayer=true`, `isPlaying=true`, `layerCount=1`,
    `readyCount=1`, `visibleCount=1`, `muted=true`, `preventsSleep=false`.
  - `start_after_1600ms`: `time` advanced beyond `start_initial.time`.
  - `split_two_startpages`: `layerCount=2`, `readyCount=2`, `visibleCount=2`.
  - `navigated_away`: `isPlaying=false`, `layerCount=0`.
  - `resumed_new_tab`: `isPlaying=true`, `layerCount=1`, `readyCount=1`,
    `visibleCount=1`.
- `start_initial.png` and `start_after_1600ms.png` are visually crisp and
  differ in pixels (bats and mist move across the valley).

## Gotchas

- `Pass.mp4` lives in `apps/desktop/macOS/Artwork/Etching/Pass.mp4` and is
  copied into `.build/Ichor.app/Contents/Resources/Pass.mp4` by
  `tools/build-desktop.sh`. Always rebuild after changing artwork.
- If the macOS host has System Settings → Accessibility → Display → Reduce
  Motion enabled globally, `StartPage` intentionally stays on static
  `Pass.jpg` and the animation probe will observe `.still` instead of
  `.playing`.

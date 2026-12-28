# Feature: Bloodletter reader, PDF export & offline copies

## What it is

Pressing `⇧⌘R` renders extracted article content in Bloodletter inside a
sandboxed helper (`BloodletterReader`), supports in-reader find (`⌘F`),
zoom (`⌘=` / `⌘0`), deterministic PDF export (`⌘E`), and saving offline
copies (`⇧⌘S`) that reopen even when the original site is offline. Scripts
Bloodletter's bundled fonts do not cover (such as CJK) fall back to WebKit.

## How a user reaches it

1. Open an article page.
2. Press `⇧⌘R` to enter Reader mode, `⌘F` to search, `⌘=` / `⌘0` to
   zoom, `⌘E` to export PDF, and `⇧⌘S` to save an offline copy.
3. Open a CJK article and press `⇧⌘R` to observe the WebKit fallback.

## How the harness drives it

```sh
.agents/skills/verify-ichor/verify.py ui -k reader --out .build/verify-ichor/<run-id>
python3 -B tests/integration/test_reader.py .build/Ichor.app/Contents/MacOS/BloodletterReader
```

Driver commands exercised (`tests/ui/test_app.py`):
`key cmd+shift+r`, `reader`, `key cmd+f`, `reader pdf`, `key cmd+=`,
`key cmd+0`, `key cmd+shift+s`, `opensaved`, and loopback server shutdown
before reopening the saved copy.

## Observable end state

- `reader` prints `ok` and saves `reader.png`, `reader-find.png`,
  `reader-fallback.png`, and `saved.png` in `.build/verify-ichor/<run-id>/`.
- `reader` command reports `bloodletter pictures=1`, `matches=12` for
  `covering`, deterministic `%PDF-` bytes across repeated `reader pdf`
  exports, `webkit` fallback on `/cjk`, and `bloodletter pictures=1` on the
  saved snapshot after the loopback server is shut down.
- `test_reader.py` passes 14 tests and 300 fuzz/sandbox cases.

## Gotchas

- `BloodletterReader` runs under `sandbox-exec` (`DocumentRenderer.swift`);
  both `Bloodletter` and `BloodletterReader` must be signed inside
  `.build/Ichor.app` via `tools/build-desktop.sh`.

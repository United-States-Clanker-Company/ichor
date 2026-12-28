# Feature: Local Recall search, private windows & forgetting

## What it is

Ichor indexes visited non-sensitive pages locally per profile so users can
press `⌘Y`, search by phrase and date, and jump straight to the matching
passage. Login pages and private windows (`⇧⌘N`) are never persisted to
disk, and excluding a site or forgetting history removes stored text,
downloads metadata, backups, and tab preview pictures.

## How a user reaches it

1. Visit an article page and wait for indexing.
2. Press `⌘Y`, type words and a date (e.g. `cinnamon llama today`), and
   press Return to jump to the matching passage.
3. Press `⇧⌘N` for a Private window, visit pages, and close the window.
4. Exclude a site or forget history from Settings → Memory.

## How the harness drives it

```sh
.agents/skills/verify-ichor/verify.py ui -k recall --out .build/verify-ichor/<run-id>
.agents/skills/verify-ichor/verify.py ui -k forgetting --out .build/verify-ichor/<run-id>
.agents/skills/verify-ichor/verify.py ui -k profiles --out .build/verify-ichor/<run-id>
```

Driver commands exercised (`tests/ui/test_app.py`):
`remembered <word>`, `key cmd+y`, `key cmd+shift+n`, `closewindow`,
`recall forget`, `exclude localhost`, followed by `grep -rlaE` across
`ICHOR_HOME` on disk.

## Observable end state

- `recall`, `forgetting`, and `profiles` print `ok` and save `recall.png`,
  `history.png`, and `private.png` in `.build/verify-ichor/<run-id>/`.
- Selecting a Recall result scrolls the matching paragraph into the visible
  viewport (`0 <= top < 760`).
- Disk scans over `ICHOR_HOME` after quitting find zero occurrences of
  private-window canaries, login-page text, forgotten words, or excluded
  site entries/previews.

## Gotchas

- Recall indexes pages asynchronously after page settle; use the driver's
  `remembered <word>` command instead of a fixed sleep when checking
  indexed content.
- Recall quality benchmarks (`tests/recall/run.sh`) require a local corpus
  under `.perf/recall-corpus`; pass `--offline` when only verifying
  behaviour and scale tests.

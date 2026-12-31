# Local Recall and private Mac windows

On a normal article, wait for the driver's `remembered <word>` before
checking search. Use `⌘Y` and a phrase plus date such as
`cinnamon llama today`. Select the match and verify the paragraph is
visible. Open a private window with `⇧⌘N` and close it after the visit.

Use the variables from [Verify Ichor](../SKILL.md). Test deletion and
exclusion only in temporary trial libraries.

```sh
"$verify" ui -k recall --out "$run/recall"
"$verify" ui -k forgetting --out "$run/forgetting"
"$verify" ui -k profiles --out "$run/profiles"
```

- Inspect `recall.png`, `history.png` and `private.png`. Verify that the
  matching paragraph falls within the visible viewport.
- The trial scans its temporary home for unique private, login and
  forgotten text after quitting. The exclusion test first verifies that
  back entries, download metadata and previews exist. It then excludes
  `localhost` and checks the profile and backups again.
- `tests/recall/run.sh --offline` runs behaviour and scale checks. A
  missing corpus under `.perf/recall-corpus` skips the quality check and
  returns status 3. Report that omission even when the enclosing desktop
  suite succeeds.

See [mobile verification](mobile.md) for profile and privacy checks in
the app and share-extension containers.

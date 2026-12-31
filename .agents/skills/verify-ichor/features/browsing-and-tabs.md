# Mac browsing, tabs, splits and restoration

Use `⌘L` for addresses, `⌘K` for the command palette, `⌘F` for find,
`⌘T` to add a tab and `⇧⌘T` to reopen a closed tab. Split right with
`⌘D`, switch panes with `⌃⌘[` and `⌃⌘]`, and close a pane with `⌃⌘W`.

Use the variables from [Verify Ichor](../SKILL.md) after building the
Mac bundle.

```sh
"$verify" ui -k keyboard --out "$run/keyboard"
"$verify" ui -k test_restore --out "$run/restore"
"$verify" ui -k test_sample_restore --out "$run/sample"
"$verify" ui -k lifecycle --out "$run/lifecycle"
"$verify" ui -k test_form_buttons --out "$run/forms"
```

- Inspect `find.png` for the wrapped match count and `split.png` for the
  two visible panes. Use `page_info` to confirm painting and pane widths.
- Inspect `invalid-destination.png` and `reservation.png`. Pressing the
  invalid button must leave the page open with a message. Return in the
  copies field must send one GET to the default button’s destination.
- The restoration test uses `scroll 1500`, kills its own trial and opens
  the same temporary library. Check tab order, pinning, focus and the
  `archived`, `active` and `warm` states. The live page should return within
  three points of the original offset. A normal quit at 800 points
  should preserve that position and the Back history.
- In `sample-place.png` and `sample-restored.png`, Blue Orbit should show
  the same lines. `local_position` should report the same nonzero offset
  after a critical sweep and relaunch without any fixture requests.
- The lifecycle test uses `sweep 2` to check that unsaved text protects a
  tab. See [Reader restoration](reader-and-offline.md) for the independent
  reading surface and [mobile tests](mobile.md) for the sheet and iPad.

Keep input inside the trial's event queue. The independent Mac engine
supports `pageclick`, `control`, `focus` and `scroll` in the driver.

# Start page and animated Etching

A new tab shows the moonlit pass, ruby mark, Grenze Gotisch wordmark,
search field and recent or sample pages. The shared `IchorUI.Etching`
player supplies a texture to the Metal renderer. Playback is muted and
allows display sleep. Reduce Motion and playback failure use the still.

Use the variables from [Verify Ichor](../SKILL.md) after building the Mac
bundle.

```sh
"$verify" startpage --out "$run/start"
"$verify" ios --matrix --test StartAndBrowsing --out "$run/start-ios"
```

Inspect the Mac probe's `report.json` and the PNG for each phase.

| Phase | Observation |
| --- | --- |
| `start_initial` | A video frame is visible, playback is muted and the player permits sleep. |
| `start_after_1600ms` | Playback time and Metal submissions advance. Compare the pictures for movement in the valley. |
| `split_two_startpages` | Check that both panes display the engraving. They share one player. |
| `navigated_away` | The local fixture replaces the start page and playback pauses. |
| `resumed_new_tab` | A new start page appears and playback resumes. |

`layerCount` counts start panes. `metalLayerCount` counts actual
`CAMetalLayer` instances. The probe checks that the two timed PNGs differ
in bytes. Inspect the images themselves to assess motion and composition.

The animation probe requires motion to be enabled. Leave the user's
accessibility settings unchanged. If Reduce Motion is on, record that
limitation and check the static presentation. The `etching()` cases in
`tests/unit/BrowserTests.swift` exercise playback policy. The
`checkArtwork(in:)` integration check compares still and video aspect
ratios. Rebuild after changes in `assets/artwork/Etching`.

For the mobile results, inspect `start.png`, `etching.png`, `keyboard.png`
and `recent.png` at each size. See [mobile verification](mobile.md).

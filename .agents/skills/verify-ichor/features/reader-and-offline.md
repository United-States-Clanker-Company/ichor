# Mac Reader, PDF export and offline copies

Open an article with `⇧⌘R`. Use `⌘F` to find text, `⌘=` or `⌘0` to
adjust type, `⌘E` to export PDF and `⇧⌘S` to save a copy. The Mac app
draws the Bloodletter document in Metal and reports unsupported text
explicitly. It contains no WebKit fallback.

Use the shell variables in [Verify Ichor](../SKILL.md) after building
the Mac bundle.

```sh
"$verify" ui -k reader --out "$run/reader"
python3 -B tests/integration/test_reader.py .build/Ichor.app/Contents/MacOS/BloodletterReader
```

- Compare `reader.png` and `reader-find.png`. The driver reports
  `bloodletter pictures=1` and twelve matches for `covering`. Two exports
  through `reader pdf` must produce identical bytes beginning with `%PDF-`.
- Check `reader-unsupported.png` for an explicit refusal on the CJK fixture.
  In `saved.png`, the article still contains its picture after the
  loopback server shuts down.
- In `test_saved_reader_restore`, wait for `snapshot_count` to reach one.
  Compare `saved-place.png` and `saved-restored.png`. The picture and first
  visible lines should survive a critical sweep and relaunch. From the
  moment the original tab closes, the fixture should receive no requests
  until `axpress reader.leave` activates Open Live Page. Going back should
  return to the saved copy offline.
- Compare `reader-before-quit.png`, `reader-after-quit.png` and
  `reader-after-suspension.png`. The `reader position` command exposes
  scroll offset, fraction, passage and first visible text. `page_info`
  reports the underlying live offset. The suite also covers interrupted
  restoration, a changed page with no text, privacy and height changes.
- The standalone helper checks cover framing, malformed data, font
  coverage, geometry, rendered checksums, PDF and sandbox restrictions.
  Keep the signed helper in the application bundle.

For native static-library comparisons and iOS Reader gestures, see
[mobile verification](mobile.md).

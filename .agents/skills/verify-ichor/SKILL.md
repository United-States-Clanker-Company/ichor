---
name: verify-ichor
description: >
  Verify Ichor on Mac, iPhone and iPad with isolated app data, real browser
  engines and local fixtures. Covers the shared Swift package, Bloodletter,
  CLI, plugins and download site. Use for changes to Ichor and /prove.
---

# Verify Ichor

Run commands from the repository root. Use Python 3.9 or later, the pinned Blood
compiler, Swift 6 and full Xcode. The Mac app requires macOS 27 and a
logged-in graphical session. Mobile checks require Apple silicon and an
installed iOS Simulator runtime supporting the requested models. The app
targets iOS 17. The UI suite uses English system controls and defaults to
iPhone 17. The tested iOS 27.3 runtime supports the full matrix.

```sh
verify=.agents/skills/verify-ichor/verify.py
mkdir -p .build/verify-ichor
run=$(mktemp -d "$PWD/.build/verify-ichor/proof.XXXXXX")
```

Use a separate run directory for each proof. Leave logs, screenshots
and test results there. Serialize builds that share `.build/Ichor.app`,
`.build/xcode`, `.build/bloodletter` or `.build/site`. The test profiles
and simulators are disposable. The build outputs are shared.

## Choose the evidence

| Change | First verification | Broader verification |
| --- | --- | --- |
| Shared Swift code | Build the Mac app, then `"$verify" apple --out "$run/apple"` | Desktop suite and both mobile engines |
| Mac window, keyboard or Reader | `"$verify" ui -k reader --out "$run/reader"` | `tools/check-desktop.sh "$run/mac"` |
| Start page | `"$verify" startpage --out "$run/start"` | `"$verify" ios --test StartAndBrowsing --matrix --out "$run/start-ios"` |
| Mobile feature | `"$verify" ios --test ReaderRestoration --out "$run/reader-ios"` | `tools/check-ios.sh --output "$run/ios"` |
| Bloodletter transport or engine boundary | `"$verify" ios --engines --test StartAndBrowsing --out "$run/engines"` | `tools/check.sh` and desktop and mobile suites |
| CLI or provider plugin | `blood check` and `blood test` | `tools/check.sh` |
| Artwork, distribution or website | `tools/check-products.sh --assets-only` | [Local site and disk image checks](features/download-site.md) |

For the full offline workflow run `tools/check-all.sh --matrix`. It writes
a fresh `.build/verify-ichor/workspace.*` directory, verifies Blood, the
distribution and Xcode Mac builds, Swift tests, a locally built disk image,
the site and both iOS schemes. Omit `--matrix` for one iPhone size.
A release device build here is unsigned. Record any untested hardware,
signing, entitlements and distribution requirements separately.

`tools/check.sh` builds `apps/headless` and `apps/reader`, verifies
`engine/bloodletter` in a standalone copy, compares rendered pixels and
frame streams, and checks offline provider previews and mock integration.
It writes the retained-edit benchmark to `.perf/benchmark.json`.

## Shared Swift and Mac

```sh
tools/build-desktop.sh
"$verify" apple --out "$run/apple"
"$verify" doctor
```

The Mac build packages the signed `.build/Ichor.app` with the Bloodletter
helper, fonts, examples and artwork. Rebuild after source or asset changes.
The `apple` command runs `swift test --package-path apple -j 3` with
`ICHOR_APP_BUNDLE` set to this bundle and saves `swift.log`. It covers the
shared session, storage, document and Bloodletter browsing code. The
Etching test reads a frame of the bundled video into a Metal texture and checks that
stopping playback detaches every output and releases the movie. The
WebKit tests require iOS. The `doctor` command checks the signature and
resources, builds an isolated Trial.app and verifies its start tab,
key window and clean exit. It launches the trial in a graphical session.

```sh
"$verify" ui -k keyboard --out "$run/keyboard"
"$verify" ui -k metal_runtime --out "$run/metal"
"$verify" startpage --out "$run/start"
tools/check-desktop.sh "$run/mac"
```

The Mac `-k` filter matches substrings of test names in
`tests/ui/test_app.py`. Omit it for all cases. The desktop script also
checks bundled examples, Metal and CPU pixel parity, lifecycle, Recall,
the reader helper, automation and research with mock providers. Inspect
the Recall log for corpus-dependent checks skipped in offline mode.

For a custom flow, use `App` and `build` from `tests/ui/app.py` and `serve`
from `tests/ui/site_.py`. Follow `Case` in `tests/ui/test_app.py`.
`build(scratch)` injects `Focus.swift` and `Driver.swift` into a trial copy
with its own bundle ID and no URL registrations. `App(bundle, home)` sets
an absolute temporary `ICHOR_HOME` when given an absolute home path,
ignores saved window state and strips API keys. Verify `app.state`,
`app("window")` and the visible result with `app.shot(path)`.

- Drive real shortcuts through `key cmd+l`, `type <loopback URL>`,
  `key return`, `until <title>`, `key cmd+k` and `key cmd+shift+r`.
- Use `page_info`, `pageclick #id`, `scroll 240`, `reader position`,
  `a11y`, `gpu_stats`, `state` and `failure` for observations.
- Use `command pane.right` or `command pane.close` for registered commands
  in `apps/macos/Browser/Commands.swift`. Check the actual Metal window.

## iPhone and iPad

```sh
"$verify" ios --product standard --device compact --test StartAndBrowsing --out "$run/compact"
"$verify" ios --product experimental --device tablet --test FormsAndDownloads --out "$run/tablet"
"$verify" ios --release --test Performance --out "$run/performance"
```

The `ios` command delegates to `python3 -B tests/ios/run.py`. It defaults
to both products, one phone and all cases. Repeat `--device` or `--test`
to select more. Use `--matrix` for every size. `--out` maps to the driver's
`--output` and must name a new directory. Omit it for automatic output.
See [mobile test cases and evidence](features/mobile.md).

`tools/check-ios.sh` adds share checks, unsigned Release builds and product
audits for both arm64 device targets. It runs the simulator driver with
`--engines`, including the protected Share inbox, helper and static-library
comparisons and real WebKit integration tests on the first disposable
simulator.

## Isolation and cleanup

- Use only temporary libraries, loopback sites, synthetic credentials and
  mock providers. Do not open the regular Mac library or run tests on a
  user's simulator. The mobile driver uninstalls apps between cases.
- Close each trial with `app.quit()`. Use `app.kill()` only for the trial
  you started. Shut down the fixture with `server.shutdown()` and
  `server.server_close()`. Use `TemporaryDirectory` for scratch data.
- The mobile runner creates a new simulator per size and removes it on
  exit. For an interrupted run, identify its exact UDID from that run's
  log before cleanup. Avoid broad process and simulator cleanup commands.
- Inspect before and after screenshots, logs and relevant effects such
  as a restored line of text, file bytes or private canaries absent from
  storage. Preserve stderr on failure. Record missing captures explicitly.

See the [feature map](features/README.md) for focused checks.
After changing this harness, run
`python3 -B -m unittest discover -s .agents/skills/verify-ichor -p 'test_verify.py'`
to check command routing without building or launching any app.

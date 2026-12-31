# Ichor

Ichor is a native browser for Mac, iPhone and iPad. Keep hundreds of tabs in workspaces, remember a line from an article and go back to that passage. Search your history on the device, then save a copy to read offline.

**[Download for Mac](https://ichor.rip/)** · [Build for Mac](#run-the-desktop-app) · [Run on iOS](#run-on-iphone-or-ipad) · [Privacy](#privacy) · [CLI](#run-the-headless-cli) · [Architecture](docs/ARCHITECTURE.md)

<img src="docs/ichor.webp" width="75%" alt="The Mac start page with vertical tabs, a moonlit castle and three illustrated articles"> <img src="docs/iphone.webp" width="22.3%" alt="The iPhone start page with the Etching animation above the sample articles and search field">

Both apps draw their interface with Metal. **Bloodletter**, written in [Blood](https://github.com/anomalyco/blood), lays out articles and offline copies. The three shared schemes in [Ichor.xcodeproj](Ichor.xcodeproj) select their live web engine at build time.

| Scheme | Native host | Live websites | Reader |
|---|---|---|---|
| Ichor Mac | AppKit | Bloodletter and URLSession | Sandboxed helper |
| Ichor iOS | UIKit | Interactive WKWebView | Bloodletter static library |
| Ichor iOS Experimental | UIKit | Bloodletter and URLSession | Bloodletter static library |

The independent engine reads supported HTML, follows links and submits supported forms. Sites that require JavaScript or a full CSS engine need the standard iOS build. The experimental app has its own bundle identifier and library.

For faster startup, install Xcode’s [optional Metal compiler](https://developer.apple.com/documentation/xcode/downloading-and-installing-additional-xcode-components) once with `xcodebuild -downloadComponent metalToolchain`. All builds work without it. In that case the app compiles the same shaders at launch.

## Run the desktop app

Use macOS 27 or later, Swift 6, Xcode and the [pinned](workspace.blood) Blood 0.0.22 toolchain. Run commands at the repository root. For a fresh development library, launch the executable with a temporary home.

```sh
tools/build-desktop.sh
ICHOR_HOME="$(mktemp -d)" .build/Ichor.app/Contents/MacOS/Ichor
```

Use `open .build/Ichor.app` for the regular library. The build signs the bundle ad hoc. Set `ICHOR_SIGN_IDENTITY` to a certificate name to sign with your own identity, which lets macOS remember permissions between builds.

Press **⌘L** and type an address, some words to search for, or a file path. Press **⌘K** to find any command, tab, workspace or page you have visited.

## Run on iPhone or iPad

Use Apple silicon with full Xcode selected and an installed iOS Simulator runtime. The app targets iOS 17 and later. The builds here were tested with Xcode 27.3, Swift 6.4.4, the iOS 27.3 runtime and Blood 0.0.22. Pick an available simulator from the first command and substitute its UDID.

```sh
xcrun simctl list devices available
tools/build-ios.sh --run <simulator-udid>
tools/build-ios.sh --experimental --run <simulator-udid>
```

Omit `--run <simulator-udid>` to build without installing. Use `--device --release` instead for an unsigned arm64 device build. You can also open the project in Xcode and run a shared scheme. Each iOS build compiles the matching Blood library automatically. To build just the libraries and generated headers in `.build/bloodletter`, run `tools/build-bloodletter.sh all`, or select `ios-arm64`, `ios-sim-arm64` or `macos`. The Mac library is used in tests. The desktop app keeps its reader in a separate process.

Choose a sample or tap the search field. Local tabs, history and remembered passages appear as you type. Choose a result or explicitly submit a web search. Swipe across the address to switch tabs. Tap the tab count to open the workspace, long press a row to pin or group it, and swipe left to close. On a wide iPad the list stays beside the page.

Tap the book to read an article and the type control to adjust it. **More actions ▸ Save offline** adds it to **Saved pages**. To bring a link in from another app, choose Ichor in the share sheet, then open Ichor and confirm the destination workspace while online. The extension queues a URL. Wait for the offline save to finish before disconnecting.

Installation on a physical device requires your own team and provisioning for the app, extension and matching App Group. See [Apple distribution and limits](docs/APPLE-DISTRIBUTION.md) for browser entitlements and review requirements. A simulator or unsigned build says nothing about approval.

## Mac distribution

Vercel publishes [ichor.rip](https://ichor.rip/) from `master` and builds previews for other branches. It watches [site](site/), the artwork and fonts the page uses, [the build script](tools/build-site.sh) and [vercel.json](vercel.json). Run `tools/build-site.sh --web` to assemble the same page in `.build/site` with the current download.

On an Apple silicon Mac, `tools/build-site.sh` builds a self-contained site. It reads `CFBundleShortVersionString` from the signed app to name the disk image, for example `Ichor-0.3.0-macos-arm64.dmg`. The download link, suggested filename and SHA-256 file use the same name.

To prepare a local image, run these commands from the repository root. This defaults to ad hoc signing for development.

```sh
tools/build-site.sh
tools/check-products.sh --site .build/site .build/Ichor.app
```

For a public release, sign both Bloodletter helpers and then the app with **Developer ID Application**, the hardened runtime and secure timestamps. Keep the app's [entitlements](apps/macos/Ichor.entitlements). Package the signed app with the Applications shortcut, sign the DMG with the same identity, [notarize the DMG and staple the ticket](https://developer.apple.com/documentation/xcode/packaging-mac-software-for-distribution). Place that final DMG in `.build/site` in place of the local image.

Check the ticket and Gatekeeper assessment before publishing. Stapling changes the bytes, so recompute the checksum last. Sign in to the Vercel CLI with access to the team.

```sh
read -r _ image < .build/site/*.dmg.sha256
(
    set -e
    cd .build/site
    codesign --verify --strict "$image"
    xcrun stapler validate "$image"
    spctl --assess --type open --context context:primary-signature --verbose=2 "$image"
    shasum -a 256 "$image" > "$image.sha256"
    read -r digest image < "$image.sha256"
    cd ../..
    vercel env run --project ichor --scope united-states-clanker-company --environment development -- \
        env -u VERCEL_OIDC_TOKEN vercel blob put ".build/site/$image" --access public --pathname "$digest/$image"
)
```

After the upload succeeds, pin the filename and digest together. Verify the uploaded copy before committing `site/download.sha256`. Keep older downloads so earlier commits can still build.

```sh
cp ".build/site/$image.sha256" site/download.sha256
tools/build-site.sh --web
tools/check-products.sh --assets-only --site .build/site --published
```

## What it does on Mac

| | |
|---|---|
| **Tabs that rest** | Hidden tabs give their memory back after a while and return where you left them. Tabs with unsaved text, media, calls or downloads stay awake. |
| **Workspaces and profiles** | Each workspace keeps its tabs, groups, panes and scroll positions. Each profile has its own sign-ins, website data and history. |
| **Recall** | Press ⌘Y and describe what you remember, such as *that article about database indexing I read last Tuesday*. Ichor opens the page at the passage. |
| **Reader and offline copies** | ⇧⌘R shows an article drawn by Bloodletter. ⇧⌘S keeps a copy that opens without a connection. ⌘E exports the reader as a PDF. |
| **Ask About Pages** | ⇧⌘K asks, compares, reports on or extracts from pages you tick, with citations checked against the text you sent. |
| **Automation** | ⇧⌘A runs a short plan you approve, in the visible tab. It asks again before it types or submits. |
| **Private windows** | ⇧⌘N opens a window that writes nothing about your browsing to disk. |

| Action | Shortcut |
|---|---|
| Command palette | ⌘K |
| New tab, close tab, reopen closed tab | ⌘T, ⌘W, ⇧⌘T |
| Tabs 1 to 8, last tab, next and previous | ⌘1 to ⌘8, ⌘9, ⌃⇥ and ⌃⇧⇥ |
| Pin, group, move up, move down | ⌥⌘P, ⌥⌘G, ⌥⇧⌘↑, ⌥⇧⌘↓ |
| Split right, split down, close pane | ⌘D, ⇧⌘D, ⌃⌘W |
| Next or previous pane | ⌃⌘] or ⌃⌘[ |
| New workspace, next, previous, manage | ⌃⌘N, ⌃⌘→, ⌃⌘←, ⇧⌘E |
| Find in page, next, previous | ⌘F, ↩, ⇧↩ |
| History, downloads | ⌘Y, ⌥⌘L |
| Collapse the tab list | ⌃⌘S |

Every command appears in the menus and the palette. Change any shortcut in **Settings ▸ Shortcuts**. Ichor’s own shortcuts win over a page’s.

### Passwords

Ichor stores no passwords. **Page ▸ Open Passwords** opens Apple’s Passwords app, and its fields paste as usual.

The independent engine does not implement web passkeys. Treat the ability to launch Passwords separately from authentication on a website.

### Local pages

Bloodletter draws local HTML files that fit its [small fixture language](#fixture-language), up to 64 KiB. PNG export is available for these frames. The independent browser reports an error for unsupported content.

## Privacy

- **Recall stays on the device.** It remembers addresses, titles and passages per profile. Recall omits form values and sensitive documents and filters addresses before indexing. Browser sessions, downloaded files and website data have separate lifetimes.
- **You control it.** Use Settings ▸ Memory on Mac or Settings ▸ Recall on iOS to turn recording off, exclude sites and clear Recall. In History on iOS, swipe to forget a page or hold for site actions. Mac also offers retention limits and deletion by time. Deleting history clears matching entries in the search index, offline copies and closed tabs.
- **Privacy on iPhone and iPad.** Open Settings ▸ Privacy in Ichor to see what stays on your device, when a site or search engine sees a request and how to clear different types of data.
- **Private browsing** uses an in-memory session and ephemeral website data. Files explicitly downloaded from a Mac private window are kept. The iOS apps disable private downloads and offline saving. Sharing and copying can send data outside Ichor.
- **AI requests are yours to send.** Before anything leaves, Ichor shows the provider, model, pages, passages and the exact bytes. What you review is what is sent. API keys live in the macOS Keychain or your environment.
- **Pages are data.** Text in a page cannot start an action, add a source or grant a permission. See [how that is enforced](docs/INTELLIGENCE.md).

Mac data lives in `~/Library/Application Support/Ichor`. The iOS apps each use the corresponding folder inside their own sandbox. [ARCHITECTURE.md](docs/ARCHITECTURE.md) lists the storage owners.

## Known limits

- Bloodletter reports unsupported fonts and documents. On standard iOS you can keep reading the live page in WebKit.
- Captures and passage search in the standard iOS browser are limited to accessible page text. Some pages, frames and PDFs have no extractable article.
- Research, provider access and automation are Mac features. There is no sync service.
- Web notifications and browser extensions are not supported.
- Recall understands dates in English only, and works best with words that were on the page.
- [Performance](docs/PERFORMANCE.md#the-browser) lists the measured results, including the targets missed.

## Run the headless CLI

The [workspace](workspace.blood) pins Blood 0.0.22. Run these commands from the repository root. If the installed compiler is outside your PATH, use `~/.blood/bin/blood`.

```sh
blood check
blood test
blood run headless.main
```

The CLI runs Bloodletter without opening the desktop app. By default it renders [field.html](examples/field.html) to `frame.ppm`, a 960 × 600 binary PPM. On macOS, `sips -s format png frame.ppm --out frame.png` converts it for easy viewing.

[![Bloodletter’s rendering of After the Last Train, with a green headline and a station report](examples/field.png)](examples/field.html)

## Ask ChatGPT or Claude about a page

This section covers the CLI. The desktop app has [its own research view](docs/INTELLIGENCE.md). Ichor supplies two native, read-only plugins. They use the [OpenAI Responses API](https://developers.openai.com/api/docs/guides/text) and [Anthropic Messages API](https://platform.claude.com/docs/en/api/messages/create). Ichor cannot install the [ChatGPT Chrome extension](https://learn.chatgpt.com/docs/chrome-extension) or [Claude in Chrome](https://support.claude.com/en/articles/12012173-get-started-with-claude-in-chrome). These plugins have no account-session access, browser control or automation tools.

Build once and inspect both outgoing request bodies offline. No credentials are needed for previews.

```sh
blood build headless.main --opt 3 -o ichor
./ichor --plugins
./ichor --ask chatgpt examples/field.html 'Where did the light disappear?' --preview
./ichor --ask claude examples/field.html 'What time did the train leave?' --preview
```

| Plugin | Required environment variable for live requests | Default model | Optional override |
|---|---|---|---|
| `chatgpt` | `OPENAI_API_KEY` | [gpt-6.1-terra](https://developers.openai.com/api/docs/models) | `ICHOR_OPENAI_MODEL` |
| `claude` | `ANTHROPIC_API_KEY` | [claude-haiku-5-5](https://platform.claude.com/docs/en/models/overview) | `ICHOR_CLAUDE_MODEL` |

Existing `FLINT_OPENAI_MODEL` and `FLINT_CLAUDE_MODEL` values still work when the corresponding Ichor variable is empty or unset.

**To send a request**, supply the corresponding API key in your environment and omit `--preview`. API usage may incur charges. For example, `./ichor --ask claude examples/field.html 'Summarize this page.'` prints the answer to standard output. Use `--plugins` to check which variables are set. It does not validate a key with the provider.

- In the CLI, only `--ask` without `--preview` contacts a provider. Each call is independent and rereads the file. A previous preview stays local and does not freeze the file for later calls.
- The CLI request contains the question, fixed instructions, model settings and text from complete cells in the 960 × 600 viewport. It excludes the file path, markup, CSS, hidden subtrees, same-color lines, cropped cells, and text beyond the viewport. Visible sensitive text can still be included. Check the preview before sharing. Your question is a command-line argument and may appear in shell history.
- The plugin starts `/usr/bin/curl` 8.3+ directly with its default config disabled, sends the JSON body on stdin and passes the selected key in a restricted child environment. It uses fixed HTTPS endpoints, no redirects or automatic retries, a 90-second timeout and a 1 MiB response limit. Only textual assistant replies reach stdout. OpenAI requests set `store` to false. Provider data policies still apply.
- For the live Blood surface, `ichor.Plugin.Claude.ask_surface(surface, question, .Preview)?` uses the current edited document. Choose `ichor.Plugin.ChatGPT` for OpenAI or `.Send` to issue a request. The host supplies the environment and process services.

Run `python3 tests/integration/test_plugins.py .` to test both transports using synthetic credentials and a loopback server. This builds a temporary copy with only the provider destinations and protocol changed. No real API call is part of the test.

### Make a paragraph grow

```sh
blood run headless.main -- examples/field.html edited.ppm 12 'The doors closed. A single red light slipped past the water tower and vanished into the pines. Somewhere down the line, a switch clicked back into place.'
```

The optional last two arguments select a text node and replace its contents after the first layout. Node 0 is the synthetic root. Each opening element and nonblank text run gets the next index in source order, excluding the stylesheet. The output path must end in `.ppm` and will be overwritten.

| Render | Nodes measured | Clean subtrees reused | Visible paint commands |
|---|---:|---:|---:|
| [First frame](examples/field.png) | 15 | 0 | 9 |
| [Longer paragraph](examples/edited.png) | 5 | 5 | 10 |

The paragraph gains a line. The footer moves down 16 pixels without recomputing its text. The layout cache stores local measurements. The paint traversal supplies the current position.

### Render successive edits

```sh
blood build headless.main --opt 3 -o ichor
./ichor --frames examples/field.html 12 'A train' 12 'B train' > sequence.ppm
```

This writes three concatenated P6 images to standard output, beginning with the original. Each edit applies to the preceding state. Consumers can read one 1,728,015-byte frame at a time. If a later edit fails, earlier frames remain in the stream and the process exits with an error.

Inside Blood, use `bloodletter.open_surface(html, width, height)?`, then `surface.edit(index, replacement)?`. Borrow the complete PPM via `surface.bytes()` until the next edit. Only changed pixels and displaced rows are updated. This path retains one RGB viewport. The default single-file CLI instead streams five rows at a time to a staged file for atomic replacement.

## Fixture language

- Use printable ASCII plus tabs, CR and LF. At most 64 KiB per input, 4,096 nodes including the root, 64 nested elements and 128 CSS rules. The CLI reads the file before checking its size. These limits serve the demo only.
- Optionally start with one `<style>…</style>`. Follow it with balanced block tags. Use lowercase letters, digits and hyphens for names. Only `id="name"` and a single `class="name"` are supported. Separate attributes with spaces. No comments, scripts, entities, void tags or HTML error recovery.
- Use a single tag, `.class` or `#id` selector per rule. Color and font size inherit. Supported properties are `color` and `background-color` in `#RRGGBB`, `padding` and `margin-bottom` in whole pixels from 0 to 4096, `font-size` in multiples of 8px from 8 to 128, and `display: block` or `display: none`.
- Text runs are separate blocks. Whitespace collapses, long words overflow, margins add without collapsing, and the bitmap font advances six pixels per eight pixels of height. The viewport clips the output. Unknown tag names are generic blocks. This subset does not implement web platform semantics.

## Workspace

Each package has its own manifest and version. The root workspace resolves local dependencies by name. Bloodletter declares no dependencies and no system capabilities. You can copy its directory into another Blood workspace without bringing Ichor along.

| Directory | Responsibility |
|---|---|
| [packages/ichor](packages/ichor) | Browser logic for provider selection, question validation and preview or send |
| [apps/macos](apps/macos) and [apps/ios](apps/ios) | AppKit and UIKit hosts, target-specific engine integration and native interaction |
| [apple](apple) | Local Swift package with the core, Metal, UI, Reader and two web engines |
| [assets](assets) | Shared artwork, fonts, licenses and app icon |
| [apps/desktop-helper](apps/desktop-helper) | Blood helper for local rendering and provider requests |
| [apps/reader](apps/reader) | The sandboxed helper that draws documents with Bloodletter |
| [packages/reader-session](packages/reader-session) and [packages/reader-ffi](packages/reader-ffi) | Transport-independent document session and in-process C interface |
| [apps/headless](apps/headless) | CLI entry point, file I/O, streaming PPM export and diagnostics |
| [engine/bloodletter](engine/bloodletter) | HTML parser, DOM, CSS, layout, paint, viewport text and rasterization |
| [plugins/chatgpt](plugins/chatgpt) and [plugins/claude](plugins/claude) | Provider endpoints, credentials, request formats and reply parsing |
| [packages/networking](packages/networking) | Shared HTTPS transport, status handling and response checks |
| [benchmarks](benchmarks) | Workloads, historical runs and the performance baseline |
| [tests](tests) | Cross-package integration and visual comparisons |
| [tools](tools) | Workspace checks and comparison drivers |
| [site](site) | The page people download the app from |
| [docs](docs) | Engine design and performance notes |

## Verification

Run `tools/check-all.sh --matrix` for the offline workspace, signed Mac app, local disk image and site, both mobile apps, unsigned device builds and the full simulator matrix. Use Python 3.9 or later and an Apple silicon Mac with a logged-in graphical session. Tests use throwaway libraries, loopback sites, synthetic keys and mock providers.

The UI tests use English system controls. The default simulator is an iPhone 17. The matrix adds an iPhone SE (3rd generation), an iPhone 17 Pro Max and an 11-inch iPad Pro (M4). The iOS 27.3 runtime includes all four. Install it in Xcode Settings ▸ Components or use `--device compact` with a runtime that supports the SE. The driver checks all requested sizes before creating a simulator.

```sh
blood check
blood test
tools/check.sh
tools/check-desktop.sh
ICHOR_APP_BUNDLE="$PWD/.build/Ichor.app" swift test --package-path apple -j 3
tools/check-ios.sh
python3 -B tests/ios/run.py --product standard --device tablet --test StartAndBrowsing
python3 -B tests/ios/run.py --release --test Performance
```

The Swift integration tests use the sandboxed helper and fonts from the desktop build. For those tests alone, run `tools/build-desktop.sh` first. The mobile driver creates and removes its own simulators. It saves screenshots, requests, XCTest logs and timing data below `.build/verify-ichor`. Use `tools/check-ios.sh --help` for the available filters. See [the native interface](docs/BLOODLETTER-ABI.md) for transport tests.

Use `tools/check-products.sh --assets-only` for an offline check of source assets and website references. With no arguments, `tools/check-products.sh` checks the terminal Mac app and the most recently built pair of iOS apps for each SDK. Pass explicit `.app` paths to check a particular configuration or archive.

| Suite | What it proves |
|---|---|
| [apple/Tests](apple/Tests) | Session state, database compatibility, engine isolation, document scenes, geometry and resource lifetime |
| [tests/ios](tests/ios) | Actual iPhone and iPad interactions, navigation, workspace and profile isolation, saved copies, sharing and accessibility |
| [tests/ffi](tests/ffi) | Real document and scene comparisons across helper and library transports |
| [tests/apple](tests/apple) | Contents and linked frameworks of packaged products, extensions and local distribution assets |
| [tests/ui](tests/ui/test_app.py) | Drives a copy of the app through its window with key presses and clicks. Covers restore after kills, damaged data, downloads, profiles, private windows, resting tabs, 400 tabs, recall, reader, research and automation. |
| [tests/unit](tests/unit/BrowserTests.swift) | Lifecycle, eviction, pane and shortcut rules, address parsing, storage transactions and page capture |
| [tests/intelligence](tests/intelligence/run.sh) | Reviewed bytes equal sent bytes, hostile pages, citations, extraction and automation limits |
| [tests/recall](tests/recall/run.sh) | Search quality on labelled pages, dates, deletion checked by scanning the files, and timing at 10,000 pages |
| [tests/integration/test_reader.py](tests/integration/test_reader.py) | Bloodletter’s reader protocol, golden output, malformed input and its sandbox |

The UI driver simulates focus inside its own copy of the app, so you can keep working. Pass a folder to `tools/check-desktop.sh` to save pictures of each screen.

To compare speed, memory and energy with an earlier revision, build the app, then run

```sh
mkdir -p .perf
python3 tools/compare-browser.py c75d08d > .perf/browser.jsonl
```

The [report](docs/PERFORMANCE.md#the-browser) explains each measurement.

Run `tools/check.sh` with Blood, Python 3 and unzip on your PATH. It checks and tests the workspace, builds the CLI and tests Bloodletter in isolation. It also compares pixels, diagnostics, a three-frame stream and both preview bodies against the [pre-migration CLI](tests/visual/baselines/Flint-0.3.0.zip). The plugin integration test uses loopback only.

The same command enforces the [performance budgets](docs/PERFORMANCE.md#regression-checks) and writes `.perf/benchmark.json`. To run just the release comparison, use `python3 tools/compare.py --check > report.json`. The 100× targets cover time per single-letter edit and new heap bytes per edit for both retained workloads. Peak process memory and full export time are reported separately.

For additional coverage, run the following from the repository root.

```sh
blood test --release
blood test --asan
blood test --seeds 64 -k 'incremental edits'
blood test --release --seeds 128 -k 'live pixels'
blood bench --samples 25 --min-ms 30
```

The [engine tests](engine/bloodletter/engine_tests.blood) compare incremental edits with fresh layout and rasterization. The [benchmarks](benchmarks/bench.blood) measure retained layout, redraws and pixel reuse separately. The [performance report](docs/PERFORMANCE.md) records the historical Flint 0.1 and 0.2 comparison and explains how to run the same workloads against this workspace.

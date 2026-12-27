# Ichor

Ichor is a native macOS browser for people who keep a lot open and want to find it again. WebKit runs websites. **Bloodletter**, an engine written in [Blood](https://github.com/anomalyco/blood), draws articles, offline copies and PDFs in a sandboxed process of its own.

**[Download for Mac](https://ichor.rip/)** · [Build on macOS](#run-the-desktop-app) · [What it does](#what-it-does) · [Privacy](#privacy) · [Use the CLI](#run-the-headless-cli) · [Explore Bloodletter](docs/DESIGN.md)

![Ichor’s Etching start page with a moonlit castle, three sample pages and vertical tabs on the left](docs/ichor.webp)

## Run the desktop app

Use macOS Golden Gate (27) or later with Swift 6, Xcode command line tools and Blood 0.0.22. From the repository root, run

```sh
tools/build-desktop.sh
open .build/Ichor.app
```

The build signs the bundle ad hoc. Set `ICHOR_SIGN_IDENTITY` to a certificate name to sign with your own identity, which lets macOS remember permissions between builds.

Press **⌘L** and type an address, some words to search for, or a file path. Press **⌘K** to find any command, tab, workspace or page you have visited.

### Publish the download page

Vercel publishes [ichor.rip](https://ichor.rip/) from `master` and builds previews for other branches. It watches [site](site/), the artwork and fonts the page uses, [the build script](tools/build-site.sh) and [vercel.json](vercel.json). Run `tools/build-site.sh --web` to assemble the same page in `.build/site` with the current download.

To ship a new app, run the following on an Apple silicon Mac with the Vercel CLI signed in to the team. The first command alone builds a self-contained site for any static host.

```sh
tools/build-site.sh
digest=$(cut -d ' ' -f 1 .build/site/Ichor.zip.sha256)
vercel env run --project ichor --scope united-states-clanker-company --environment development -- \
    env -u VERCEL_OIDC_TOKEN vercel blob put .build/site/Ichor.zip --access public --pathname "$digest/Ichor.zip"
```

After the upload succeeds, copy `.build/site/Ichor.zip.sha256` to `site/Ichor.zip.sha256` and commit it. Web builds fetch the archive from Vercel Blob and verify its checksum before publishing. Keep older archives so earlier commits can still build.

The app is not notarized, so the page tells people how to get past the macOS warning. Remove those steps once you sign with a Developer ID certificate and notarize the app.

## What it does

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
| Show ChatGPT | ⇧⌘G |

Every command appears in the menus and the palette. Change any shortcut in **Settings ▸ Shortcuts**. Ichor’s own shortcuts win over a page’s.

### Passwords

Ichor stores no passwords. **Page ▸ Open Passwords** opens Apple’s Passwords app, and its fields paste as usual.

macOS does not fill passwords or offer passkeys on web pages in this build. In a test on macOS 27.3, AutoFill was unavailable both in the Edit menu and in a password field’s own menu. Passkeys need [an entitlement that Apple grants to browser developers](https://developer.apple.com/forums/thread/829169). If your team has it, set `ICHOR_SIGN_IDENTITY`, `ICHOR_ENTITLEMENTS` and `ICHOR_PROFILE` when you build. That path is untested.

### Local pages

Bloodletter draws local HTML files that fit its [small fixture language](#fixture-language), up to 64 KiB. If it cannot draw one, choose **Open With WebKit**. PNG export works on pages Bloodletter drew.

### ChatGPT sidebar

The sidebar is an ordinary ChatGPT session in its own WebKit view. It receives nothing from your pages.

## Privacy

- **History stays on this Mac.** Ichor remembers the address, title and text of pages you read, per profile. It never stores form contents, or the text of pages that ask for a password or card. It drops credentials and secret-looking parameters from addresses.
- **You control it.** Settings ▸ Memory turns recording off, excludes sites, limits how long history is kept, shows what is stored, and deletes by page, site, time or everything. Deleting also clears the search index, offline copies and closed tabs.
- **Private windows** use memory only. Files you download from them are kept.
- **AI requests are yours to send.** Before anything leaves, Ichor shows the provider, model, pages, passages and the exact bytes. What you review is what is sent. API keys live in the macOS Keychain or your environment.
- **Pages are data.** Text in a page cannot start an action, add a source or grant a permission. See [how that is enforced](docs/INTELLIGENCE.md).

Data lives in `~/Library/Application Support/Ichor`. [ARCHITECTURE.md](docs/ARCHITECTURE.md) lists each file and who writes it.

## Known limits

- Reader mode hands pages in Chinese, Japanese, Korean, Arabic, Hebrew and other scripts its fonts lack to WebKit, and says so.
- Find in page does not search inside frames from other sites, and cannot count matches in PDFs.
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
| [apps/ichor](apps/ichor) | Browser logic for provider selection, question validation and preview or send |
| [apps/desktop](apps/desktop) | The macOS browser in SwiftUI and WebKit, and the Blood helper for local rendering and provider requests |
| [apps/reader](apps/reader) | The sandboxed helper that draws documents with Bloodletter |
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

On macOS with Python 3, run `tools/check-desktop.sh` to build and verify the signed bundle and test it. Tests use a loopback website, synthetic keys and mock providers.

| Suite | What it proves |
|---|---|
| [tests/ui](tests/ui/test_app.py) | Drives a copy of the app through its window with key presses and clicks. Covers restore after kills, damaged data, downloads, profiles, private windows, resting tabs, 400 tabs, recall, reader, research and automation. |
| [tests/unit](tests/unit/BrowserTests.swift) | Lifecycle, eviction, pane and shortcut rules, address parsing, storage transactions and page capture |
| [tests/intelligence](tests/intelligence/run.sh) | Reviewed bytes equal sent bytes, hostile pages, citations, extraction and automation limits |
| [tests/recall](tests/recall/run.sh) | Search quality on labelled pages, dates, deletion checked by scanning the files, and timing at 10,000 pages |
| [tests/integration/test_reader.py](tests/integration/test_reader.py) | Bloodletter’s reader protocol, golden output, malformed input and its sandbox |

The UI driver simulates focus inside its own copy of the app, so you can keep working. Pass a folder to `tools/check-desktop.sh` to save pictures of each screen.

To compare speed, memory and energy with an earlier revision, build the app, then run

```sh
mkdir -p .perf
python3 tools/compare-browser.py 1781d32 > .perf/browser.jsonl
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

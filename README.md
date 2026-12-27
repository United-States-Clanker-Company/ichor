# Ichor

Ichor is a native macOS browser. It opens websites with WebKit and renders trusted local HTML files offline with **Bloodletter**, its engine written in [Blood](https://github.com/anomalyco/blood).

**[Run on macOS](#run-the-desktop-app)** · [Use the CLI](#run-the-headless-cli) · [Explore Bloodletter](docs/DESIGN.md)

![Ichor’s Etching start page with a moonlit castle, three sample pages and the ChatGPT sidebar open on the right](docs/ichor.webp)

## Run the desktop app

Use macOS 14 or later with Swift 6, Xcode command line tools and Blood 0.0.22. From the repository root, run

```sh
tools/build-desktop.sh
open .build/Ichor.app
```

The build signs a local app bundle with Bloodletter and three sample pages. Open **Blue Orbit** from the Etching start page to try scrolling and zooming, or drop a trusted HTML file onto the window. Press **⇧⌘G** to open the [ChatGPT sidebar](#chatgpt-sidebar) beside the page.

Press **⌘L**, type `www.chat.com` and press Return. Bare domains use HTTPS. You can also paste a full `https://` or `http://` address. Web tabs share a temporary browsing session that ends when you quit Ichor. The ChatGPT sidebar has a separate session.

For local files, enter an absolute path, a path beginning with `~/` or a local `file:` URL. Bloodletter supports a [small subset of HTML and CSS](#fixture-language). Local pages can contain up to 64 KiB of source and render up to 8,192 pixels tall. PNG export and Ask About Page work only on local pages.

| Action | Shortcut |
|---|---|
| Open file or focus location | ⌘O or ⌘L |
| New tab or close tab | ⌘T or ⌘W |
| Back or forward | ⌘[ or ⌘] |
| Reload the page | ⌘R |
| Export the full rendered page as PNG | ⌘S |
| Show or hide ChatGPT | ⇧⌘G |
| Ask about the page | ⇧⌘K |

Use the View menu to zoom. For local files, resizing and zooming reflow the loaded snapshot. Reload to see changes on disk. The PNG contains the full page at its current layout width, up to 4,096 pixels.

### ChatGPT sidebar

Click the ChatGPT icon next to the sparkles or press **⇧⌘G** on any tab, including the start page. Ichor opens [ChatGPT](https://chatgpt.com/) in a resizable pane on the right. You can sign in there without an API key. Ichor uses its own WebKit session, separate from Chrome.

Drag the divider to resize the pane. The house and reload buttons in its header control ChatGPT. Closing the pane hides it. Reopen it to resume the same conversation, even after switching tabs. To sign out, use ChatGPT’s account menu.

The sidebar connects to ChatGPT when you first open the pane. It never attaches your local page automatically. To ask about a page snapshot, use the separate **Ask About Page** command.

### Ask About Page

Use the sparkles button to [ask ChatGPT or Claude about a page](#ask-chatgpt-or-claude-about-a-page). **Preview Request** shows the outgoing JSON locally. **Send** shares the question and rendered text, including text below the fold, with the selected provider. Both actions use the same loaded snapshot. Provider or question changes clear the preview. For live use, launch `.build/Ichor.app/Contents/MacOS/Ichor` from a shell that has the corresponding API key below. API charges may apply.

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

Ichor supplies two native, read-only plugins. They use the [OpenAI Responses API](https://developers.openai.com/api/docs/guides/text) and [Anthropic Messages API](https://platform.claude.com/docs/en/api/messages/create). Ichor cannot install the [ChatGPT Chrome extension](https://learn.chatgpt.com/docs/chrome-extension) or [Claude in Chrome](https://support.claude.com/en/articles/12012173-get-started-with-claude-in-chrome). These plugins have no account-session access, browser control or automation tools.

Build once and inspect both outgoing request bodies offline. No credentials are needed for previews.

```sh
blood build headless.main --opt 3 -o ichor
./ichor --plugins
./ichor --ask chatgpt examples/field.html 'Where did the light disappear?' --preview
./ichor --ask claude examples/field.html 'What time did the train leave?' --preview
```

| Plugin | Required environment variable for live requests | Default model | Optional override |
|---|---|---|---|
| `chatgpt` | `OPENAI_API_KEY` | [gpt-5-mini](https://developers.openai.com/api/docs/models/gpt-5-mini) | `ICHOR_OPENAI_MODEL` |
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
| [apps/desktop](apps/desktop) | SwiftUI window, WebKit browsing and Blood helper for local rendering and page questions |
| [apps/headless](apps/headless) | CLI entry point, file I/O, streaming PPM export and diagnostics |
| [engine/bloodletter](engine/bloodletter) | HTML parser, DOM, CSS, layout, paint, viewport text and rasterization |
| [plugins/chatgpt](plugins/chatgpt) and [plugins/claude](plugins/claude) | Provider endpoints, credentials, request formats and reply parsing |
| [packages/networking](packages/networking) | Shared HTTPS transport, status handling and response checks |
| [benchmarks](benchmarks) | Workloads, historical runs and the performance baseline |
| [tests](tests) | Cross-package integration and visual comparisons |
| [tools](tools) | Workspace checks and comparison drivers |
| [docs](docs) | Engine design and performance notes |

## Verification

On macOS with Python 3, run `tools/check-desktop.sh` to build and verify the signed bundle, render its examples and test navigation, snapshots, error recovery, sidebar link handling and both offline previews. Web navigation tests use a loopback server and never contact ChatGPT.

For a separate [desktop browsing comparison](tools/compare-web.py), build the app first, then run the following on macOS. Use a baseline with the same Swift source files and bundled resources.

```sh
mkdir -p .perf
python3 tools/compare-web.py f56c571 > .perf/web.jsonl
```

The runner opens seven alternating pairs of release builds using the baseline and working tree Swift sources. Each window submits 11 distinct addresses to a loopback site with a 40 ms response delay and caching disabled. The [trial](tools/WebTrial.swift) times address submission through layout and a verified JavaScript button click. `cold_ms` covers the first page in a fresh app. `repeat_ms` is the median for the next ten pages on that site. Each row includes the request wait time in milliseconds.

Sum the process footprints in `idle`, `first` and `last` for the total MiB at the start page, after the first website loads and after the last navigation. Each snapshot follows a 500 ms pause. These measurements include Ichor and its WebKit helpers. They do not measure peak memory, screen presentation time or the public internet.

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

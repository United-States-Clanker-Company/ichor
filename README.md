# Flint

An original browser engine design and a small, working Blood renderer. Start with the [engine design](DESIGN.md) for process boundaries, layout dependencies, JavaScript, rendering, security and the implementation plan.

Flint currently turns **trusted local fixtures** into pixels. Its own Blood code parses markup, computes styles, wraps text, lays out blocks, builds paint commands and draws them into an RGB buffer. Rendering is offline. The optional [ChatGPT and Claude plugins](#ask-chatgpt-or-claude-about-a-page) can send a question and a rendered text excerpt to one provider. Flint has no JavaScript runtime or embedded web view.

[![A local HTML page rendered by Flint, with a green headline and a station report](examples/field.png)](examples/field.html)

## Run it

The package pins [Anomaly Blood](https://github.com/anomalyco/blood) 0.0.22 and uses only its standard library. Run these from the package directory. If the installed compiler is outside your PATH, use `~/.blood/bin/blood`.

```sh
blood check
blood test
blood run
```

The default input is [field.html](examples/field.html). The output is `frame.ppm`, a 960 × 600 binary PPM. On macOS, `sips -s format png frame.ppm --out frame.png` converts it for easy viewing.

## Ask ChatGPT or Claude about a page

Flint 0.3 supplies two native, read-only plugins. They use the [OpenAI Responses API](https://developers.openai.com/api/docs/guides/text) and [Anthropic Messages API](https://platform.claude.com/docs/en/api/messages/create). Flint cannot install the [ChatGPT Chrome extension](https://learn.chatgpt.com/docs/chrome-extension) or [Claude in Chrome](https://support.claude.com/en/articles/12012173-get-started-with-claude-in-chrome). These plugins have no account-session access, browser control or automation tools.

Build once and inspect both outgoing request bodies offline. No credentials are needed for previews.

```sh
blood build --opt 3 -o flint
./flint --plugins
./flint --ask chatgpt examples/field.html 'Where did the light disappear?' --preview
./flint --ask claude examples/field.html 'What time did the train leave?' --preview
```

| Plugin | Required environment variable for live requests | Default model | Optional override |
|---|---|---|---|
| `chatgpt` | `OPENAI_API_KEY` | [gpt-5-mini](https://developers.openai.com/api/docs/models/gpt-5-mini) | `FLINT_OPENAI_MODEL` |
| `claude` | `ANTHROPIC_API_KEY` | [claude-haiku-5-5](https://platform.claude.com/docs/en/models/overview) | `FLINT_CLAUDE_MODEL` |

**To send a request**, supply the corresponding API key in your environment and omit `--preview`. API usage may incur charges. For example, `./flint --ask claude examples/field.html 'Summarize this page.'` prints the answer to standard output. Use `--plugins` to check which variables are set. It does not validate a key with the provider.

- Only `--ask` without `--preview` contacts a provider. Each call is independent and rereads the file. A previous preview stays local and does not freeze the file for later calls.
- The request contains the question, fixed instructions, model settings and text from complete cells in the 960 × 600 viewport. It excludes the file path, markup, CSS, hidden subtrees, same-color lines, cropped cells, and text beyond the viewport. Visible sensitive text can still be included. Check the preview before sharing. Your question is a command-line argument and may appear in shell history.
- The plugin starts `/usr/bin/curl` 8.3+ directly with its default config disabled, sends the JSON body on stdin and passes the selected key in a restricted child environment. It uses fixed HTTPS endpoints, no redirects or automatic retries, a 90-second timeout and a 1 MiB response limit. Only textual assistant replies reach stdout. OpenAI requests set `store` to false. Provider data policies still apply.
- For the live Blood surface, `Plugin.Claude.ask_page(surface.page, surface.width, surface.height, question, .Preview)?` uses the current edited document. Choose `Plugin.ChatGPT` for OpenAI or `.Send` to issue a request. The host supplies the environment and process services.

Run `python3 tools/test_plugins.py .` to test both transports using synthetic credentials and a loopback server. This builds a temporary copy with only the provider destinations and protocol changed. No real API call is part of the test.

### Make a paragraph grow

```sh
blood run -- examples/field.html edited.ppm 12 'The doors closed. A single red light slipped past the water tower and vanished into the pines. Somewhere down the line, a switch clicked back into place.'
```

The optional last two arguments select a text node and replace its contents after the first layout. Node 0 is the synthetic root. Each opening element and nonblank text run gets the next index in source order, excluding the stylesheet. The output path must end in `.ppm` and will be overwritten.

| Render | Nodes measured | Clean subtrees reused | Visible paint commands |
|---|---:|---:|---:|
| [First frame](examples/field.png) | 15 | 0 | 9 |
| [Longer paragraph](examples/edited.png) | 5 | 5 | 10 |

The paragraph gains a line. The footer moves down 16 pixels without recomputing its text. The layout cache stores local measurements. The paint traversal supplies the current position.

### Render successive edits

```sh
blood build --opt 3 -o flint
./flint --frames examples/field.html 12 'A train' 12 'B train' > sequence.ppm
```

This writes three concatenated P6 images to standard output, beginning with the original. Each edit applies to the preceding state. Consumers can read one 1,728,015-byte frame at a time. If a later edit fails, earlier frames remain in the stream and the process exits with an error.

Inside Blood, use `open_surface(html, width, height)?`, then `surface.edit(index, replacement)?`. Borrow the complete PPM via `surface.bytes()` until the next edit. Only changed pixels and displaced rows are updated. This path retains one RGB viewport. The default single-file CLI instead streams five rows at a time to a staged file for atomic replacement.

## Fixture language

- Use printable ASCII plus tabs, CR and LF. At most 64 KiB per input, 4,096 nodes including the root, 64 nested elements and 128 CSS rules. The CLI reads the file before checking its size. These limits serve the demo only.
- Optionally start with one `<style>…</style>`. Follow it with balanced block tags. Use lowercase letters, digits and hyphens for names. Only `id="name"` and a single `class="name"` are supported. Separate attributes with spaces. No comments, scripts, entities, void tags or HTML error recovery.
- Use a single tag, `.class` or `#id` selector per rule. Color and font size inherit. Supported properties are `color` and `background-color` in `#RRGGBB`, `padding` and `margin-bottom` in whole pixels from 0 to 4096, `font-size` in multiples of 8px from 8 to 128, and `display: block` or `display: none`.
- Text runs are separate blocks. Whitespace collapses, long words overflow, margins add without collapsing, and the bitmap font advances six pixels per eight pixels of height. The viewport clips the output. Unknown tag names are generic blocks. This subset does not implement web platform semantics.

## Evidence

```sh
blood lint
blood test --release
blood test --asan
blood test --seeds 64 -k 'incremental edits'
blood test --release --seeds 128 -k 'live pixels'
blood bench --samples 25 --min-ms 30
```

The [tests](engine_tests.blood) compare incremental output against a freshly parsed and laid out page, including paint commands and RGB pixels. They also compare clipped and unrestricted painting. The raster module has independent pixel tests. These checks detect cache errors. Shared mistakes in both paths need independent reference tests.

[Measured results and reproduction steps](PERFORMANCE.md) compare Flint 0.2 to the original Flint build. The plugin release has not been rebenchmarked. The built-in `bench_frame_retained` now includes pixel reuse. `bench_frame_redraw` keeps the previous layout-only reuse strategy for comparison. The historical build is included as [Flint-0.1.0.zip](Flint-0.1.0.zip).

## Source map

| File | Responsibility |
|---|---|
| [main.blood](main.blood) | Host I/O, command line and paint record |
| [dom.blood](dom.blood) | Document arena and restricted markup parser |
| [style.blood](style.blood) | Rule parsing, cascade and inheritance |
| [layout.blood](layout.blood) | Text edits, line breaking, retained geometry and paint list |
| [surface.blood](surface.blood) | Persistent pixel buffer, incremental updates and row movement |
| [stream.blood](stream.blood) | Bounded raster scratch and durable PPM output |
| [raster.blood](raster.blood) | Original bitmap glyphs, clipping, drawing and PPM encoding |
| [plugins.blood](plugins.blood) | Page excerpts, provider selection, request and reply adapters |
| [plugins_tests.blood](plugins_tests.blood) | Visibility, edited pages and response boundaries |
| [bench.blood](bench.blood) | Workload, differential measurement and benchmarks |

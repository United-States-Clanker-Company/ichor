# Bloodletter engine design

**Decision.** Build the web engine in Blood, beginning with a deterministic CPU renderer. Keep a single owner for the live web document. Let a separate compositor present complete revisions while the owner works on the next one. Cache layout in local coordinates so moving a paragraph can cost less than measuring it again.

**Status.** [The runnable slice](../README.md) handles local documents, a limited cascade, block layout, text edits and software paint in one process. The macOS app and CLI support [explicit page questions](../README.md#ask-chatgpt-or-claude-about-a-page) over HTTPS. A [document engine](#9-the-document-engine) draws extracted page content for reader mode, archives and export in a sandboxed helper. The desktop app uses WebKit for remote websites. The Bloodletter process model, web standards support, scripting, general web networking, GPU and isolation below are proposals. None should be assumed present in the executable.

## 1. What the engine owns

The proposed Bloodletter engine owns navigation policy, resource scheduling, HTML and CSS processing, the DOM, JavaScript execution, layout, hit testing, painting and composition. The embedding application owns windows, tabs, the address bar, history UI and user permission prompts. A host can be a headless test runner or a native app. It supplies surfaces and input without exposing window handles to page code.

Use native adapters for the OS sandbox, authenticated transport, font services, graphics drivers, audio and platform accessibility. The macOS app currently displays CPU-rendered pixels. Metal and system font shaping are future work. Maintain CPU rendering for tests and fallback. Keep the portable algorithms and the JavaScript VM in Blood. Bloodletter has no dependency on Blink, WebKit, Gecko, V8 or a web view.

```text
Host application
  │ navigate, input, resize                         ▲ prompts, titles, faults
  ▼                                                 │
Browser broker ── assigns document identities and owns the frame tree
  ├── network and storage service ── policy-filtered response streams
  ├── decoder workers ── bounded, validated image and font data
  ├── sandboxed renderer for each site isolation unit
  │     HTML ──► DOM ◄──► JS VM / event loop
  │               │
  │     CSS ──► styles ──► boxes ──► fragments ──► scene and hit data
  │                                               │
  └── compositor and GPU service ◄─────────────────┘
         │ combines surfaces from isolated frames
         ▼
      display
```

The broker owns the mapping from a frame to its live document and permitted process. A cross-site child submits a surface. Its parent receives a surface reference and permitted metadata, never the child's DOM or arbitrary pixel readback. Enforce same-origin checks even among documents placed in the same process. [Site isolation background](https://www.chromium.org/Home/chromium-security/site-isolation/)

### Current macOS host

The [SwiftUI window](../apps/desktop/macOS/Ichor.swift) owns tabs and navigation. Each [tab](../apps/desktop/macOS/Browser.swift) keeps a history cursor. For local files it keeps a snapshot and creates a fresh revision on navigation and reload. Width changes rerender the snapshot. A cancelled render or a result from a previous revision cannot replace the current frame.

HTTP and HTTPS addresses open in a [WebKit view](../apps/desktop/macOS/WebPage.swift) in the active tab. WebKit handles links, redirects and in-page history. When the tab leaves that view, Ichor saves the URLs in its history and releases the view. Web tabs share a nonpersistent data store separate from the sidebar. Remote content never enters Bloodletter or the page question plugins.

The [process adapter](../apps/desktop/macOS/Renderer.swift) passes a bounded document on stdin to the [Blood helper](../apps/desktop/main.blood). The helper computes the full layout height at the requested width and returns a binary P6 image. The adapter checks the header, dimensions and byte count before constructing a native image. This process boundary provides no OS sandbox. Open only trusted files.

For page questions the same helper takes the displayed snapshot and width. Preview and send are separate actions. Only send receives the selected provider's API key. The page's file path stays in the host.

The window owns one [ChatGPT session](../apps/desktop/macOS/ChatGPT.swift). It creates a WebKit view the first time the user opens the sidebar. The view stays alive across tab changes and while hidden. It receives no local page data or plugin credentials. Top-level navigation stays on ChatGPT and sign-in hosts. Clicking other web links opens them in the default browser. The bundled [ChatGPT icon](../apps/desktop/macOS/Artwork/ChatGPT.png) is the [site favicon](https://chatgpt.com/cdn/assets/startup-v2/optimized/assets/favicon-48x48.7d42b2e65f.png).

### Proposed host contract

| Message | Meaning and lifetime |
|---|---|
| `Navigate(frame, url, initiator, disposition)` | Broker authenticates initiator from the connection, allocates a navigation ID and reevaluates redirects. Old content stays visible during provisional loading. |
| `Commit(frame, navigation, document, policy)` | Switch document authority once response and isolation checks succeed. Retire old input targets, cancel old work and revoke resource handles. |
| `SetViewport(frame, width, height, scale, revision)` | Update CSS viewport, backing scale and responsive queries. Coalesce superseded unobserved sizes. |
| `Input(surface, presentedRevision, sequence, event)` | Route using the presented hit tree. Revalidate the target and current document before dispatch. Preserve event order. |
| `Present(document, revision, scene, hitTree, fences)` | Validate resources and quotas, install a consistent scene, acknowledge presentation and release replaced resources after their last GPU fence. |
| `Close(frame)` | Revoke capabilities even if the renderer has stopped responding. Duplicate closes are harmless. |

Use bounded queues. Replace obsolete visual work first. Never silently drop ordered control messages, keyboard events or network bytes. Apply backpressure to stream producers and isolate stalled consumers.

## 2. Data ownership in Blood

The renderer's event loop is the only writer to its document arena, JS heap and style inputs. A borrowed node view must end before calling script, crossing a task boundary or resizing the arena. Keep indices in hot traversals and validated identities at asynchronous boundaries.

Proposed Blood records for the next revision follow. The executable uses smaller document-local indices because it has no slot recycling or concurrent workers.

```blood
@derive(Copy, Eq)
struct NodeKey { document: u64, slot: u64, generation: u64 }

@derive(Copy, Eq)
struct Revision {
    document: u64, mutation: u64, viewport: u64,
    sheets: u64, resources: u64
}

@derive(Copy, Eq)
struct Constraints {
    available_inline: i64, available_block: Option<i64>,
    writing_mode: u8, break_token: u64, exclusions: u64
}
```

On removal, a detached node may still be reachable from JS. Only reclaim a slot after all roots are gone. Increment its generation before reuse, retiring slots on counter exhaustion. Allocation identity is separate from whether the node is still connected to a document.

Keep parser buffers, style tables, fragment storage and the JS heap distinct. Intern repeated names per document. Index hostile strings using a seeded map. Use checked integer bounds before converting signed lengths to unsigned storage sizes. Store CSS geometry in signed 64-bit units of 1/64 CSS pixel with explicit supported ranges. Round transformed edges consistently at the raster boundary.

In the current workspace, Bloodletter has no system capabilities. The headless CLI handles filesystem and terminal I/O. Ichor and the assistant plugins use the environment and process services to prepare and send requests. The full renderer receives narrow services for resource requests, timers and scene submission. No general file, socket or native-code capability crosses into script. Use owned immutable batches for workers. A worker returns its input revision alongside the result. The owner drops stale results even when cancellation raced with completion. Start single-threaded, then parallelize independent shaping, decoding and tile work when profiling justifies it. [Blood concurrency guide](https://github.com/anomalyco/blood/blob/dev/docs/guide/concurrency.md)

## 3. From bytes to a live document

1. The broker resolves the URL, applies navigation and request policy, selects a storage partition and requests a stream. Implement [Fetch](https://fetch.spec.whatwg.org/) behavior in the resource layer. Check redirects, credentials, mixed content, CSP, CORS and response visibility separately. Enforce response filtering before delivery. Keep opaque responses opaque.
2. An incremental decoder maintains encoding state across chunks. A resumable tokenizer and tree builder follow [HTML parsing](https://html.spec.whatwg.org/multipage/parsing.html). Test token splits, implied elements, tables, foreign content and malformed nesting. Cap decoded bytes, queued tokens and per-document memory. Resource exhaustion is a controlled navigation failure.
3. A speculative scanner can enqueue likely resources under broker policy. It cannot mutate the DOM or execute code. Revalidate base URL, policy and request identity before consuming a speculative result.
4. Parser-blocking scripts save tokenizer state, insertion point and open elements, then yield until dependencies are ready. Release all Blood views before entering JS. A nested `document.write` can change the input stream. Resume only if the document is still current.
5. Build CSS rule indexes by the rightmost selector key. Match candidates against DOM ancestry and state. Resolve origins, importance, layers, specificity and source order per property, then handle inheritance and computed values. Keep dynamic dependencies for custom properties, container queries, fonts and viewport units. [CSS cascade](https://www.w3.org/TR/css-cascade-5/#cascade-sort)

## 4. The performance decision

Separate **measurement** from **placement**. Each fragment holds local dimensions, line runs, baselines, ink overflow and relative child offsets. Placement composes ancestor offsets. A block moving vertically can keep its previous line runs if its constraints and dependencies remain valid.

The single-file path stores one entry per node and reuses it when its width is unchanged and the node is clean. Its only mutation is replacing text, which marks the text node and ancestors dirty. Each dirty parent visits direct children, adding their current heights. A clean child returns its cached height without descending. Paint determines absolute positions afresh.

```text
Example edit in field.html                    Layout work
#document                                     measured
└─ main                                       measured
   ├─ header                                  reused
   ├─ h1                                      reused
   ├─ h1.accent                               reused
   ├─ section                                 measured
   │  ├─ h2                                   reused
   │  └─ p                                    measured
   │     └─ text node 12 grows by one line    measured
   └─ footer                                  reused, placed 16 px lower
```

This costs the sum of the child counts along the dirty path plus new line breaking. A flat list can still take linear time. For long, independently sized block sequences, use a tree of subtree height sums to update offsets and find the first visible child. Introduce that index only if measurements on flat pages justify its update and memory costs.

### Live pixels in version 0.2

The single-file path renders a small horizontal strip at a time from the same paint commands. It can discard each strip after writing it. The live path owns one contiguous pixel buffer and keeps it synchronized with its document. The two paths share the rasterizer.

For a visible edit the live surface measures the changed text at its existing width. Each ancestor changes height by the same amount because the current layout only adds heights and nonnegative gaps. When line count is unchanged, compare rendered lines, erase changed cells with their inherited backdrop and repaint the differing text. An overflowing word can cross a background boundary, so repaint its full band. When the text grows or shrinks, move the visible suffix with an overlap-safe copy before repainting the text and any newly exposed bottom rows. Edits outside the viewport still update layout.

These shortcuts require fixed cells, opaque colors, forward flow and no overlap between adjacent blocks. A new layout feature that breaks any of these conditions must invalidate the shortcut or supply a new proof of safe reuse. [Measurements and limits](PERFORMANCE.md) cover the two paths.

### Extending reuse to real CSS

The full engine generates zero or more boxes per element and zero or more fragments per box. Support anonymous boxes, pseudo-elements, split inlines and fragmentation explicitly. The [CSS display model](https://www.w3.org/TR/css-display-3/#intro) guides box generation.

Key a measured result by box identity, relevant computed style, content version, constraints, font and image metrics, and the versions of dependencies it actually read. Record incoming float exclusions and break state. Cache local geometry independently of placement only when position cannot affect those inputs. If reuse cannot be established, recompute the enclosing formatting context. Unclear dependencies force a full pass.

| Change | Earliest work to redo | Reuse condition |
|---|---|---|
| Text edit | Line breaking, then affected ancestors | Following siblings can move intact when their constraints hold. |
| Foreground color | Style and paint | Computed metrics, generated content and geometry remain equal. |
| Font becomes available | Shaping and layout of dependent runs | Recheck fallback metrics and propagate baseline or size changes. |
| Width or writing mode | Query resolution, style and layout | Descendants can reuse only with equal computed inputs. |
| Class or DOM structure | Selector dependencies, including sibling and ancestor matches | Account for `:has()` and structural selectors, then diff computed properties. |
| Transform or opacity | Property tree and composition when eligible | Reuse raster content only if clip, resolution and effects permit. |
| Scroll | Scroll transform, hit testing and exposed tiles | Require compositor eligibility and correct handling of blocking input listeners. |

Implement normal block and inline formatting first. Shape text into glyph clusters with fallback fonts, script direction, bidirectional ordering and Unicode line breaking. Cache runs by text, font instance, features, language and direction. Then add floats, positioned boxes, flex, grid, tables and fragmentation. Each formatting context must expose intrinsic sizes and overflow to its parent.

## 5. JavaScript, scheduling and visibility

Build a Blood lexer and parser, scope resolver, bytecode compiler, bytecode verifier and register interpreter. Begin with tagged values and explicit call frames. Add object shapes and inline caches only with invalidation on prototype or descriptor changes. Keep executable memory disabled initially. Use [ECMAScript](https://tc39.es/ecma262/) and [Test262](https://github.com/tc39/test262) for semantics.

Blood's native ownership model cannot alone reclaim cycles among page objects, listeners and DOM wrappers. Use a nonmoving tracing collector for JS objects and script-visible native nodes. Trace globals, stacks, live documents, queued callbacks, pending promises held by the host and temporary native roots. Preserve wrapper identity per realm. Trace listeners and DOM edges in both directions. Handle weak collections with ephemeron processing. Start with stop-the-world tracing at explicit safe points and measure pauses before introducing incremental collection.

A renderer event loop preserves ordering within each task source. Perform required microtask checkpoints, including after script callbacks where specified. At a rendering opportunity, apply pending viewport and scroll steps, run animation callbacks in the specified order, resolve style and layout and process the depth-limited resize observer loop. A callback may mutate the tree again. A script reading geometry must synchronously flush required work on the owner, even when workers are behind. Avoid invoking script while a partial layout is installed. Follow the [HTML rendering algorithm](https://html.spec.whatwg.org/multipage/webappapis.html#update-the-rendering), [CSSOM View](https://www.w3.org/TR/cssom-view-1/) and [Resize Observer](https://www.w3.org/TR/resize-observer/).

### Publishing a frame

1. Freeze an ordered scene from one revision. Bundle paint commands, clip and transform trees, scroll metadata, hit regions and an accessibility update with that identity. DOM order alone does not implement CSS stacking order.
2. Diff stable paint items. Damage includes old and new ink bounds expanded for effects. Retire deleted items. Raster only affected tiles, prioritizing visible ones. Keep the CPU backend as a reference. Evaluate 256 × 256 device-pixel tiles first, then tune from traces.
3. The compositor validates handles and frame ownership. Atomically install the scene with matching hit data after required resource fences signal. On a missed deadline retain the prior complete scene if it still belongs to the displayed document. Never carry a retired document's scene or targets across a navigation commit.
4. Compositor scrolling updates the transform used for both drawing and hit testing. Reconcile input by sequence number to prevent double application on a later main-thread commit. Fall back to owner dispatch for cancelable events requiring script.
5. When memory is tight, evict offscreen tiles, reusable shape results and inactive layout caches before live state. Recompute on demand. Recover from GPU loss by rebuilding from the last valid scene. Rebuild from live state if the scene was evicted.

At 120 Hz, successive display opportunities are about 8.33 ms apart. Measure input timestamp to presentation fence, missed opportunities, cold first paint, long tasks, GC pause time and peak resident memory separately. A CPU microbenchmark does not predict display latency.

## 6. Security and failure containment

**Restrict Bloodletter's HTML path to trusted local documents.** The [document engine](#9-the-document-engine) takes untrusted content, but only as a `PageDocument` and only inside its sandbox. Its page loading and rendering remain offline. The host alone can dispatch a question to an explicitly selected provider through the system TLS client. Blood's [security notice](https://github.com/anomalyco/blood/blob/dev/.github/SECURITY.md) describes ownership checker gaps and unaudited cryptography. Treat a compromised renderer as part of the threat model. Native ownership checks and typed effects are useful engineering tools, but the operating system must enforce isolation.

- Start renderers under a deny-by-default OS sandbox, with broker-created IPC handles and no ambient filesystem, device or network authority. Separate the browser's UI from content surfaces. Never trust a renderer's claimed origin, user activation or permission grant.
- Have the network service use maintained system TLS and certificate validation. Partition cookies, caches and storage according to top-level site and origin policy. Block prohibited response bytes before IPC. Enforce quotas, bounded redirects, cancellation and decoded size limits.
- Validate message lengths, enums, handle generations, dimensions and allocation products before use. Copy or seal shared buffers before validation results can become stale. Decode risky media and fonts in constrained workers. Revalidate compositor commands. Keep native adapters small and independently reviewed.
- Guard navigation, input and asynchronous completions against stale document IDs. A renderer crash discards its resources and shows a host-controlled error view. An unresponsive script can trigger a user-visible stop action. Do not resume arbitrary partially executed JS after forced termination.
- Before any public browsing, require isolation tests, hostile-input testing, independent review of native and compiler risks, and a working update and rollback path. Until then, run standards tests in a contained lab.

## 7. Build order and acceptance gates

| Stage | Build | Evidence required to advance |
|---|---|---|
| 0 · Implemented | Local parser, cascade, wrapped blocks, retained layout and software pixels | Repeated edits match full recomputation. Clipped paint matches unrestricted paint. Record cold and warm work counts. |
| 1 · Static documents | Streaming HTML tree builder, indexed CSS, separate box tree, system text shaping | Vary chunk boundaries and compare trees. Match selected HTML, selector, block and text references with fixed test fonts. |
| 2 · Isolation | Broker, renderer sandbox, private test HTTP origins, resource service | Cross-site frame isolation, stale navigation, redirect, cookie partition and renderer death tests pass. |
| 3 · Scripted documents | Interpreter, collector, DOM bindings, input, focus, event loop and accessibility | Publish Test262 and DOM results. Check geometry reads after edits, detached nodes, parser reentry, observer loops and keyboard navigation. |
| 4 · Interactive rendering | Retained scenes, tile cache, GPU, async scroll and frame tracing | CPU and GPU references agree within documented tolerances. Input lands on the presented target through scroll and resize. Track p50 and p95 latency. |
| 5 · Compatibility | Remaining formatting modes, forms, workers, canvas, media, SVG and web APIs | Publish suite results by feature, harden the sandbox and complete security review before external browsing. |

Pin a [Web Platform Tests](https://web-platform-tests.org/writing-tests/reftests.html) revision, fonts, viewport, scale, locale and clock. Include pass, fail, timeout, crash, skipped and unsupported counts against a declared denominator. Keep a separate full recomputation mode. Replay generated edits, deletions, moves, font arrivals and resizes, comparing fragment geometry, hit targets and pixels after every step. Save a minimal reproducer on disagreement.

For performance, keep both flat and nested pages, whole-page invalidations and edits that change no geometry. Alternate baseline and candidate runs on the same machine. Report time, memory and work counts including the cost of maintaining caches. Prefer the simpler path if the cache regresses representative workloads.

**Next implementation.** Replace the balanced-tag reader with a resumable tokenizer and tree builder. Feed identical fixtures one byte at a time, at arbitrary split points and as one buffer. Require identical trees and downstream output for the supported subset, then add malformed-input reference cases. This expands the set of documents Bloodletter can understand while keeping the existing renderer useful.

## 8. Native assistant plugins

[Ichor](../apps/ichor/plugins.blood) selects the provider and delivery mode. A user can request an offline preview or explicitly send a question. The [headless host](../apps/headless/main.blood) reads the fixture and lays it out at the same width used for rendering. A live caller can pass an edited surface directly to `ask_surface`.

[Bloodletter](../engine/bloodletter/paint/excerpt.blood) extracts text from its paint list. It rejects stale layout, excludes hidden or clipped cells and limits text to its backdrop. The engine has no access to credentials, assistant responses or network services.

The [ChatGPT](../plugins/chatgpt/provider.blood) and [Claude](../plugins/claude/provider.blood) plugins own their endpoints, model selection and JSON formats. Their [shared transport](../packages/networking/transport.blood) supplies the selected credential to the system TLS client. The [integration test](../tests/integration/test_plugins.py) exercises both paths on loopback with synthetic credentials. Live account access, billing and model availability remain outside the test.

## 9. The document engine

Reader mode, offline archives, previews and export start from a [`PageDocument`](../apps/desktop/macOS/Core/PageDocument.swift), which holds prose, tables, code and figures and nothing that can act. [Bloodletter](../engine/bloodletter/document) decodes it, sets it in supplied TrueType fonts, and draws device-pixel bands or a PDF. It is separate from the HTML path above and shares only its rectangle fill.

```text
PageDocument ──► decode ──► typeset(width, size, fonts) ──► Scene ──► band(rows)   RGB
   JSON          strict         1/1024 point units              ├────► geometry     text ranges, carets, links
                                                                └────► export_pdf   pages, embedded fonts
```

- **One walk places every character.** `Fonts.step` applies kerning and advances. Measuring, painting, selection geometry and PDF export all call it, so they cannot disagree about where a letter is.
- **Layout ignores the display scale.** Horizontal lengths are 1/1024 point. Vertical lengths are whole 1/64 points, the unit CSS engines use. Baselines land on whole device rows and glyphs on quarter pixels.
- **Nothing disappears.** Long code lines wrap under a hanging indent, long words break between letters, and wide tables shrink to 70% before their words break. A table that still cannot fit is refused. Alternative text takes the place of a picture that has no pixels.
- **Refusals are part of the contract.** Layout counts every character that no font can draw. Scripts that need joining, reordering or right-to-left order always count, even when a font has their glyphs. The host then uses WebKit.

### Limits on untrusted input

Documents: 4 MiB, 2 MiB of text, 20,000 blocks, 16 levels, 64 table columns, 200,000 cells. Unknown fields, repeated fields, unknown kinds and content on a kind that never shows it are refused. Fonts: 8 MiB each, with every table checked when opened and every outline checked before its first use. A damaged glyph counts as missing. Pictures: 128 MiB together. A band is at most 48 MiB, a layout 400,000 lines, an export 5,000 pages.

### The reader helper

[`BloodletterReader`](../apps/reader/main.blood) serves one document over stdin and stdout. A frame is a big-endian `u32` payload length, a kind byte and the payload. Each request gets one reply, in order.

| Request | Payload | Reply |
|---|---|---|
| `F` font | `u8` role, TrueType bytes. Roles: 0 body, 1 italic, 2 bold, 3 bold italic, 4 mono, 5 display, 6 symbols | `K` |
| `I` picture | `u32` id, width, height, then RGB bytes | `K` |
| `D` document | PageDocument JSON | `K` |
| `L` layout | JSON: `width`, `scale`, `size`, `measure`, `margin`, `leading`, `colors` | `M` JSON: `height`, `pixel_width`, `pixel_height`, `lines`, `missing`, `unknown`, `blocks` as `[id, y, height]` |
| `B` band | `u32` top and row count, in device pixels | `P` `u32` width, height, then RGB bytes |
| `G` geometry | as `B` | `T` JSON lines: block `b`, UTF-16 offset `o` and length `n`, `x` `y` `w` `h` in points, carets `c`, link `l`, picture `p` |
| `X` export | JSON: `page_width`, `page_height`, `margin`, `size`, `leading`, `colors` | `X` PDF bytes |

A refused request gets `E` with a `code` of `malformed`, `unsupported`, `limit` or `state`, and the session continues. Broken framing gets the code `framing` and ends it.

[`DocumentRenderer`](../apps/desktop/macOS/Reader/DocumentRenderer.swift) starts the helper through `sandbox-exec` with an empty environment and a profile that denies everything except running that one executable and listing `/`, which the system loader does before the first instruction. It checks every reply and kills a helper that passes its deadline. The [integration test](../tests/integration/test_reader.py) runs a [probe](../tests/visual/document/probe.c) under the same profile. File reads, writes, sockets, services, signals, `fork` and `posix_spawn` all succeed without the profile and all fail with it. This has been exercised on macOS 27.3 only.

### Fonts

Literata sets text and JetBrains Mono sets code. Both are static instances of [google/fonts](https://github.com/google/fonts) sources. IchorSymbols merges the arrows, operators, shapes and dingbats they lack from two Noto fonts. All are under the SIL Open Font License, and none reserves its name. [`make_fonts.py`](../tests/visual/document/make_fonts.py) records the revision, digests and axis values and rebuilds the same bytes. The title uses Grenze Gotisch when it covers every character and bold Literata otherwise.

### Not supported

Right-to-left text, Arabic, Indic and Southeast Asian scripts, Chinese, Japanese and Korean with the bundled fonts, color emoji, ligatures, hyphenation, justification, bold code, syntax colors, OpenType CFF fonts and stacked accents. PDFs have no bookmarks or accessibility tags.

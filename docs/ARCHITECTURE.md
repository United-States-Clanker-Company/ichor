# Ichor architecture

Ichor has one [Blood workspace](../workspace.blood), a local [Swift package](../apple/Package.swift) and three [shared application schemes](../Ichor.xcodeproj/xcshareddata/xcschemes). Each target links exactly one live browsing engine. The hosts supply the platform view, application lifecycle, input, file exchange and memory budgets.

## Products

| Scheme | Host | Live pages | Article layout |
|---|---|---|---|
| Ichor Mac | [AppKit](../apps/macos) | BloodletterWeb | Sandboxed helper |
| Ichor iOS | [UIKit](../apps/ios) + [Standard](../apps/ios/Standard) | WebKitWeb | Static Blood library |
| Ichor iOS Experimental | UIKit + [Experimental](../apps/ios/Experimental) | BloodletterWeb | Static Blood library |

The iOS targets compile different engine bindings against the same screens. Each binding supplies concrete page and profile types and handles presentation, downloads and engine callbacks. Each app has a separate identifier and App Group. The standard app keeps WKWebView in the view hierarchy for scrolling, editing and website rendering. The experimental build and Mac host never link WebKit, WebCore, JavaScriptCore or SwiftUI. [Product checks](../tests/apple/products.py) examine actual executable dependencies, symbols and packaged resources. See [distribution constraints](APPLE-DISTRIBUTION.md).

[Shared resources](../tools/apple-resources.sh) and the [Mac helpers](../tools/mac-helpers.sh)
are built before packaging. The Xcode resource phases declare their
generated preview, directories and Mac executables as outputs. This keeps
signing downstream of those phases, including when a simulator change
recompiles the app icon without relinking the executable.

## Code ownership

| Library | Responsibilities |
|---|---|
| [IchorCore](../apple/Sources/IchorCore) | Tab and workspace state, navigation, profiles, settings, persistence, validation, Recall, lifecycle rules and session operations. Uses Foundation, Core Graphics and SQLite without UI or a live engine. |
| [IchorMetal](../apple/Sources/IchorMetal) | Metal device and command queue, pipelines, textures, glyph atlas, retained primitives, clips, transforms and frame submission. Accepts a layer or an offscreen render target. |
| [IchorUI](../apple/Sources/IchorUI) | Palette, Etching playback, illustrated samples, Gothic wordmark, site badges, button, tab and address treatments. Hosts supply sizes and interaction state. |
| [IchorReader](../apple/Sources/IchorReader) | Document session transports, scene decoding, layout and selection geometry, pictures, reading position, saved copies, highlights and PDF output. |
| [BloodletterWeb](../apple/Sources/BloodletterWeb) | Profile-local networking, navigation, HTML extraction through the document session, links, controls, find, passage reveal and live scene state. |
| [WebKitWeb](../apple/Sources/WebKitWeb) | WKWebView and website data stores, isolated page script, document capture, history, dialogs, downloads and process recovery on iOS. |

AppKit owns panes, menu and shortcut dispatch, window focus, keyboard and pointer handling, research and automation. UIKit owns the bottom bar, sheet detents, wide sidebar, native text editing and keyboard avoidance, accessibility containers, document selection, app switcher cover and share sheet. Both consume the same [assets](../assets). Screen geometry stays with its host.

An iPad window with regular horizontal size class and at least 780 points
of width can keep the tab list beside the page. Smaller windows use the
phone sheet. On iPadOS 26 and later the page, panel heading and search
results use [corner-aware layout regions](https://developer.apple.com/videos/play/wwdc2025/282/)
to clear the system window controls when a window floats.

## Tabs and navigation

[BrowserSession](../apple/Sources/IchorCore/BrowserSession.swift) owns the workspaces, one context per profile, the closed list and the order of disk writes. A workspace owns its tabs. A [tab](../apple/Sources/IchorCore/Tab.swift) has a stable identity and exactly one content state. Only its web case holds a live page. Reader may cover a live page or display a document with no live page. Replacing the reader closes the old session.

A [PageContext](../apple/Sources/IchorCore/LivePage.swift) creates the concrete page from an address, an engine session with an address fallback or a new empty window. A LivePage owns its engine history, loading and failure state. It exposes navigation, capture, reading position, find, reveal, protections and restoration. A missing match count or session remains optional. The core asks the engine which addresses a restoration blob might revive when filtering it for deletion. Engine-specific objects, native view delegates and transfer tasks stay outside the core.

| Lifecycle | What stays | Return path |
|---|---|---|
| Active | Visible page or document | Already displayed |
| Warm | Hidden live content | Reattach the view or scene |
| Suspended | Address history and optional engine bytes | Restore the session or load the address |
| Archived | Address history and a key into the library | Read stored session state on demand |

- A tab revision identifies its content. Each load has a navigation ID that survives redirects. A visit identifies the committed document. A stopped provisional load, a dismissed error or an attachment can leave the previous visit on screen. Capture and reveal operations check both the navigation and the visit after awaiting work.
- A single save pairs the tab record with the permitted engine payload. When a page withholds that payload, Ichor writes the permitted Back and Forward addresses into the record and keeps the right cursor. It never rebuilds form data or POST requests from those addresses. Forgetting a redirect checks the initial address as well as its destination.
- A mobile attachment needs its page until the transfer completes. If the request produced no document, the tab excludes that address from restoration and returns to Start. A shared link that cannot become an article remains available to retry or discard.
- Only hidden tabs rest. [EvictionPolicy](../apple/Sources/IchorCore/Lifecycle.swift) ranks unprotected pages using idle time, cost and pinning. Editing, playback, capture, downloads, offline saves, loading, linked pages, outstanding prompts, automation and the user's keep-awake choice protect a page. A final check before eviction covers changes during suspension.
- Mac normally allows six or twelve hidden live tabs with a 30-minute idle limit. iOS allows three or six with a 15-minute limit. The memory allowance falls to a quarter on warning and zero on critical pressure. An engine's byte estimate can exclude memory in system processes.
- Mac receives dispatch memory pressure events. iOS runs a sweep on the way into the background and a critical sweep on memory warnings. The scene saves positions and persistent tabs in a bounded background task. No hidden tab needs its own display link.

### Page gestures

[UIKit recognizers](../apps/ios/Browser/Navigation.swift) use the outer
20 points of the page, including the edge next to a sidebar. The scroll
view waits for the horizontal recognizer to decline a vertical drag.
Releasing a short drag restores the live surface. A completed swipe runs
the same tab command as Back or Forward. In Reader, Back first uncovers
the underlying article. On a live site WebKit traverses its own history.

The standard app disables [WebKit’s built-in swipes](https://developer.apple.com/documentation/webkit/wkwebview/allowsbackforwardnavigationgestures).
In simulator tests the built-in gesture missed the inset edge on iPad.
On an iPhone SE it previewed the preceding page but cancelled without
a navigation callback even after a drag across 92% of the width.
The same swipes completed with the recognizer attached to the page.

### Reading positions

Opening a remembered passage protects the prior reading position at commit, even when the tab changes visibility before its images finish loading. On iOS, the reveal waits for the selected page to be visible in the foreground. A new navigation cancels that intent.

Before navigating from live Reader, the tab aligns the underlying page
with the Reader's scroll fraction. This happens before the engine records
its Back entry. Recall can keep the more precise passage until the visit
ends. If navigation stops and the user scrolls, the new position takes
precedence. Opening a saved passage on the live site preserves the
temporary visit's protection.

BloodletterWeb resolves the block at the top of the viewport when the
host requests a reading position. It also records the position before a
failed reflow discards the last usable layout. This lets a phone keep its
place when a table no longer fits after rotation. A new visit clears the
fallback. [VisitRecorder](../apple/Sources/IchorCore/Recall/VisitRecorder.swift)
normalizes passage starts away from the main actor and checks the page
and visit again before installing them.

An early WebKit layout can report a provisional height even after a
navigation finishes. A pending position waits for a scrollable document.
WebKitWeb sends the scroll to the web process before a subsequent load
can record the Back entry. Both the document and the native scroll view
use the viewport above the toolbar. The completion checks the visit,
navigation, address and requested fraction. A new destination, a drag or
a successful Find takes priority over a pending restoration.

Ordinary tab state keeps its existing engine format. A regular live tab in Reader can wrap that opaque state with its URL and reading position in a versioned property list. The engine sees only its own bytes. The tab retains a pending position through an interrupted restoration until a matching Reader installs, fails or is superseded. The restore checks the navigation and final URL. Sensitive documents and temporary passage visits never produce this wrapper. Suspended private tabs keep their positions in memory. Saved copies use their profile's Recall database.

When the viewport or type size changes, the Reader remembers the character
or picture at the top of the text column and the offset into its line.
It keeps that anchor across repeated reflows until the reader scrolls, finds
text or follows a passage. Recomputing the anchor from each new line start
can move the text backward a few words at every rotation.

Reader and BloodletterWeb use the same [document matches](../apple/Sources/IchorReader/DocumentGeometry.swift).
Each match names a block and a UTF-16 range. Find follows the first
matching line as the viewport changes. This matters near the end of a
page where the result initially fits only by scrolling to the bottom.
Keeping the bottom fixed as the keyboard rises can hide the result.
Scrolling manually gives control of the position back to the reader.

## Document and GPU lifetime

The [engine](../engine/bloodletter) has no Apple, provider, application, network or system-service dependencies. It owns deterministic layout and glyph coverage. The [shared Blood session](../packages/reader-session) accepts bounded requests. Mac runs [BloodletterReader](../apps/reader) behind a deny-by-default sandbox with a pipe transport and a host timeout. The separate [desktop helper](../apps/desktop-helper) handles local fixture rendering and explicit provider requests. The iOS apps call the [C interface](../packages/reader-ffi) in process. The static library shares the app's fault domain. A fatal library failure can end the application. See [buffer ownership, limits and parity tests](BLOODLETTER-ABI.md).

The common boundary for article content is a validated [PageDocument](../apple/Sources/IchorCore/PageDocument.swift).
It contains text, links and document structure. Executable controls stay
outside this representation. Standard iOS collects article markup in a
separate WebKit content world. Both engines use Bloodletter to extract
the article. [PageCapture](../apple/Sources/IchorCore/LivePage.swift)
checks the source address, validates the document and preserves any
sensitivity flag from either the host or the extractor. The capture is
immutable. Reader, offline pages and Recall consume the same structure.
Desktop research only receives user-selected sources.

The Bloodletter extractor keeps the document URL separate from its
[HTML base URL](https://html.spec.whatwg.org/multipage/urls-and-fetching.html#document-base-url).
It resolves links, images and form actions against the first applicable
base, including [dot segments](https://url.spec.whatwg.org/#double-dot-url-path-segment)
in the path. A query or fragment never supplies a directory. Unsupported
schemes cannot turn into relative paths. The Mac and experimental hosts
pass tapped URLs to BloodletterWeb, which finds the visible link’s window
and download attributes after percent encoding.

For [HTML submissions](https://html.spec.whatwg.org/multipage/form-control-infrastructure.html#form-submission-algorithm),
a missing or empty action resolves to the original document. An invalid
destination stops the submission. An explicit form owner can refer to a
form later in the document. Return uses the first associated submit button
or the sole eligible input when there is no button. The independent engine
supports GET and URL-encoded POST. It checks button overrides before
validation and sends fields in document order. Mac automation uses the
same decision for approval and checks it again before sending. Standard
iOS leaves live form submission to WebKit.

[PictureReader](../apple/Sources/IchorReader/Pictures.swift) accepts the
first 40 image references. It starts up to four cookie-free HTTP requests,
limits each file to 12 MiB and applies the same address policy on redirects.
Each request gets at most eight seconds within a shared 15-second deadline.
The next request starts when the next image in document order has been
consumed. Decoding runs off the main actor, one image at a time, with a
48 MiB budget for retained RGB. Failed images leave their IDs unused.
ImageIO applies the camera orientation before layout. A zero dimension
in a figure asks Bloodletter to use the decoded size or derive the
missing side from the aspect ratio. A saved copy uses only stored pixels.

- A Reader opens one layout session per document. Resizing replaces its requested style. The worker checks the latest style between layout, scene decoding and text geometry so stale results never reach the screen.
- A layout has one revision. A matching BLSC scene carries commands and glyph coverage. A subsequent layout invalidates the old revision. Scrolling changes the viewport and reuses the scene. Reflow changes geometry.
- IchorMetal owns glyph and image textures. A document's masks are keyed by session, epoch and mask ID. Retained drawing references the appropriate texture generation. Retiring a document releases its mask entries. Browser tabs issue no Metal calls.
- Each renderer bounds outstanding submissions with three frame slots. A submitted command retains its semaphore and returns the permit on completion, even if the surface and renderer disappear first. An abandoned submission returns its permit immediately. Instanced draws use base instances for subranges and per-layer scissor rectangles.
- UIKit uses a CAMetalLayer-backed view and AppKit uses its own layer host. Each requests a drawable for an actual update. Etching advances while visible and enabled. Reduced motion gives it a still frame.
- A reused table cell can change position and content in the same layout pass.
  Its Metal layer [presents in the current Core Animation transaction](https://developer.apple.com/documentation/quartzcore/cametallayer/presentswithtransaction)
  so the old pixels cannot move to the new row. Other surfaces present
  directly from their command buffer. Search inserts delayed Recall and
  history matches below the current results, keeping the active cell in place.

The [shader source](../apple/Sources/IchorMetal/Ichor.metal) lives in IchorMetal. When Xcode’s Metal compiler is available, the resource step builds a library for the selected platform. The simulator and device require different libraries even though both use arm64. SwiftPM also embeds the same source for standalone clients and machines without the compiler. Mobile launch starts pipeline preparation while the app opens its library. A single immutable set of pipelines serves every surface.

Start shows a small preview derived from the full engraving at build time. It replaces the preview as soon as the full still or a movie frame is ready. Each [Etching movie](../apple/Sources/IchorUI/VideoBackdrop.swift) owns its queue, loop, observers, outputs and texture cache. The looper [copies its player item without outputs](https://developer.apple.com/documentation/avfoundation/avplayerlooper/loopingplayeritems). Each copy gets an output before the loop reaches it. Stopping playback [detaches those outputs](https://developer.apple.com/documentation/avfoundation/avplayeritem/remove(_:)-46b1r) before clearing the queue so Core Media can release the associated timing objects.

Retained layers and submitted command buffers keep both the Core Video wrapper and its cache alive through GPU completion. Releasing a frame returns its backing to the cache before dropping the cache reference. Stopping the player releases the pool once its last frame retires.

## Persistence and privacy

History, recent pages and recently closed choices belong to their originating profile. A profile change invalidates outstanding queries and resets the iPad sidebar, including while it is editing tabs or showing closed items. If the regular library cannot open, iOS announces a temporary private session. Closing its last tab replaces that entire session, including its cookie store.

The Mac library defaults to `~/Library/Application Support/Ichor`. Use `ICHOR_HOME` for a disposable Mac library. Each iOS app keeps its regular library under its own container's `Library/Application Support/Ichor`. There is no sync service.

| File or store | Owner | Contents |
|---|---|---|
| `Library.sqlite` | Library actor | Profiles, workspaces, tab history and sessions, settings, shortcuts and desktop records |
| `Library.backup.sqlite` | Library actor | Recovery copy of the session library |
| `Profiles/<id>/Memory.sqlite` | Recall actor | Visits, text, FTS index, saved documents, reading positions, exclusions |
| `Profiles/<id>/Cookies.json` | BloodletterWeb | Persistent cookies for that profile |
| `Profiles/<id>/Previews/` | Mac Previews actor | Suspended tab previews |
| `Profiles/<id>/Downloads/` | iOS host | Completed downloads for that profile |
| Identified website data store | Standard iOS WebKit | Website cookies, local storage and caches |
| App Group link inbox | iOS share extension and its matching app | Validated, explicitly shared links pending import |

[Database](../apple/Sources/IchorCore/Database.swift) applies numbered migrations transactionally. Newer schemas are left alone. Corrupt files are set aside. The library can restore from its backup. Recall keeps no backup of the search database. [Deletion](RECALL.md#what-deletion-means) also filters saved session state and closed tabs. Downloaded and externally shared files have their own lifetime.

A private browser has no persistent library. It uses in-memory state and an ephemeral web context. Private tabs are separate from the regular session. Closing all private tabs tears down their context. iOS hides the private scene before the app switcher snapshot. The extension has no access to browsing databases. It queues only a link and the foreground app asks which regular workspace should receive it.

## Verification

[Build and test commands](../README.md#verification) cover the Swift package, standalone engine, CLI and local providers, packaged Mac and iOS products, real document transports, loopback browsing, profile recovery and simulator UI. [Performance](PERFORMANCE.md) distinguishes measurements from the current builds and historical comparisons. [Intelligence](INTELLIGENCE.md) documents the separate desktop approval path.

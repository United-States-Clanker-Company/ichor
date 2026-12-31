# iPhone and iPad

Both applications use UIKit, Metal and the same native Bloodletter
Reader. The standard app (`org.ichor.ios`) uses WebKit for live pages.
The experimental app (`org.ichor.ios.experimental`) uses Bloodletter
for live pages too. The app containers and share-extension groups differ.

Use the shell variables in [Verify Ichor](../SKILL.md). Exercise both
engines by default. Choose `--product standard` or `--product experimental`
to narrow a run.

```sh
"$verify" ios --test StartAndBrowsing --test TabsAndWorkspaces --matrix --out "$run/layout"
"$verify" ios --test PrivateBrowsing --test PrivateTermination --test ProfilesAndDeletion --engines --out "$run/privacy"
"$verify" ios --device compact --device tablet --test LargeCollection --out "$run/tabs"
```

## Select a flow

Pass a method name from `tests/ios/UI/*Tests.swift` with `--test`. The
driver supplies a loopback origin and fails if XCTest skips a case.
Direct Xcode test runs without the fixture may skip the UI scenarios.

| Cases | What to verify |
| --- | --- |
| `AddressWithOpenTab` | Type the loopback address while a matching tab is open. In the recording, the garnet action must stay above Open tabs throughout typing and the arrival of History. The next address must open once when pressed at that same location. |
| `StartAndBrowsing`, `Problems` | Compare the initial and animated Etching, keyboard, contracted and expanded controls, recent pages, Recall, highlighted passage and error states. |
| `StartAndBrowsing`, `FindWhileEditing` | Inspect the highlight on “cinnamon” after the software keyboard returns. The matched line and the Juniper and Hazelnut links must remain visible above Find. Check both live engines and Reader. |
| `RecentlyRead`, `TrackedRecall` | Confirm all three recent titles appear newest first. Opening an existing tab from Start, history or Recall should restore its actual address and position without a second article request. |
| `AdaptiveWindow` | On iPadOS 26 and later, check `window-narrow` after the corner drag. The article must start below the window controls, the tab sheet must open and Zoom must restore the sidebar and article width in `window-restored`. Compare landscape and restored portrait on phones. |
| `TabsAndWorkspaces`, `ReorderTabs`, `LargeCollection` | Inspect pinned and grouped rows, a selected tab after filtering, settings and workspaces. Verify the complete result above the landscape keyboard on phones and selection by keyboard in the iPad sidebar. Among 1,000 fixture tabs, only `/n/775` should load. |
| `TabsAndWorkspaces`, `LastPrivateTab` | In `tabs-after-close`, check that swiping a tab closed leaves the two arrows in the heading. The first tap should enable reordering. Closing the last private tab must return to the regular page. |
| `OfflinePassageToLive`, `OfflinePassageMenuToLive` | The saved result should open without an article request. Both routes to the live edition must preserve the original visit's position in Recall. |
| `ReaderRestoration`, `SavedDocumentReturnsOffline`, `ChangedPassage` | Compare the reading position before and after relaunch. Check for one fetch of `/once`, two fetches of `/once.png` and two editions of `/changed`. The sideways photo should fill a red 300 × 160 area in `offline-restored`. Verify the saved passage and original position. |
| `RestingReader`, `SampleRestoration` | Inspect the resting and kept-awake labels after backgrounding. Compare the first visible passage after waking the Reader and after relaunching Blue Orbit at 160% type. |
| `ReaderSelectionAndRotation`, `ReaderLinkAfterReflow`, `ReaderLineThroughRotation`, `ExportPDF` | Inspect selection, pasted text, landscape measure, links and the export sheet. The Juniper link must return to the same line after four rotations and still open the correct page. |
| `ToolbarMotion` | Scroll down and up three times, then check the transition timings and idle submissions in `summary.json`. |
| `ArtworkLifecycle` | Navigate from the article to Start and forward three times. Check `artwork.json` for frame submission intervals across the 9.05-second loop. Inspect the image after foregrounding Start and the lifetime of textures in `timings.json`. |
| `ReaderEdgeNavigation`, `ReturnFromReader` | A swipe or Back leaves Reader on the current live article. Only the next Back should change the web history item. |
| `LiveEdgeNavigation` | A short drag should leave the article visible. Swipe from the edges of the live page to go back to the index and forward to the article in portrait and landscape. Keep the iPad sidebar open. |
| `VerticalScrollAtReaderEdge` | A vertical drag starting two points from the left edge must scroll the article and leave Reader open. |
| `RecallInOpenTab` | A date and article topic should find both an excerpt and the open tab. Selecting the tab must preserve its previous scroll position without repeating the request. |
| `FormsAndDownloads`, `PostDownload`, `DirectAttachment`, `SharedAttachment` | Check the submitted query, downloaded bytes, single POST and that relaunching never repeats an attachment request. |
| `FormDestinations` | Both engines must POST exactly the associated fields to the submit button’s relative destination. In the independent app, press the invalid button first and check the visible refusal and absence of a fallback request. |
| `FormAfterRotation` | Edit a multiline field, rotate, reset and check the final query at the server. In the independent app, change the selected format first and check the menu and checkbox accessibility values. |
| `SaveWhileRestingOtherTabs`, `PassageAfterSwitch` | Check delayed images, saving through a background transition and revealing a passage when returning to the tab. |
| `ImportSharedLink`, `FailedSharedLink`, `InterruptedSharedLink` | Inspect the actual share extension and import destination. The retry and interruption tests seed the extension inbox and check record retention. |
| `LastPrivateTab`, `PrivateBrowsing`, `PrivateExport`, `UnavailableLibrary`, `ProfilesAndDeletion`, `ProfileHistoryInSameSheet` | Check profile switching, deletion and private teardown. The runner scans private canaries in the app and group containers and checks private PDF cleanup. |
| `PrivateTermination` | Background a private page and verify that the same text reappears pixel for pixel on resume. Terminate with the private tab still open. Check that only the regular session returns and the private address was requested once. The runner confirms the private page received its unique cookie, then scans both containers for its value, address, title and passage. |
| `KeyboardAndGestures`, `Accessibility`, `LargeTypeAndPrivacy` | Run all XCTest accessibility audits on Start, Reader and tabs. Inspect input, reachability, larger text, controls and reading order. Confirm spoken output separately with VoiceOver on a device. |

## Evidence and isolation

The runner checks the requested sizes up front and creates a simulator
per size using the newest compatible iOS runtime. Sizes are `compact` (iPhone SE, third generation),
`phone` (iPhone 17), `large` (iPhone 17 Pro Max) and `tablet` (11-inch
iPad Pro M4). The UI tests look for system controls such as Copy and Zoom
in English. Xcode Settings ▸ Components offers the iOS runtimes. iOS 27.3
supports the full matrix. The runner rebuilds each selected scheme and audits the
bundle. It waits for its simulator to boot before removing test apps,
including after a simulator shutdown. A failed scenario stays failed.
The runner reinstalls the app between scenarios and deletes its simulator
afterwards. Do not pass a user's device identifier.

Look under `<out>/<size>/<product>/test<Method>/` for `Run.xcresult`,
`xcode.log`, `requests.json` and exported PNGs. Check actual screenshots
at each requested size. Inspect the logs if a scenario failed before
producing an attachment.

On iPadOS 27.3 Simulator, XCTest can stop receiving animation-idle
notifications while the app still responds to touches. After two
missing notifications during a test with no reported failure, the
driver keeps the logs, screenshot and result bundle under a sibling
directory ending in `-interrupted` and repeats that case once on a
fresh install. Investigate those captures separately. Assertions and
skips fail the run without a retry.

For optimized simulator measurements run the following separately.

```sh
"$verify" ios --release --test ProcessLaunch --test Performance --out "$run/timings"
ICHOR_CAPTURE=1 "$verify" ios --release --test Performance --out "$run/capture"
```

Use `metrics.json` for first-frame and responsive launch times. Each
measurement starts a fresh process. The OS and file caches stay warm.
Compare `timings.json` and `summary.json` for equivalent configurations.
Check idle frames, atlas uploads, background transitions and reuse of
Reader layout during scrolling. The `artworkTextures` count must drop
to zero when the live page or Reader settles. Capture runs also export
`Document.gputrace`. Simulator results cannot establish device frame
pacing, energy use or physical memory budgets.

## Engine and build checks

`tools/build-bloodletter.sh all` generates the headers and static archives
under `.build/bloodletter`. The device and simulator targets are
`ios-arm64` and `ios-sim-arm64`. The Mac static archive is a test host.
The Mac application retains its sandboxed helper.

`tools/check-ios.sh --matrix --output "$run/mobile"` checks the share
extension, builds both unsigned Release device apps, audits the bundles
and exercises both simulator schemes. Its `--engines` step runs
`tests/share/check.sh`, `tests/ffi/run.sh` and `tools/check-webkit.sh` on the
first simulator. Pass that simulator's UDID to the inbox script for a
focused run. Without an argument it checks protected writes on macOS.
When this simulator is a phone and both products were built, it also
exercises both share extensions through the system share sheet.

Run consecutive simulator builds in the same derived data directory.
Switching from a compact iPhone to a larger model can regenerate
`Assets.car` even when no Swift code changes. Audit the signed products
after each build. If the resource seal fails, inspect the resource phase
outputs and whether Xcode scheduled CodeSign after LinkAssetCatalog.
Look for matching Metal pixel digests across the helper and static
library and a nonempty WebKit test run. Use `tools/check-products.sh` to
audit the terminal Mac app and the newest complete Debug or Release pair
for each mobile SDK. The older executable dates each pair. Pass explicit
`.app` paths to audit a particular build. With the optional
Xcode Metal toolchain installed, check the bundled library’s platform as
well as the executable. An unsigned device audit cannot verify installed
entitlements or provisioning.

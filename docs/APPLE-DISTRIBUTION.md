# Apple distribution and capabilities

Reviewed against Apple's published requirements on December 29, 2026.
Building for an SDK, running in Simulator, signing for a device and passing
App Review are separate milestones. The builds here make no claim of approval.

## Which product can browse

| Scheme | Live web content | Distribution scope |
| --- | --- | --- |
| Ichor Mac | Bloodletter and native networking | Existing direct Mac distribution. Mac App Store review is outside this workflow. |
| Ichor iOS | The operating system's `WKWebView` | Intended for ordinary international distribution, subject to review. |
| Ichor iOS Experimental | Bloodletter and native networking | Development and evaluation only. |

[App Review Guideline 2.5.6](https://developer.apple.com/app-store/review/guidelines/#software-requirements)
requires WebKit and WebKit JavaScript for browsing unless Apple grants an
alternative-engine entitlement. The standard app keeps the original page
interactive in a native [WKWebView](https://developer.apple.com/documentation/webkit/wkwebview).
Its Metal chrome belongs to the app. Bloodletter lays out inert documents
for Reader and offline use. Opening a live link from a document returns it
to WebKit. A [Metal layer](https://developer.apple.com/documentation/quartzcore/cametallayer)
can draw app UI independently of the web engine.

### Default browser

A person can choose an eligible default browser after Apple approves
the managed `com.apple.developer.web-browser` entitlement. These development
builds do not request it. Before seeking that status, follow
[Apple's default browser checklist](https://developer.apple.com/documentation/xcode/preparing-your-app-to-be-the-default-browser).
Register both HTTP and HTTPS in the app's property list, deliver incoming
links directly to the requested destination on cold and warm launch, provide
address entry or search at launch and avoid `UIWebView`. Audit permissions.
Apple rejects permission keys for full photo library access, always-on
location, HomeKit, background Bluetooth and health data. The system ignores
domain-specific Universal Link claims. Apple lists full script access on all
domains, service workers and Add to Home Screen as default browser capabilities.
Retest them with approved profiles. App installation is a separate managed
capability.

### Alternative browser engines

For dedicated browsers, Apple currently documents programs for the
[EU](https://developer.apple.com/support/alternative-browser-engines/)
(iOS 17.4+ and iPadOS 18+) and
[Japan](https://developer.apple.com/support/alternative-browser-engines-jp/)
(iOS 26.2+). Each has territory and platform restrictions. Both require
default-browser approval and a Web Browser Engine Entitlement. The embedded
engine program covers a different use case.

The requirements include 90% of the specified Web Platform Tests baseline
and 80% of Test262 even without JIT compilation, process isolation,
storage partitioning, modern TLS, vulnerability disclosure and ongoing
security fixes. See [BrowserEngineKit](https://developer.apple.com/documentation/browserenginekit)
for the extension architecture. Bloodletter handles a limited document and
form subset and runs in process on iOS. It has no JavaScript engine and
does not meet these conditions. Regional availability alone gives Ichor
no permission to distribute the experimental browser.

## Receiving a link from another app

1. Share a web page and select **Ichor** or **Ichor Experimental**. Inspect
   the full destination, including any private tokens in its query or
   fragment. **Cancel** leaves the inbox unchanged.
2. Tap **Add link** to keep the address on this device. The extension
   makes no network requests and leaves you in the sending app.
3. Open that edition of Ichor in a normal session. Choose a workspace
   in the intended profile or discard the link. Ichor opens it and saves
   the article while connected. Wait for “Saved for offline reading” before
   disconnecting. In More actions, open Saved pages to read the local copy.
   Images the app could not download may be missing. On failure, choose
   Shared links to inspect the full address and retry. Only successful
   article responses complete an automatic import. Error pages and interrupted
   requests leave the original link in the inbox.

Each [Share extension](https://developer.apple.com/library/archive/documentation/General/Conceptual/ExtensibilityPG/Share.html)
accepts a single explicit HTTP or HTTPS URL up to 16 KiB. It ignores
selected text even when the system offers a URL as a secondary
[representation](https://developer.apple.com/documentation/foundation/nsitemprovider/registeredtypeidentifiers).
It rejects files and URLs with embedded user credentials.

Only a confirmed address and receipt time enter the shared container. Each
link gets a random filename, an atomic write and
[complete file protection](https://developer.apple.com/documentation/foundation/nsdata/writingoptions/completefileprotection).
The inbox directory is [excluded from backup](https://developer.apple.com/documentation/foundation/urlresourcevalues/isexcludedfrombackup).
The receiving app validates the link again and removes it after a
successful save or explicit discard. Keep profile databases, cookies, downloads,
documents and private sessions outside the group. The app covers the inbox
in the app switcher and defers incoming links during private browsing.
Private PDF export supplies a typed data item to the system share sheet
in memory. A recipient you choose can keep a copy.

## Building for a phone or tablet

`tools/build-ios.sh --device --release` cross-compiles an **unsigned**
app for arm64. Add `--experimental` to check the independent engine.
Neither output can be installed as built. For a development install,
[pair the device with Xcode](https://developer.apple.com/documentation/xcode/running-your-app-on-simulated-or-physical-devices)
and enable [Developer Mode](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device/).
The deployment target is iOS or iPadOS 17.

Use separate [App Groups](https://developer.apple.com/documentation/xcode/configuring-app-groups)
for the two app and extension pairs. Select one team for the app and its
extension. Register both explicit bundle IDs and enable their shared
group in both provisioning profiles. The project defaults are below.

| Containing app | Extension | App Group |
| --- | --- | --- |
| `org.ichor.ios` | `org.ichor.ios.share` | `group.org.ichor.ios` |
| `org.ichor.ios.experimental` | `org.ichor.ios.experimental.share` | `group.org.ichor.ios.experimental` |

Use an ID your team controls. Override `ICHOR_APP_ID` once per scheme.
The host uses that ID, the extension appends `.share` and both receive
`group.<ID>` through `apps/ios/Config/Sharing.entitlements`. Leave
`PRODUCT_BUNDLE_IDENTIFIER` derived separately on each target. Without
[container access](https://developer.apple.com/documentation/foundation/filemanager/containerurl(forsecurityapplicationgroupidentifier:))
the extension reports a save error. There is no fallback through the
clipboard, a custom URL scheme or a server.

You can check custom identifiers before signing. The simulator UI test
driver uses the defaults, so rebuild with default IDs before those tests.

```sh
ICHOR_APP_ID=org.example.ichor tools/build-ios.sh
tools/check-products.sh --standard-id org.example.ichor \
    .build/xcode/Build/Products/Debug-iphonesimulator/Ichor.app
```

With the development certificate and profiles installed locally, set
`TEAM_ID`, `APP_ID` and `DEVICE_UDID` in your shell. This builds the
standard app outside the unsigned output directory.

```sh
derived="$PWD/.build/signed"
xcodebuild -project Ichor.xcodeproj -scheme "Ichor iOS" -configuration Debug \
    -destination "id=$DEVICE_UDID" -derivedDataPath "$derived" \
    DEVELOPMENT_TEAM="$TEAM_ID" ICHOR_APP_ID="$APP_ID" build
tools/check-products.sh --require-signed --standard-id "$APP_ID" \
    "$derived/Build/Products/Debug-iphoneos/Ichor.app"
```

For Experimental, change the scheme to `Ichor iOS Experimental`, choose a
different `APP_ID`, use `--experimental-id` and check `Ichor Experimental.app`.
Keep team settings and credentials out of source control. Install the
signed app through Xcode's Devices and Simulators window and launch it
on the device.

`--require-signed` requires at least one iPhoneOS app. It rejects unsigned
or ad hoc code signatures and checks matching App Groups on every supplied
device app and extension.
For a stripped build, supply the app at its original path inside
`.xcarchive/Products/Applications` so the checker can match its UUID to the
symbols in `.xcarchive/dSYMs`. Passing this check does not establish that
the profile covers your device or the app can launch.

### Check the archive layout without credentials

Use the Archive action to check the layout of the app, extension, resources
and symbols. These archives are unsigned and cannot be installed or submitted.

```sh
out="$PWD/.build/archive-standard"
xcodebuild -project Ichor.xcodeproj -scheme "Ichor iOS" -configuration Release \
    -destination 'generic/platform=iOS' -derivedDataPath "$out/Derived" \
    -archivePath "$out/Ichor.xcarchive" CODE_SIGNING_ALLOWED=NO archive
tools/check-products.sh "$out/Ichor.xcarchive/Products/Applications/Ichor.app"
```

For the independent build use a fresh output directory, scheme
`Ichor iOS Experimental` and application name `Ichor Experimental.app`.

### Handoff checks

Run `tests/share/check.sh "$UDID"` with a booted simulator. It links the
extension for both arm64 iOS SDKs and exercises typed item providers,
protected files and 48 simultaneous writes in a temporary iOS inbox.
`tools/check-ios.sh` runs this on its first disposable simulator. With no
argument, `tests/share/check.sh` runs the same assertions on macOS. That
standalone check requires access to files with complete protection on
the host. It fails if the system denies protected writes.

On a provisioned device, also confirm
that cancelling creates no record, a confirmed link survives relaunch,
the other edition cannot see it, and private browsing leaves it pending.
Open a saved copy in Airplane Mode to verify the separate offline step.

## Data and release checks

- Each iOS application and extension includes
  [PrivacyInfo.xcprivacy](../apps/ios/Exchange/PrivacyInfo.xcprivacy).
  The file metadata reason C617.1 covers the app's containers and
  shared inbox. See Apple's [required reason categories](https://developer.apple.com/documentation/bundleresources/app-privacy-configuration/nsprivacyaccessedapitypes/nsprivacyaccessedapitype).
  The project contains no tracking SDK or telemetry service.
- The standard app includes camera and microphone usage descriptions.
  A request by a matching, visible main-frame origin uses
  [WebKit's permission prompt](https://developer.apple.com/documentation/webkit/wkuidelegate/webview(_:requestmediacapturepermissionfor:initiatedbyframe:type:decisionhandler:)).
  The share extensions and experimental app do not request this access.
  Test grant, denial and revocation on a signed device before distribution.
- Set [the website data store](https://developer.apple.com/documentation/webkit/wkwebsitedatastore)
  before creating a view. Use a unique persistent identifier per profile
  and a nonpersistent store for each private context. Clearing Recall and
  clearing site data are separate operations. Also check private tabs,
  files and UI snapshots across backgrounding and relaunch. WebKit cannot
  prevent an app from persisting its own data.
- [Isolated script worlds](https://developer.apple.com/documentation/webkit/wkcontentworld)
  keep JavaScript variables separate. The DOM is shared. Treat its output
  as untrusted and validate it before indexing or rendering.
- Present [the system share sheet](https://developer.apple.com/documentation/uikit/uiactivityviewcontroller)
  with a popover anchor on iPad.
- For HTTP browsing, Apple requires a review justification if enabling
  [the web-content ATS exception](https://developer.apple.com/documentation/bundleresources/information-property-list/nsapptransportsecurity/nsallowsarbitraryloadsinwebcontent).
  The project preprocesses the common property list to include this
  exception only in the standard app. Native URLSession requests, including
  Reader image loads, still use their own transport security policy.
- Before distribution, audit the app and each extension for
  [required-reason APIs](https://developer.apple.com/documentation/technotes/tn3183-adding-required-reason-api-entries-to-your-privacy-manifest).
  Verify the privacy manifest and declarations in App Store Connect. Review
  downloads against [guidelines 5.1 and 5.2](https://developer.apple.com/app-store/review/guidelines/#legal).
- Outstanding before submission under [guidelines 4.4 and 5.1.1](https://developer.apple.com/app-store/review/guidelines/)
  are the Share extension disclosure in the marketing text and a published
  privacy policy linked from both the app and its listing. Cover local storage,
  Recall, external searches, sharing, retention and deletion. Include the
  web-content ATS justification in the standard app's review materials.
- On a signed device, check [scene lifecycle](https://developer.apple.com/documentation/uikit/managing-your-app-s-life-cycle)
  transitions, memory pressure, network permissions, and VoiceOver.
  Expose custom controls through
  [UIAccessibilityElement](https://developer.apple.com/documentation/uikit/uiaccessibilityelement)
  with frames that track their current visual position. Preserve WebKit's
  own accessibility tree. Recheck Apple's requirements before release.

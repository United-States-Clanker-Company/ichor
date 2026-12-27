# Ichor architecture

This document owns the decisions that more than one feature depends on. [DESIGN.md](DESIGN.md) covers Bloodletter's internals.

## Trust and processes

| Process | Holds | May not |
|---|---|---|
| Ichor (Swift host) | Windows, profiles, storage, permissions, provider keys | Execute or interpret page code |
| WebKit helpers | Page code, one website data store per profile | Reach Ichor's files or keys |
| `Bloodletter` | One request to a chosen provider, and local fixture rendering | Read page content it was not handed |
| `BloodletterReader` | One document, its fonts and pictures, all from stdin | Open files, sockets or processes. It runs under a deny-by-default sandbox. |

Page content leaves WebKit only as a [`PageDocument`](../apps/desktop/macOS/Core/PageDocument.swift). Ichor extracts it in an isolated script world and validates it on arrival. The type cannot express scripts, styles, forms or loads. Reader mode, snapshots, search and AI context all start from it.

## Storage

Everything lives in `~/Library/Application Support/Ichor`. Set `ICHOR_HOME` to use another folder, as the tests do.

| File | Owner | Contents |
|---|---|---|
| `Library.sqlite` | `Library` actor | Profiles, workspaces, tabs, tab session state, settings, shortcuts, downloads, activity |
| `Library.backup.sqlite` | `Library` actor | The last copy that opened and restored correctly |
| `Profiles/<id>/Memory.sqlite` | `Recall` actor | Pages, visits, passages, search index, snapshots, reading positions, excluded sites |
| `Profiles/<id>/Previews/<tab id>.jpg` | `Previews` | Pictures of suspended tabs |
| WebKit data store `<id>` | WebKit | Cookies, local storage, caches |

- One actor owns each file. Nothing else opens it.
- [`Database`](../apps/desktop/macOS/Core/Database.swift) applies numbered migrations inside transactions. `user_version` records how many have run. A file from a newer version is never opened for writing.
- Damaged files are renamed and kept. `Library` then restores its backup. History has no backup, because a backup would bring deleted pages back, and its damaged copies go when the user deletes anything. [RECALL.md](RECALL.md) explains what deletion has to do.
- Private windows use an in-memory database, a nonpersistent WebKit store and no previews. Nothing about them reaches disk through Ichor.
- Deleting a profile deletes its folder and its WebKit store.

## Tabs

A [`Tab`](../apps/desktop/macOS/Browser/Tab.swift) holds web content only in its `.web` case, so a resting tab cannot keep a page and a live tab cannot lack one. Its state is derived from its content and whether a pane shows it. Nothing stores the state separately.

| State | In memory | Returns |
|---|---|---|
| Active | The page, in a pane | |
| Warm | The page, hidden | In one frame |
| Suspended | WebKit’s back-forward and scroll state | By loading, with a picture first |
| Archived | Title and address | The same, after reading its state from disk |

```text
active <-> warm -> suspended -> archived
             ^         |            |
             +---------+------------+   (suspended and archived also go straight to active)
```

- Only hidden tabs rest. A tab stays warm while it is loading, has unsaved text, plays media, uses the camera or microphone, downloads, waits for an answer, runs an automation, shares a script link with another tab, or was kept awake by the user.
- [`EvictionPolicy`](../apps/desktop/macOS/Browser/Lifecycle.swift) picks tabs by idle time and memory, and is a pure function. It runs every 20 seconds and when macOS reports memory pressure.
- Every wait on a page, the disk or a helper remembers the tab’s `revision`. If the tab moved on, the result is dropped.

## Commands

[`Commands`](../apps/desktop/macOS/Browser/Commands.swift) lists everything Ichor can do. The menus, the palette, the toolbar and Settings read that list, and shortcuts are looked up in it. A key press that matches one runs before the page sees it.

## Page script

[`PageScript`](../apps/desktop/macOS/Browser/PageScript.swift) is the only code Ichor puts in a page. It runs in its own world, where the page cannot call or see it. It reports unsaved text and the reading position, finds text, scrolls to a passage and extracts the document. It never reads field values.

## Decisions

| Decision | Alternative | Why |
|---|---|---|
| WebKit’s `interactionState` for restore | Saving addresses and offsets | It returned the scroll position in 58 ms in a probe and keeps back and forward entries |
| System SQLite in WAL mode | JSON files | Transactions survive a kill, and full-text search is included |
| Lexical search only | On-device embeddings, or both | [Measured](RECALL.md): embeddings cost 1 to 3 seconds of CPU a page and did not find more |
| Find by script and CSS highlights | WebKit’s `find` | WebKit gives no match count on macOS. It remains the fallback for PDFs |
| `sandbox-exec` for the reader | App Sandbox entitlements | An ad hoc signed helper cannot carry them. Apple marks the tool deprecated |
| Site initials instead of icons | Fetching favicons | No extra request, so nothing is revealed |

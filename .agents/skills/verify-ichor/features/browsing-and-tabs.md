# Feature: Browsing, tabs, splits & session restore

## What it is

Users navigate websites with `⌘L`, switch tabs and commands via the
command palette (`⌘K`), find text in pages (`⌘F`), split panes side by
side (`⌘D`), organize pinned tabs, groups, and workspaces, and recover
tabs, panes, scroll offsets, and back history after a quit or crash.

## How a user reaches it

1. Press `⌘L`, type an address, and press Return.
2. Press `⌘T` for a new tab, `⌘K` to search tabs/commands/workspaces,
   `⌘F` to find in page, `⌘D` to split right, `⌃⌘[` / `⌃⌘]` to switch
   panes, `⌃⌘W` to close a pane, and `⌘W` / `⇧⌘T` to close and reopen tabs.
3. Quit (`⌘Q`) or crash the app and reopen to restore session state.

## How the harness drives it

```sh
.agents/skills/verify-ichor/verify.py ui -k keyboard --out .build/verify-ichor/<run-id>
.agents/skills/verify-ichor/verify.py ui -k restore --out .build/verify-ichor/<run-id>
```

Driver commands exercised (`tests/ui/test_app.py`, `tests/ui/Driver.swift`):
`key cmd+l`, `type <url>`, `until <title>`, `key cmd+k`, `key cmd+f`,
`key cmd+d`, `key cmd+ctrl+[`, `key cmd+ctrl+w`, `key cmd+opt+p`,
`key cmd+opt+g`, `key cmd+ctrl+n`, `js scrollTo(...)`, `kill()`, `quit()`.

## Observable end state

- Both `keyboard` and `restore` print `ok` and exit `0`.
- `find.png` and `split.png` in `.build/verify-ichor/<run-id>/` show the
  find bar (`24/24` wrap) and two side-by-side panes.
- After `kill()` and relaunch, `Library.sqlite` restores tab order,
  pinned state, focus, lifecycle states (`archived`, `active`, `warm`),
  scroll position (`scrollY` within 3 px), and Back history (`⌘[`).

## Gotchas

- `tests/ui/test_app.py` requires `.build/Ichor.app` to exist first; run
  `tools/build-desktop.sh` after Swift changes.
- `tests/ui/Focus.swift` simulates window focus inside `Trial.app`; do not
  switch to real `CGEvent` injection, which would steal the user's keyboard.

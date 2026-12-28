---
name: verify-ichor
description: >
  Drive Ichor (macOS desktop browser, plus download site and Bloodletter
  CLI/reader surfaces) the way a user does and capture proof. Use when
  proving a change to Ichor, or when /prove needs this repo's harness.
---

# Verify Ichor

Primary surface: the signed macOS desktop browser `.build/Ichor.app`
(`apps/desktop/macOS`).

Secondary surfaces:
- Download website (`site/`, assembled into `.build/site/` by `tools/build-site.sh --web`).
- Headless Bloodletter CLI (`apps/headless`, verified via `tools/check.sh`).
- Sandboxed Bloodletter reader helper (`apps/reader`, verified via `tests/integration/test_reader.py`).

## Isolation

Multiple verification runs can run side by side with a live user copy of
Ichor.

- `tests/ui/app.py` builds a temporary `Trial.app` copy of `.build/Ichor.app`
  with bundle identifier `org.ichor.trial`, strips `CFBundleURLTypes`,
  passes `-ApplePersistenceIgnoreState YES`, sets `ICHOR_HOME` to a
  per-run temporary directory, and strips `*_API_KEY` environment
  variables.
- `tests/ui/Focus.swift` simulates key/main/visible window state inside
  `Trial.app` alone so tests never steal keyboard focus from the user.
- `tests/ui/site_.py` binds loopback HTTP on `127.0.0.1:0` (ephemeral
  port); no internet access is required.
- Never launch `.build/Ichor.app` without an isolated `ICHOR_HOME` when
  testing destructive or state-changing flows, because it otherwise uses
  `~/Library/Application Support/Ichor`.
- Never use `killall Ichor` or `pkill Ichor`; kill only the PID reported
  by your run (`ready <pid>`).

## Launch

Build the signed app bundle from the repository root:

```sh
tools/build-desktop.sh
```

Wait for `Built <repo>/.build/Ichor.app` and `codesign --verify --deep --strict .build/Ichor.app` (both run inside `tools/build-desktop.sh`).

To launch an isolated, agent-drivable instance, use `tests/ui/app.py`:

```python
from pathlib import Path
from tempfile import TemporaryDirectory
import sys
sys.path.insert(0, "tests/ui")
from app import App, build
from site_ import serve
```

- `bundle = build(scratch_dir)` copies `.build/Ichor.app` to
  `scratch_dir/Trial.app`, injects `tests/ui/Focus.swift` and
  `tests/ui/Driver.swift`, and ad-hoc signs it.
- `app = App(bundle, home_dir)` starts `Trial.app/Contents/MacOS/Ichor`
  with `ICHOR_HOME=home_dir` (empty directory; Ichor creates and migrates
  `Library.sqlite` on startup).
- Ready signal: stdout prints `ready <pid>` and `app("activate")` returns
  `ok`. Verify readiness by checking `app.state` returns JSON with a
  non-empty `tabs` array and `key: true`.

For the secondary surfaces:
- Download site: `tools/build-site.sh --web` (ready when `.build/site/index.html` and `.build/site/Ichor.dmg` checksum verify `OK`).
- Headless CLI & Bloodletter: `tools/check.sh`.

## Doctor

Run the read-only health check first whenever anything looks off:

```sh
.agents/skills/verify-ichor/verify.py doctor
```

Doctor checks:
1. `.build/Ichor.app` exists and passes `codesign --verify --deep --strict`.
2. Required resources (`Pass.jpg`, `Pass.mp4`, `Fonts/GrenzeGotisch.ttf`) are present inside `.build/Ichor.app/Contents/Resources/`.
3. A fresh isolated `Trial.app` launches with an empty `ICHOR_HOME`, prints `ready <pid>`, reports `key: true` and `Start Page` in `state`, returns a valid window ID from `window`, and exits cleanly on `quit`.

## Drive

Prefer the repository's existing harnesses in this order:

1. **Targeted UI suite** (`tests/ui/test_app.py`):
   ```sh
   python3 -B tests/ui/test_app.py -k <test_name> --shots .build/verify-ichor/<run-id>
   ```
   Available `-k` cases include `keyboard`, `restore`, `damage`,
   `kill_during_writes`, `downloads`, `pages`, `profiles`, `lifecycle`,
   `recall`, `reader`, `scale`, `crashes`, `other_windows`,
   `not_reopening`, `posing`, `forgetting`, `hostile_reader`,
   `automation_ends`, `automation`, and `research`.

2. **Start Page animation & playback proof** (bundled helper):
   ```sh
   .agents/skills/verify-ichor/verify.py startpage --out .build/verify-ichor/<run-id>
   ```

3. **Custom interactive drive** via `tests/ui/Driver.swift` line protocol
   through `App(bundle, home)`:
   - Keyboard: `key cmd+l`, `key cmd+t`, `key cmd+k`, `key cmd+d`,
     `key cmd+shift+r`, `key cmd+y`, `key cmd+f`, `key return`,
     `key escape`.
   - Typing & waiting: `type <text>`, `until <exact page title>`,
     `wait <ms>`.
   - Commands by stable ID (`apps/desktop/macOS/Browser/Commands.swift`):
     `command go.location`, `command pane.right`, `command pane.close`,
     `command view.downloads`, `command page.reader`.
   - Page DOM & clicks by CSS selector: `js <expr>`, `pageclick <css>`.
   - Inspection: `state`, `window`, `windows`, `reader`, `reader pdf`,
     `remembered <word>`, `failure`, `automation`, `sweep <0|1|2>`.

4. **Full repo verification suites**:
   - Desktop (builds app, runs `DesktopTests`, bundled examples, `unit`,
     `intelligence`, `reader`, `ui`, `recall --offline`):
     ```sh
     tools/check-desktop.sh .build/verify-ichor/<run-id>
     ```
   - Bloodletter engine, CLI, plugins, reader, and benchmarks:
     ```sh
     tools/check.sh
     ```

## Evidence

Store evidence under `.build/verify-ichor/<run-id>/` (git-ignored by
`/.build/` and preserved across cleanup).

For every proof, capture:
- Before and after `state` JSON (or probe JSON) saved to `<out>/report.json`.
- Window screenshots via `App.shot(path)` or `screencapture -x -o -l <windowNumber> <out>/<name>.png`.
- Side effects matching the claim (e.g., `Library.sqlite` `PRAGMA integrity_check`, `com.apple.quarantine` xattr on downloads, `grep` absence of private/forgotten canaries in `ICHOR_HOME`, `cmp -s` for shared site assets, or pixel difference across timed frames for animations).
- Process `stderr` log if non-empty.

Evidence must remain in `.build/verify-ichor/<run-id>/` after cleanup.

## Cleanup

1. Stop every `Trial.app` started by this run: call `app.quit()`, or
   `app.kill()` (targets `app.process.pid` only) if unresponsive.
2. Shut down every loopback `site_.serve()` server (`server.shutdown()`).
3. Remove the run's temporary `scratch` directory (`Trial.app` copy and
   temporary `ICHOR_HOME`), which `TemporaryDirectory` cleans up
   automatically in Python helpers.
4. Confirm no process with the run's recorded PID remains (`ps -p <pid>`)
   and confirm the evidence files remain in `.build/verify-ichor/<run-id>/`.

## Helpers

Executable script in this skill directory:
`.agents/skills/verify-ichor/verify.py`

Invocations:
- `.agents/skills/verify-ichor/verify.py doctor` — read-only health check on `.build/Ichor.app` and a fresh isolated `Trial.app`.
- `.agents/skills/verify-ichor/verify.py startpage --out .build/verify-ichor/<run-id>` — drives the Start Page animation, split-pane dual rendering, navigation pause, and new-tab resume, saving `report.json` and frame PNGs.
- `.agents/skills/verify-ichor/verify.py ui -k <filter> --out .build/verify-ichor/<run-id>` — runs filtered `tests/ui/test_app.py` cases with screenshots saved to `--out`.

## Feature map

See [features/README.md](features/README.md) for the maintained list of
user-facing features and how to drive and observe each one.

# Feature: Download page & shared site assets

## What it is

The static download page (`site/index.html`, `site/pass.js`) publishes
Ichor for macOS with the shared moonlit pass animation (`Pass.mp4`), still
engraving (`Pass.jpg`), Grenze Gotisch font, generated `icon.png`, and
checksum-verified `Ichor.dmg`.

## How a user reaches it

Visit [ichor.rip](https://ichor.rip/) or assemble the exact static output
locally into `.build/site/` and open `.build/site/index.html`.

## How the harness drives it

```sh
tools/build-site.sh --web
cmp -s apps/desktop/macOS/Artwork/Etching/Pass.mp4 .build/site/Pass.mp4
cmp -s apps/desktop/macOS/Artwork/Etching/Pass.jpg .build/site/Pass.jpg
```

To verify Vercel skip detection watches shared assets:

```sh
VERCEL_GIT_PREVIOUS_SHA=HEAD~1 tools/build-site.sh --unchanged
```

## Observable end state

- `tools/build-site.sh --web` prints `Ichor.dmg: OK` and
  `Built <repo>/.build/site`.
- `.build/site/` contains `index.html`, `pass.js`, `Pass.mp4`, `Pass.jpg`,
  `GrenzeGotisch.ttf`, `OFL.txt`, `icon.png`, `Ichor.dmg`, and
  `Ichor.dmg.sha256`.
- `cmp -s` exits `0` for both `Pass.mp4` and `Pass.jpg`, proving the
  website and macOS app ship identical engraving media.

## Gotchas

- `tools/build-site.sh --web` downloads the published `Ichor.dmg` from
  Vercel Blob over HTTPS and verifies `site/Ichor.dmg.sha256`; it requires
  outbound network access.
- Running `tools/build-site.sh` without `--web` rebuilds `Ichor.app` and
  creates a fresh `Ichor.dmg` on Apple silicon macOS.

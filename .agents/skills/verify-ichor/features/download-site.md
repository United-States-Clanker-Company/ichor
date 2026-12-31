# Mac download page and shared assets

The static site uses the shared engraving, animation, Grenze Gotisch and
a generated icon. Verify the local source references and asset ownership
without building the browser or contacting a server.

```sh
tools/check-products.sh --assets-only
```

On Apple silicon, build a local Mac release and disk image and audit the
actual bundle and staged download. This rebuilds `.build/Ichor.app` and
replaces `.build/site`. Do it after any other checks using those outputs.

```sh
tools/build-site.sh
tools/check-products.sh --site .build/site .build/Ichor.app
```

Inspect `.build/site/index.html`, `pass.js`, `Pass.mp4`, `Pass.jpg`,
`GrenzeGotisch.ttf`, `OFL.txt`, `icon.png`, `Ichor-x.y.z-macos-arm64.dmg`
and the corresponding `.dmg.sha256` file. The local version comes from
the signed app's `CFBundleShortVersionString`. The audit checks the link,
suggested filename, staged resources, disk image trailer and digest. For
an existing staging directory, `tools/check-products.sh --assets-only --site .build/site`
performs the site checks without application bundles.

## Published artifact

`tools/build-site.sh --web` downloads the published disk image named in
`site/download.sha256` over HTTPS and verifies the committed digest.
Keep this network step out of offline verification. If that image is
already staged, verify its identity locally with
`tools/check-products.sh --assets-only --site .build/site --published`.
A fresh local build will normally have a different digest.

`VERCEL_GIT_PREVIOUS_SHA=HEAD~1 tools/build-site.sh --unchanged`
compares two commits. Status zero means the site build can be skipped.
It does not inspect uncommitted work.

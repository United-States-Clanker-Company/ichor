# Research and automation

Ichor can answer questions across pages, compare them, extract tables, summarize changes and run short plans. The user decides which passages leave the Mac and approves each step with consequences. This document covers the [Swift sources](../apps/desktop/macOS/Intelligence), the [request composer](../apps/ichor/context.blood) and the [provider plugins](../plugins). [ARCHITECTURE.md](ARCHITECTURE.md) covers the process boundaries around them.

## What leaves the Mac

[`ContextDraft`](../apps/desktop/macOS/Intelligence/Context.swift) copies only ticked passages out of a `PageDocument`. The rest of the page never enters a request. Each source also carries its title, capture time and address. The address loses its query, fragment, user name and path parameters. A local file is sent as “Local file”.

| Situation | What the user must do |
|---|---|
| The page belongs to another profile | Confirm that page |
| The page is in a private window | Confirm that page |
| The page changed after its passages were chosen | Refresh it, or keep the earlier text. The choice covers one revision. |
| The page can no longer be read | Confirm the earlier text |

A request holds up to 400 KB of text and 4,000 passages. Short pages keep everything and long pages divide the rest equally. A passage is sent whole or not at all. The review names every passage left out, and the provider is told how many are missing.

## Review and delivery

The bundled `Bloodletter` helper owns provider formats and the network.

| Command | Input | Output | Network and key |
|---|---|---|---|
| `compose PROVIDER` | Context JSON, up to 1 MiB | The exact request body, up to 4 MiB | Neither |
| `deliver PROVIDER DIGEST` | Those bytes | JSON with `outcome`, `text`, `model` and token counts | Both |

The digest is SHA-256 over `ichor-request-1`, the provider name and the body, separated by newlines. The Swift host computes it from the bytes on screen. The helper computes it again and refuses a mismatch, so neither the bytes nor the destination can change after review. Ichor also reads every source again before delivery and withdraws the review if the question, provider or selection changed.

`outcome` is `complete`, `truncated` or `declined`. Failures exit with status 1 and a reason. Delivery makes one attempt, follows no redirects and stops after 300 seconds. Stopping a request kills the transfer. It cannot recall what already left.

The default models are `claude-haiku-5-5` and `gpt-6.1-terra`. OpenAI [shut down](https://developers.openai.com/api/docs/deprecations) the previous default, `gpt-5-mini`, on 11 December 2026 and names `gpt-6.1-terra` as its replacement. Ichor shows token counts and leaves prices to the provider.

### Keys

The environment comes first, then a generic password in the Keychain. Items ask for access on this device only while it is unlocked and never sync. macOS enforces that class only for apps signed with a team identity. An ad hoc build falls back to the login keychain, which may ask for access again after a rebuild. The helper and `curl` receive the key in their environment, never as an argument.

## Pages are evidence

Page text goes inside `<passage>` elements with angle brackets and ampersands escaped. A page cannot close its passage or write something that looks like a citation. That stops structural spoofing. It does not stop a model from being persuaded by what it reads, so nothing depends on the model resisting.

A reply is text. It cannot choose a provider, add a source, grant a permission or start a plan. Links and images in replies become plain text. Only checked citations can be clicked, and they lead to pages the user had already chosen.

## Citations

[`CitedReply`](../apps/desktop/macOS/Intelligence/Reply.swift) checks each statement against the passages that were sent.

| Mark | Meaning |
|---|---|
| None | Every citation names a sent passage. Quotations appear in it word for word, and so do the numbers. |
| No citation | The statement names no passage |
| Not in the request | The cited passage was never sent |
| Quotation not found | The quoted words are not in the cited passage |
| Number not found | A figure is not in the cited passage. Sums and percentages the model worked out get this mark too. |

An unmarked statement can still misread its source. The check covers wording, not meaning.

## Tables and changes

[Page tables](../apps/desktop/macOS/Intelligence/Extraction.swift) are read locally with row and column spans filled in. Rows from a provider must match the requested fields and cite a sent passage, or they are left out with a reason. Values missing from the cited passage are marked. Exports carry the source, passage and result of that check. CSV cells that a spreadsheet could run as a formula get a leading apostrophe.

[Version comparison](../apps/desktop/macOS/Intelligence/Changes.swift) is local and needs no provider. An optional summary sends only the passages that differ. Moved text is listed but not sent.

## Automation

A [plan](../apps/desktop/macOS/Intelligence/Plan.swift) names its sites and up to 40 steps. A step can open an address, wait, scroll, read, extract a table, click, type, choose an option or submit. Unknown steps and fields are refused. A provider can propose steps but not sites. A proposal only fills in the review screen.

The [runner](../apps/desktop/macOS/Intelligence/Automation.swift) accepts an approved plan and has no way to add a step.

- Typing, submitting, moving to another site and pressing a button ask again when they run. Following a link within a site, choosing an option and opening a page section do not, unless the label suggests a lasting effect.
- The question shows the control, page, destination and values. If the page changes any of them before the answer, the run stops.
- Controls are matched by the text a person can see. A hidden, covered or ambiguous control stops the run.
- Password, payment card and one-time-code fields are never filled, and forms that contain them are never submitted. Ichor recognizes them by type, `autocomplete` and label. An unusual label in an unlisted language can escape that.
- Redirects, scripts and new windows that lead outside the plan's sites are cancelled before they load, and the run ends.
- Cancelling ends a wait or a question at once. Otherwise the current step finishes and the next does not start.

Lookup, clicks and typing run in an isolated script world. The page can see their effects, such as typed text, and its own scripts decide what a click does. Controls inside frames are not found. The record keeps the time, step, target and outcome of each step, but not typed text or address queries.

## Verification

```sh
tests/intelligence/run.sh
tests/intelligence/run.sh pictures   # also saves each view
python3 tests/integration/test_plugins.py .
```

The suite builds the helper with loopback addresses in place of the provider endpoints, uses synthetic keys and drives a real `WKWebView` against two local sites. It takes about 30 seconds.

On an Apple silicon Mac with other work running, composing 330 KB from 8 pages took a median of 5 ms, including starting the helper. Checking 200 cited statements took 63 ms. Each is the median of 15 runs.

No paid request was made. Answer quality, provider latency, cost and how often a real model follows the citation format were not measured.

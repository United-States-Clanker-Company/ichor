# Research and automation

Ichor can answer questions across pages, compare them, extract tables, summarize changes and run short plans. The user decides which passages leave the Mac and approves each step with consequences. This document covers the [Swift sources](../apps/macos/Intelligence), the [request composer](../packages/ichor/context.blood) and the [provider plugins](../plugins). [ARCHITECTURE.md](ARCHITECTURE.md) covers the process boundaries around them.

Research and automation belong to the Mac application. The mobile targets include neither the provider helper nor its credential store. Their local search and Reader features use the shared browser and document modules.

## Ask About Pages

Open **Intelligence → Ask About Pages** (⇧⌘K). The page list includes open tabs and saved versions. Selecting a page reads it locally. **Choose passages** lets you remove individual passages or clear the selection before picking just the ones you need. Use the checkboxes beside any sources that need additional permission.

Choose Ask, Compare, Report or Extract, enter a question, and select Claude or ChatGPT with the provider button. Extract also takes comma-separated field names. **Review Request** prepares the request locally. Scroll or use Previous and Next to inspect the sources. **Exact JSON** shows the entire provider body. **Edit** returns to the selection. Only the separate **Send** button starts delivery.

The result shows the provider, model, token counts, answer and citation checks. Select a checked citation to open the original passage. A citation to a saved edition opens that edition offline.

## What leaves the Mac

[`ContextDraft`](../apps/macos/Intelligence/Context.swift) copies only ticked passages out of a `PageDocument`. The rest of the page never enters a request. Each source also carries its title, capture time and address. The address loses its query, fragment, user name and path parameters. A local file is identified as “Local file”. Ichor also strips sensitive address data from generated titles. Check the selected text itself for private information before sending.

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

Use **Settings → Providers** or set `OPENAI_API_KEY` or `ANTHROPIC_API_KEY` in the application's environment. After adding a key, return to Edit and review again. The environment comes first, then a generic password in the Keychain. Items ask for access on this device only while it is unlocked and never sync. macOS enforces that class only for apps signed with a team identity. An ad hoc build falls back to the login keychain, which may ask for access again after a rebuild. The helper and `curl` receive the key in their environment, never as an argument.

## Pages are evidence

Page text goes inside `<passage>` elements with angle brackets and ampersands escaped. A page cannot close its passage or write something that looks like a citation. That stops structural spoofing. It does not stop a model from being persuaded by what it reads, so nothing depends on the model resisting.

A reply is text. It cannot choose a provider, add a source, grant a permission or start a plan. Links and images in replies become plain text. Only checked citations can be clicked, and they lead to pages the user had already chosen.

## Citations

[`CitedReply`](../apps/macos/Intelligence/Reply.swift) checks each statement against the passages that were sent.

| Mark | Meaning |
|---|---|
| None | Every citation names a sent passage. Quotations appear in it word for word, and so do the numbers. |
| No citation | The statement names no passage |
| Not in the request | The cited passage was never sent |
| Quotation not found | The quoted words are not in the cited passage |
| Number not found | A figure is not in the cited passage. Sums and percentages the model worked out get this mark too. |

An unmarked statement can still misread its source. The check covers wording, not meaning.

## Tables and changes

Choose **Tables** and **Show Tables** to inspect selected tables or copy CSV without sending a request. [Page tables](../apps/macos/Intelligence/Extraction.swift) are read locally with row and column spans filled in. Rows from a provider must match the requested fields and cite a sent passage, or they are left out with a reason. Values missing from the cited passage are marked. Exports carry the source, passage and result of that check. CSV cells that a spreadsheet could run as a formula get a leading apostrophe.

Choose **Changes**, select the earlier page first and then the later one, and click **Compare Versions**. [Version comparison](../apps/macos/Intelligence/Changes.swift) is local and needs no provider. An optional summary sends only the passages that differ. Moved text is listed but not sent.

## Automation

Open **Intelligence → Show Automation** (⇧⌘A). Enter allowed sites separated by commas, name the plan and choose a step type. Enter the full address for Open or the visible control label for form actions. **Add** inserts another step after the current one. Use Previous and Next to edit a step, then choose **Review plan**. Check the sites, steps and selected tab before choosing **Approve and run**. Ichor uses the selected live page or opens a new tab when there is no live page. Closing the drawer stops a run.

**Ask for a plan** lets a provider suggest steps. Review the exact request with the same controls as Ask About Pages. It includes your goal and allowed sites. Receiving a proposal leaves you in the plan review, where you can edit or decline to run it.

A [plan](../apps/macos/Intelligence/Plan.swift) names its sites and up to 40 steps. A step can open an address, wait, scroll, read, extract a table, click, type, choose an option or submit. Unknown steps and fields are refused. A provider can propose steps but not sites. A proposal only fills in the review screen.

The [runner](../apps/macos/Intelligence/Automation.swift) accepts an approved plan and has no way to add a step.

- Typing, submitting, moving to another site and pressing a button ask again when they run. Following a link within a site, choosing an option and opening a page section do not, unless the label suggests a lasting effect.
- The question shows the control, page, destination and a summary of form values. For a submission, it shows the method and destination chosen by the specific button. An unsupported or out-of-scope destination stops the run before approval. The summary lists up to 40 visible fields with up to 500 characters per value and counts hidden or unlisted fields. Ichor rechecks the destination, method, button and form values after approval.
- Controls are matched by extracted labels. A hidden or ambiguous control stops the run. Identical links to the same destination can share a label.
- Password, payment card and one-time-code fields are never filled, and forms that contain them are never submitted. Ichor recognizes them by type, `autocomplete` and label. An unusual label in an unlisted language can escape that.
- Navigation and redirects outside the allowed sites stop the run. Supported links that target a new window open in the same tab.
- Cancelling ends a wait or a question at once. Otherwise the current step finishes and the next does not start.

The drawer uses the native controls extracted by Bloodletter. Pages that require JavaScript or controls inside frames are unsupported. The drawer shows step outcomes and the results of Read and Table. The record keeps the time, step, target and outcome of each step, but not typed text or address queries.

## Verification

```sh
tests/intelligence/run.sh
tests/intelligence/run.sh pictures   # also saves the Automation states
python3 tests/integration/test_plugins.py .
python3 tests/ui/test_app.py -k research
python3 tests/ui/test_app.py -k automation
```

Build the Mac app with `tools/build-desktop.sh` before running the desktop tests. The intelligence suite tests the request pipeline and drives BloodletterWeb against local websites. The UI tests use a signed trial app with temporary data. They exercise provider choice, consent, request review, checked citations, offline sources, version comparison, tables, plan editing and per-step approvals. For delivery tests the harness replaces both provider endpoints with loopback addresses in a temporary copy of the helper and uses synthetic keys.

These checks make no paid requests. They do not measure answer quality, provider latency, cost or how often a real model follows the citation format.

# Recall

Recall lets someone find a page from what they remember of it, as in “that article about database indexing I read last Tuesday”. This document covers how it searches, what it keeps and what it deletes. [ARCHITECTURE.md](ARCHITECTURE.md) covers where the file lives and who may open it.

Each profile has one [`Recall`](../apple/Sources/IchorCore/Recall/Recall.swift) actor, which owns that profile's `Memory.sqlite`. The [shared browser session](../apple/Sources/IchorCore/BrowserSession.swift) never opens a Recall database for a private context.

Mac and iOS search locally in the current profile. The iOS address field also lists open tabs and history. Only submitting a web search sends the query to the chosen search engine.

When a date or topic finds an article but no tab title or address matches the query, iOS uses the recalled addresses to find open tabs. Choosing a tab returns to the original reading position. Choosing the excerpt opens a separate passage. If the live article has changed, a matching saved edition can reveal the passage. [VisitRecorder](../apple/Sources/IchorCore/Recall/VisitRecorder.swift) suppresses position updates for passage visits, so following a match leaves the earlier reading position intact.

## How a search works

1. [`RecallQuery`](../apple/Sources/IchorCore/Recall/RecallQuery.swift) takes out the time, the site and phrases such as “that article about”. What remains are the words.
2. SQLite FTS5 ranks whole pages by those words with BM25. Titles and hosts have an index of their own. A word the index lacks is tried as the start of a longer word, then as a misspelling.
3. The time and site scale each page's score. They rank pages and do not exclude them, because people misremember dates. If the text has only a time or a site, the search lists every page that fits.
4. The passages of the 20 leading pages are read again. The passage holding most of the rare words becomes the excerpt and decides 65% of the final score.

A date counts as a date only when its phrasing says so. “In May” is a month and “may break” is not. A bare “October” at the end stays a word and only nudges the order. Said on a Thursday, “last Tuesday” prefers this week's and allows the one before.

## Why there are no embeddings

**Words alone came within one query of the best combination with on-device page embeddings, which cost 1 to 3 seconds of CPU a page. They are not in Ichor.**

The comparison uses 381 real pages, 830 visits over six months and 122 queries. The queries were written before any engine ran, and 40 of them were held out. Every method shares the same date, site and query handling. Weights were set on the other 82 queries.

| Method, on the 40 held-out queries | Recall@1 | Recall@5 | MRR | Passage | CPU per query, p50 / p95 | Index per page | CPU to add a page |
|---|---:|---:|---:|---:|---:|---:|---:|
| BM25, SQLite's own stems | 0.850 | 0.950 | 0.896 | 0.407 | 11.9 / 21.4 ms | 15.6 KB | 0.35 ms |
| BM25 by 600-character chunk | 0.875 | 0.950 | 0.908 | 0.556 | 2.8 / 10.0 ms | 25.9 KB | 1.2 ms |
| **Shipped: BM25 by page, then reread** | **0.850** | **0.925** | **0.881** | **0.407** | 7.5 / 12.6 ms wall | 15.6 KB, 26 KB with text and history | 2.4 ms, all writes |
| Similar words added to the query | 0.875 | 0.975 | 0.925 | 0.444 | 35.7 / 62.2 ms | 15.6 KB | 1.0 ms |
| `NLEmbedding` sentence vectors | 0.150 | 0.375 | 0.253 | 0.037 | 3.7 / 7.3 ms | 29.1 KB | 2,717 ms |
| `NLContextualEmbedding`, mean of tokens | 0.250 | 0.600 | 0.403 | 0.111 | 8.2 / 16.1 ms | 29.1 KB | 1,063 ms |
| Words + contextual, ranks fused equally | 0.550 | 0.850 | 0.684 | 0.333 | 33.9 / 54.7 ms | 44.7 KB | 1,064 ms |
| Words + contextual, scores added at 0.2 | 0.875 | 0.950 | 0.905 | 0.370 | 34.1 / 55.5 ms | 44.7 KB | 1,064 ms |

One query is 0.025, so differences of one or two are not evidence. On the 82 development queries the shipped engine scored 0.805, 0.915 and 0.851, with 0.536 for passages.

- **The vectors work, and the models do not fit the task.** Each model finds a chunk from its own text, 11 of 11 times. They match short questions to long passages poorly. Asking with the whole question and with only its words, and centring the vectors, did not change that.
- **Similar words helped the held-out queries and hurt the others.** On the development queries they lowered recall@5 from 0.939 to 0.890 in the same harness, and the choice was made there.
- **Chunks rank as well but do not scale.** With 10,000 made-up pages, matching took 184 ms at p50 and 396 ms at p95 by chunk, against 14 and 35 ms by page.
- The passage column is strict. It counts only passages labelled in advance, though another passage often answers too. A chunk or vector row counts when any part of its 600 characters is right, which favours those rows.
- Index sizes for the lexical rows cover the word index alone. Vector sizes assume one byte per number.

### Where it fails

Across all 122 queries, the right page is in the first five for 86 of 86 that hold a remembered phrase, site, date, typo or mix of these. For descriptions that share few words with the page it is 26 of 36, and first for only 16. “Changes survive a power cut once the save is confirmed” does not find the page on ACID durability. Remembered phrases found the labelled passage 18 of 18 times. Descriptions found it 9 of 36.

## Cost with 10,000 pages

Made-up pages of about 10 KB of text on an Apple M5 Mac with 10 cores. The figures are medians of five runs, with the range in parentheses. Other work was running, with one-minute load averages from 6 to 9.

| Work | p50 | p95 | Budget for p95 |
|---|---:|---:|---:|
| Search | 10.7 ms | 26.4 ms (22.8–32.2) | 60 ms |
| Search while 400 pages are indexed | 11.6 ms | 28.2 ms (25.5–33.2) | 100 ms |
| Search while a deletion clears the index | 18.9 ms | 37.7 ms (35.3–50.1) | 150 ms |
| Suggestions, per keystroke | 0.4 ms | 1.3 ms (1.3–1.4) | 8 ms |
| Recording a visit | 0.1 ms | 0.2 ms (0.2–0.3) | 5 ms |

Opening takes 351 ms, mostly SQLite's check of the whole file. Deleting one page takes 679 ms. Indexing takes about 1 ms of CPU a page, and the file grows by 10 KB a page. One run with 33 KB pages gave 43 ms at p95 for search, 873 ms to open, 1.9 s to delete a page and 25 KB a page. One core reading the word index limits search.

## What is never stored

[`KeptAddress`](../apple/Sources/IchorCore/Recall/KeptAddress.swift) decides the form in which an address is remembered. Links and titles inside snapshots go through it too.

- Only `http`, `https` and `file` addresses are kept.
- User names and passwords are removed.
- Parameters are removed when their name says they hold a secret, such as `access_token`, `api_key`, `sig` or `session_id`, or when their value looks like a token. `code` and `state` are removed when they are 12 characters or longer. Tracking parameters are removed as well.
- Fragments are removed unless they name a page inside an app, such as `#/inbox/3`.
- A path is cut at a signed token, or at a long random name after a word such as `reset` or `invite`. Long random names elsewhere stay, because shared documents use them.
- Excluded sites and their subdomains are not recorded, and excluding a site deletes what was stored.

The rule reads names and shapes. A short secret under an ordinary name would be kept.

## What deletion means

Allowing a site again starts a new history for it. Ichor first removes
visits made while the site was excluded, including references in Back,
resting tabs and saved sessions. The currently displayed document stays
visible. A new visit can then be remembered.

Each main document commit dates both the visit and the tab, including
navigation inside a tab that has stayed selected for hours. A time range
includes its start and excludes its end. Recall can remove individual
visits. Session histories without dates for each entry are cleared as a
unit when the tab's last activity falls inside the range.

The session invalidates pending saves and checks the owning profile again after asynchronous work. It also filters affected open and closed tab histories, including opaque engine state inside a Reader restore record. Removing a profile schedules website data and local file removal. Startup retries unfinished removals.

When `forget` returns, the page's text, words, title, address, snapshots, pictures and reading position are gone from the database, its log and its shared-memory file. The tests search the bytes of all three.

`PRAGMA secure_delete` and FTS5's `secure-delete` are not enough. FTS5 keeps some words as signposts between index pages, and they survive both. Recall merges the whole index after each deletion to drop them, in slices so searches can run in between. If Ichor quits first, the next `open` finishes the job.

Deleting anything also removes copies of `Memory.sqlite` that were set aside as damaged, since they cannot be edited. Deleting a stretch of time keeps text that was also read outside it. Copies made outside Ichor, such as Time Machine backups and file system snapshots, are out of reach.

## When the file is damaged or newer

- A damaged file is set aside and memory starts empty. There is no backup, because it would bring deleted history back. The policy and excluded sites are read from the damaged file. If they cannot be, collection stays off until someone turns it on.
- A file from a newer Ichor throws `NewerSchema` and is not changed.

## Limits

- Date phrases are English. Seasons are those of the northern hemisphere.
- English endings are removed from every language that uses unaccented Latin letters. Chinese, Japanese, Korean and Thai are matched by pairs of characters.
- The first letter of a misspelled word must be right.
- The first megabyte of a page's text is searchable. The rest is stored.
- Three versions of a page's text stay searchable by default.
- The queries were written by one author from passages picked at random. They show how methods compare, not how often real people will succeed.

## Tests

```sh
tests/recall/run.sh                  # about a minute once the pages are fetched
tests/recall/run.sh --offline        # skips search quality and exits 3 if the pages are missing
tests/recall/compare.sh --held-out   # the table above, about 20 minutes the first time
tests/recall/compare.sh --scale      # pages against chunks at 10,000 pages
```

[`pages.tsv`](../tests/recall/pages.tsv) lists each page's address, revision and visits. [`queries.tsv`](../tests/recall/queries.tsv) holds the queries and labels. [`fetch.py`](../tests/recall/fetch.py) downloads the pages into `.perf/recall-corpus`. None of their text is in the repository. Wiki pages are pinned to a revision. The others are documentation that can change, and a label then may need a new passage.

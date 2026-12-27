#!/usr/bin/env python3
"""Fetch the pages in pages.tsv and store each as a PageDocument.

Wiki pages are pinned to a revision and asked for twenty at a time. Requests go one at a time with a pause,
wait as long as a server asks, and carry no personal details. Finished pages are kept, so a rerun fetches only what is missing.
"""
import html.parser
import json
import pathlib
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

HERE = pathlib.Path(__file__).resolve().parent
AGENT = {"User-Agent": "recall-corpus-fetch/1.0 (offline search evaluation; low volume)"}
SKIP_TAGS = {"script", "style", "nav", "footer", "form", "button", "svg", "math", "noscript", "aside", "select", "template"}
SKIP_CLASSES = {
    "navbox", "infobox", "reflist", "reference", "references", "mw-references-wrap", "mw-editsection", "metadata",
    "hatnote", "toc", "sidebar", "noprint", "navheader", "navfooter", "sphinxsidebar", "headerlink", "nosearch",
    "menu", "mw-empty-elt", "refbegin", "shortdescription", "authority-control", "catlinks",
}
BLOCKS = {"p": "paragraph", "li": "item", "pre": "code", "blockquote": "quote", "tr": "table", "dd": "paragraph", "dt": "paragraph"}
VOID = {"br", "img", "hr", "input", "meta", "link", "wbr", "col", "source", "area", "base", "embed", "track", "param"}


class Extractor(html.parser.HTMLParser):
    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.stack, self.skip, self.blocks, self.kind, self.text = [], 0, [], None, []
        self.title, self.in_title = "", False

    def flush(self):
        raw = "".join(self.text)
        text = raw.strip("\n") if self.kind == "code" else re.sub(r"\s+", " ", raw).strip(" |")
        kind = self.kind or "paragraph"
        if len(text) > 1:
            block = {"id": f"p{len(self.blocks) + 1}", "kind": "paragraph" if kind == "table" else kind}
            if kind.startswith("h"):
                block |= {"kind": "heading", "level": int(kind[1])}
            block["text" if kind == "code" else "spans"] = text if kind == "code" else [{"t": text}]
            self.blocks.append(block)
        self.text = []

    def handle_starttag(self, tag, attrs):
        if tag == "title" and not self.title:
            self.in_title = True
        if tag in VOID:
            if tag == "br":
                self.text.append(" ")
            return
        names = set((dict(attrs).get("class") or "").split())
        skipped = tag in SKIP_TAGS or bool(names & SKIP_CLASSES) or tag == "head"
        self.stack.append((tag, skipped))
        self.skip += skipped
        if self.skip:
            return
        kind = tag if re.fullmatch("h[1-6]", tag) else BLOCKS.get(tag)
        if kind:
            self.flush()
            self.kind = kind
        elif tag in ("td", "th"):
            self.text.append(" | ")

    def handle_endtag(self, tag):
        if tag == "title":
            self.in_title = False
        if tag in VOID or not any(name == tag for name, _ in self.stack):
            return
        if not self.skip and (tag in BLOCKS or re.fullmatch("h[1-6]", tag)):
            self.flush()
            self.kind = None
        while self.stack:
            name, skipped = self.stack.pop()
            self.skip -= skipped
            if name == tag:
                break

    def handle_data(self, data):
        if self.in_title:
            self.title += data
        if not self.skip:
            self.text.append(data)


def get(address):
    request = urllib.request.Request(address, headers=AGENT)
    for attempt in range(5):
        try:
            with urllib.request.urlopen(request, timeout=60) as reply:
                return reply.read().decode("utf-8", "replace")
        except urllib.error.HTTPError as error:
            if error.code not in (429, 503) or attempt == 4:
                raise
            asked = error.headers.get("Retry-After", "")
            time.sleep(max(int(asked) if asked.isdigit() else 0, 30 * (attempt + 1)))
        except OSError:
            if attempt == 4:
                raise
            time.sleep(5 * (attempt + 1))


def from_html(address):
    body = get(address)
    head = re.search(r"<title[^>]*>(.*?)</title>", body, re.S)
    main = re.search(r"<main\b.*</main>", body, re.S)
    extractor = Extractor()
    extractor.feed(main.group(0) if main else body)
    extractor.flush()
    return re.sub(r"\s+", " ", html.unescape(head.group(1))).strip() if head else address, None, extractor.blocks


def from_wikitext(text):
    """Prose, headings, list items and code. Templates, tables, notes and pictures are dropped."""
    text = re.sub(r"<!--.*?-->|<ref[^>/]*/>|<(ref|math|gallery|timeline|score|imagemap)\b[^>]*>.*?</\1>", "", text, flags=re.S | re.I)
    code = []
    text = re.sub(r"<(syntaxhighlight|source|pre)\b[^>]*>(.*?)</\1>", lambda m: code.append(m.group(2)) or f"\n\x00{len(code) - 1}\n", text, flags=re.S | re.I)
    text = re.sub(r"\{\{\s*(?:convert|cvt)\s*\|([^|{}]*)\|([^|{}]*)[^{}]*\}\}", r"\1 \2", text, flags=re.I)
    text = re.sub(r"\{\{\s*(?:lang|transliteration|nihongo\d?|IPA|nowrap|code|mono|var|em|strong)\s*\|(?:[a-z-]{2,8}\|)?([^|{}]*)[^{}]*\}\}", r"\1", text, flags=re.I)
    for opening, closing in (("{{", "}}"), ("{|", "|}")):
        while (shorter := re.sub(re.escape(opening) + r"(?:(?!" + re.escape(opening) + "|" + re.escape(closing) + r").)*" + re.escape(closing), "", text, flags=re.S)) != text:
            text = shorter
    while (shorter := re.sub(r"\[\[(?:File|Image|Category):(?:[^\[\]]|\[\[[^\[\]]*\]\]|\[[^\[\]]*\])*\]\]", "", text, flags=re.I)) != text:
        text = shorter
    text = re.sub(r"\[\[(?:[^|\]]*\|)?([^\]]*)\]\]", r"\1", text)
    text = re.sub(r"\[https?://\S+ ?([^\]]*)\]", r"\1", text)
    text = html.unescape(re.sub(r"<[^>]+>|'{2,}|__[A-Z]+__", "", text))
    blocks = []

    def add(kind, value, **more):
        value = value if kind == "code" else re.sub(r"\s+", " ", value).strip()
        if len(value) > 1:
            blocks.append({"id": f"p{len(blocks) + 1}", "kind": kind, **({"text": value} if kind == "code" else {"spans": [{"t": value}]}), **more})

    for line in text.splitlines():
        if line.startswith("\x00"):
            add("code", code[int(line[1:])].strip("\n"))
        elif heading := re.fullmatch(r"(={2,6})\s*(.*?)\s*\1\s*", line):
            if heading.group(2) in ("References", "Notes", "External links", "Further reading", "Bibliography", "Sources"):
                break
            add("heading", heading.group(2), level=len(heading.group(1)))
        elif re.match(r"[*#:;]", line):
            add("item", line.lstrip("*#:; "))
        else:
            add("paragraph", line)
    return blocks


SITES = {"en.wikipedia.org": "Wikipedia", "simple.wikipedia.org": "Simple English Wikipedia",
         "en.wikivoyage.org": "Wikivoyage", "en.wikibooks.org": "Wikibooks"}


def wiki(host, revisions):
    query = urllib.parse.urlencode({"action": "query", "prop": "revisions", "rvprop": "ids|content", "rvslots": "main", "format": "json",
                                    "formatversion": 2, "maxlag": 5, "revids": "|".join(revisions)})
    for page in json.loads(get(f"https://{host}/w/api.php?{query}"))["query"]["pages"]:
        for revision in page["revisions"]:
            yield str(revision["revid"]), f"{page['title']} - {SITES[host]}", SITES[host], from_wikitext(revision["slots"]["main"]["content"])


def main():
    folder = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else HERE.parents[1] / ".perf/recall-corpus")
    folder.mkdir(parents=True, exist_ok=True)

    def save(name, address, title, site, blocks):
        if len(blocks) < 3:
            raise SystemExit(f"{address} produced only {len(blocks)} blocks")
        page = {"ichor_document": 1, "title": title, "site": site, "source": address, "captured": 0, "omitted": [], "blocks": blocks}
        partial = folder / f"{name}.partial"
        partial.write_text(json.dumps(page, ensure_ascii=False))
        partial.rename(folder / f"{name}.json")

    rows = [line.split("\t") for line in (HERE / "pages.tsv").read_text().splitlines()[1:]]
    missing = [row for row in rows if not (folder / f"{row[0]}.json").exists()]
    pinned = {row[2]: row for row in missing if row[2].isdigit()}
    for host in SITES:
        wanted = [revision for revision, row in pinned.items() if urllib.parse.urlsplit(row[1]).netloc == host]
        for start in range(0, len(wanted), 20):
            for revision, title, site, blocks in wiki(host, wanted[start:start + 20]):
                save(pinned[revision][0], pinned[revision][1], title, site, blocks)
            time.sleep(3)
    for name, address, revision, _ in missing:
        if revision == "-":
            save(name, address, *from_html(address))
            time.sleep(0.5)
    # A copy stands in for the mirrors and reposts people run into. It drops every seventh block.
    for name, address, revision, _ in missing:
        if revision.startswith("d"):
            page = json.loads((folder / f"{revision}.json").read_text())
            blocks = [block for index, block in enumerate(page["blocks"], 1) if index % 7]
            save(name, address, page["title"].rsplit(" - ", 1)[0] + " | Fact Mirror", "Fact Mirror", blocks)
    print(f"{len(rows)} pages in {folder}")


if __name__ == "__main__":
    main()

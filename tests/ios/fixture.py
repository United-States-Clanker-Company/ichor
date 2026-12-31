"""Mobile pages served alongside the desktop fixtures on an ephemeral loopback port."""
from http.cookies import SimpleCookie
import pathlib
import signal
import sys
import threading
import uuid

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1] / "ui"))
import site_


def paper():
    """A one-page vector document with known bytes for the inline PDF test."""
    commands = b"BT /F1 26 Tf 40 592 Td (Northern sky) Tj /F1 14 Tf 0 -36 Td (The moon rises in the east.) Tj ET\n"
    objects = [
        b"<< /Type /Catalog /Pages 2 0 R >>",
        b"<< /Type /Pages /Count 1 /Kids [3 0 R] >>",
        b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 480 680] /Contents 4 0 R "
        b"/Resources << /Font << /F1 5 0 R >> >> >>",
        b"<< /Length %d >>\nstream\n" % len(commands) + commands + b"endstream",
        b"<< /Type /Font /Subtype /Type1 /BaseFont /Times-Roman >>",
    ]
    data = bytearray(b"%PDF-1.4\n")
    offsets = bytearray(b"xref\n0 6\n0000000000 65535 f \n")
    for index, obj in enumerate(objects, 1):
        offsets.extend(b"%010d 00000 n \n" % len(data))
        data.extend(b"%d 0 obj\n" % index + obj + b"\nendobj\n")
    index = len(data)
    data.extend(offsets)
    data.extend(b"trailer\n<< /Root 1 0 R /Size 6 >>\nstartxref\n%d\n%%%%EOF\n" % index)
    return bytes(data)


STYLE = """<!doctype html>
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta charset="utf-8">
<style>
html {background:#f8f5ed;color:#212622;font:19px/1.55 Georgia,serif}
body {margin:auto;max-width:34em;padding:1em 1.25em 5em}
nav,footer,small {font:600 .76rem/1.25 system-ui;color:#725c43}
nav {padding-bottom:1em;border-bottom:2px solid #292e2b;display:flex;justify-content:space-between}
h1 {font-size:2.22rem;font-weight:normal;line-height:1.07;letter-spacing:-.04em;margin: .75em 0 .35em}
h2 {font-size:1.35rem;margin:1.45em 0 .35em;line-height:1.2}
p {margin:.8em 0}
a {color:#915025;text-underline-offset:3px}
input,button {font:inherit;max-width:90%;padding:.35em}
</style>
"""
ARTICLE = STYLE + """<title>Under the index</title>
<nav><strong>THE FIELD REVIEW</strong> <a href="/index">Archive</a></nav>
<article>
<h1>Under the index</h1><small>BY RUTH LEE &nbsp; · &nbsp; DATA SYSTEMS</small>
<p>At first glance, a library catalogue and a database have very little in common. Then you ask for every book published in a particular year.</p>
<h2>Reading in order</h2>
<p>A database can answer a range query without reading the whole table when an index keeps its keys in order. The trick is to keep the pages close together.</p>
<p>Open a book at random. The running title tells you which chapter you are in, and the page number tells you how far you need to go. An index gives a database the same advantage.</p>
<h2>The cost of a page</h2>""" + "".join(
    f"<p>{paragraph}</p>" for paragraph in site_.PARAGRAPHS[1:]
) + """<p>These decisions change as a collection grows. Revisit the <a href="/article">storage engine notes</a> for a closer look.</p>
<h2>A small example</h2>
<p>The clustered cinnamon llama appears only in this closing paragraph. An inverted index records which texts contain each word and where that word appears.</p>
<p>When the query engine joins the postings for two unusual words, it can skip almost every page. The record points back to this paragraph.</p>
<img src="/dot.png" width="300" height="160" alt="A red field">
</article><footer><a href="/index">Back to the archive</a></footer>"""
# Keep the marker in one long paragraph so returning to its block alone
# cannot satisfy the rotation test.
LINE_MARKER = ("<p>" + "Down the winding path, through the forest. " * 57 +
               '<a href="/article">Juniper</a> grows by the water. ' +
               "There are trees on the far side of the lake. " * 61 + "</p>")
PAGES = {
    "/read": ARTICLE,
    "/measure": ARTICLE.replace("</article>", LINE_MARKER + "</article>"),
    "/find": ARTICLE.split("</article>")[0] + LINE_MARKER.removesuffix("</p>") +
             'The last tree is a <a href="/index">Hazelnut</a>.</p></article>',
    "/slow-copy": ARTICLE.replace("Under the index", "The late illustration").replace("/dot.png", "/late.png"),
    "/index": STYLE + """<title>The archive</title><h1>Archive</h1>
        <p><a href="/read">Under the index</a></p>
        <p><a href="/article">Storage engines</a></p>
        <p><a href="/quick.txt" download>Download notes</a></p>
        <form action="/search"><label>Topic <input name="topic"></label><button>Look up</button></form>""",
    "/search": STYLE + '<title>Search complete</title><h1>Matching topics</h1><p><a href="/read">Under the index</a></p>',
    "/edition": STYLE + """<title>Browse editions</title><h1>Browse editions</h1>
        <style>label,textarea,select,button {font:inherit;display:block;margin:.4em 0}textarea{max-width:95%}</style>
        <form action="/catalog">
        <label for="entry">Description for the library catalogue</label>
        <textarea id="entry" name="entry" rows="3">Maps</textarea>
        <label for="format">Format</label><select name="format" id="format">
        <option value="paper">Paperback</option><option selected value="cloth">Cloth</option></select>
        <label><input type="checkbox" name="notes" value="yes">Include notes</label>
        <button type="reset">Reset filters</button><button type="submit">Show editions</button>
        </form>""",
    "/catalog": STYLE + "<title>Catalogue</title><h1>Available editions</h1>",
    "/catalog/order": STYLE + """<title>Order a book</title><base href="../books/editions/">
        <h1>Choose an edition</h1><p>The linen edition ships in March.</p>
        <input form="order" type="hidden" name="edition" value="linen">
        <form id="order" action="/fallback"><input form="missing" type="hidden" name="unrelated" value="skip">
        <button name="order" value="yes" formaction="../reserve" formmethod="post">Reserve linen</button>
        <button formaction="data:,invalid">Other edition</button></form>""",
    "/export": STYLE + """<title>One-use download</title><h1>Export a note</h1>
        <form action="/export.txt" method="post"><input type="hidden" name="note" value="first edition">
        <button type="submit">Export note</button></form>""",
    "/sensitive": STYLE + '<title>Private violet voyage</title><h1>Private violet voyage</h1><p>Do not record the amber narwhal.</p>',
    "/long-read": ARTICLE.replace("</article>", 140 * "<p>This paragraph spans a long document. Reuse its mask even if the viewport moves.</p>" + "</article>"),
}


class MobileSite(site_.Handler):
    def do_POST(self):
        data = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        self.server.hits.append("POST " + self.path + " " + data.decode("ascii", "replace"))
        if self.path == "/books/reserve" and data == b"edition=linen&order=yes":
            self.send((STYLE + "<title>Reservation</title><h1>Linen edition reserved</h1>").encode())
            return
        if self.path != "/export.txt":
            self.send_error(404)
            return
        if data != b"note=first+edition" or sum("export.txt" in hit for hit in self.server.hits) > 1:
            self.send(b"Expired", code=410)
            return
        self.send(b"Saved first edition\n", "application/octet-stream",
                  Content_Disposition='attachment; filename="edition.txt"', Cache_Control="no-store")

    def do_GET(self):
        path = self.path.partition("?")[0]
        if path == "/sensitive":
            cookie = SimpleCookie(self.headers.get("Cookie", "")).get("who")
            self.server.private_cookie = cookie.value if cookie else None
        if path == "/storage" and "who=me" not in self.headers.get("Cookie", ""):
            # A regular profile and a private session can both use /storage.
            # Identify their values independently of the shared cookie name.
            self.server.hits.append(self.path)
            self.send(b"<title>Storage empty nocookie</title><p>No cookie</p>",
                      Set_Cookie=f"who=me-{uuid.uuid4().hex}; Max-Age=86400; Path=/")
        elif path == "/redirect":
            self.server.hits.append(self.path)
            self.send(b"", code=302, Location="/read")
        elif path == "/paper.pdf":
            self.server.hits.append(path)
            self.server.release.wait(35)
            self.send(paper(), "application/pdf", Content_Disposition='inline; filename="paper.pdf"', Cache_Control="no-store")
        elif path == "/release-pdf":
            self.server.release.set()
            self.send(b"Ready", "text/plain", Cache_Control="no-store")
        elif path in ("/table", "/table-large"):
            self.server.hits.append(path)
            columns = 10 if path == "/table" else 13
            self.send((STYLE + "<title>Travel times</title><article><h1>Travel times</h1><table><tr>" +
                       "<td>Travel</td>" * columns + "</tr></table></article>").encode(), Cache_Control="no-store")
        elif path == "/queue-link" and hasattr(self.server, "queue_link"):
            self.server.hits.append(path)
            self.server.queue_link()
            self.send(b"Queued", "text/plain", Cache_Control="no-store")
        elif path == "/waiting-file" and hasattr(self.server, "staged"):
            self.server.hits.append(path)
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Disposition", 'attachment; filename="still-writing.txt"')
            self.send_header("Content-Length", str(4 << 20))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(b"incoming bytes\n" * 32768)
            self.wfile.flush()
            self.server.release.wait(60)
            self.close_connection = True
        elif path == "/inspect-transfer" and hasattr(self.server, "staged"):
            pending = self.server.staged("empty" not in self.path)
            self.send(b"Checked", "text/plain", code=200 if pending else 409, Cache_Control="no-store")
        elif path == "/delayed-passage":
            self.server.hits.append(self.path)
            picture = "/hold-passage.png" if self.server.hits.count(self.path) > 1 else "/dot.png"
            padding = "".join(f"<p>Entry {i}. Reference catalogs store pointers to each short description.</p>"
                              for i in range(24))
            body = ARTICLE.replace("<h2>A small example", padding + "<h2>A small example")
            self.send(body.replace("/dot.png", picture).encode(), Cache_Control="no-store")
        elif path in ("/late.png", "/hold-passage.png"):
            self.server.hits.append(self.path)
            if path == "/hold-passage.png" or self.server.hits.count(self.path) > 1:
                self.server.release.wait(6)
            self.send(site_.png(300, 160), "image/png", Cache_Control="no-store")
        elif path == "/shared-retry":
            self.server.hits.append(self.path)
            if self.server.hits.count(self.path) == 1:
                self.send(ARTICLE.replace("Under the index", "Temporarily unavailable").encode(),
                          code=503, Cache_Control="no-store")
            else:
                self.send(b"", code=302, Location="/read", Cache_Control="no-store")
        elif path == "/shared-delayed":
            self.server.hits.append(self.path)
            self.server.release.wait(30)
            self.send(ARTICLE.replace("Under the index", "Delayed article").encode(), Cache_Control="no-store")
        elif path == "/other-article":
            self.server.hits.append(self.path)
            self.server.release.set()
            self.send(ARTICLE.replace("Under the index", "Another article").encode(), Cache_Control="no-store")
        elif path == "/once":
            self.server.hits.append(self.path)
            if self.server.hits.count(self.path) > 1:
                self.close_connection = True
                return
            body = ARTICLE.replace("Under the index", "Offline edition")
            body = body.replace('src="/dot.png" width="300" height="160"', 'src="/once.png"')
            self.send(body.encode(), Cache_Control="no-store")
        elif path == "/once.png":
            self.server.hits.append(self.path)
            # One visit from the page and one from the offline capture.
            if self.server.hits.count(self.path) > 2:
                self.close_connection = True
                return
            self.send(site_.png(160, 300, orientation=6), "image/png", Cache_Control="no-store")
        elif path == "/vanished":
            self.server.hits.append(self.path)
            if self.server.hits.count(self.path) == 1:
                self.send(ARTICLE.encode(), Cache_Control="no-store")
            else:
                self.server.release.wait(4)
                self.server.release.set()
                self.close_connection = True
        elif path == "/changed":
            self.server.hits.append(self.path)
            text = ARTICLE if self.server.hits.count(self.path) == 1 else ARTICLE.replace("clustered cinnamon llama", "carefully revised example")
            self.send(text.encode(), Cache_Control="no-store")
        elif path == "/search":
            self.server.hits.append(self.path)
            result = "Matching topics" if "topic=storage" in self.path else "Check your query"
            self.send(PAGES["/search"].replace("Matching topics", result).encode())
        else:
            super().do_GET()


def serve():
    server = site_.serve(PAGES, handler=MobileSite)
    server.release = threading.Event()
    server.private_cookie = None
    return server


if __name__ == "__main__":
    server = serve()
    print(server.origin, flush=True)
    try:
        signal.pause()
    finally:
        server.shutdown()

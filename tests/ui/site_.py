"""A loopback website that records requests. Every page is made here, so results never depend on the internet."""
import base64
import json
import re
import struct
import threading
import time
import zlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

FILLER = "<p>Ordinary words about databases, rivers and trains fill this paragraph so that the page scrolls.</p>"
LONG = "".join(f"<p>Paragraph {n}. " + ("The needle is here. " if n % 5 == 0 else "") + "A B-tree keeps keys sorted so a range scan reads neighbouring pages in order.</p>" for n in range(120))
PAGES = {
    "/": f'<title>Home</title><h1>Home page</h1><a id=n href="/two">Next page</a> <a id=b target=_blank href="/three">New window</a>{LONG}',
    "/two": '<title>Two</title><h1>Second</h1><textarea id=t autofocus></textarea><p><a href="/">Home</a></p>' + FILLER * 40,
    "/three": "<title>Three</title><h1>Third</h1><p>needle</p>",
    "/popup": '<title>Popup</title><button id=p onclick="w=open(\'/child\',\'_blank\',\'width=300,height=200\')">Open</button><script>setTimeout(()=>{window.blocked=!open("/three")},300)</script>',
    "/child": '<title>Child</title><script>document.title = opener ? "Child of " + opener.document.title : "Orphan"</script><button onclick="close()">Close</button>',
    "/dialogs": '<title>Dialogs</title><button id=a onclick="r=confirm(\'Delete it?\');document.title=\'Confirmed \'+r">Ask</button>',
    "/frame": '<title>Frame</title><iframe src="/two" width=300 height=200></iframe>',
    "/file": '<title>File</title><a id=d href="/slow.bin">Slow</a> <a id=e href="/evil">Evil</a> <a id=q href="/quick.txt">Quick</a> <a id=m href="mailto:a@example.org">Mail</a> <a id=l href="file:///etc/hosts">Local</a>',
    "/form": '<title>Form</title><form><input name=user autocomplete=username><input name=pw type=password autocomplete=current-password><button>Go</button></form>',
    "/buttons": '<title>Buttons</title><form action="/two"><input name="draft" value="copper">'
                '<button id="arrange" type="button">Arrange</button><button id="erase" type="reset">Reset</button>'
                '<input id="blank" type="reset" value="Start over"><button id="send">Send</button></form>',
    "/media": '<title>Media</title><audio id=a loop src="/tone.wav"></audio><button>Play</button>',
}
PARAGRAPHS = ["A database can answer a range query without reading the whole table when an index keeps its keys in order.",
    "Every insert must also update each index, so a table with nine indexes writes ten structures for one row.",
    "The planner weighs the cost of a sequential scan against the cost of random reads through the index.",
    "Covering indexes hold every column a query needs, which removes the second lookup entirely."]
PAGES["/article"] = ('<title>How storage engines find rows - Example Press</title><nav><a href="/">Home</a> <a href="/two">Archive</a></nav><article><h1>How storage engines find rows</h1>'
    + "".join(f"<h2>Part {n}</h2>" + "".join(f"<p>{p} This is section {n}.</p>" for p in PARAGRAPHS) for n in range(1, 13))
    + '<p>The clustered cinnamon llama appears only in this closing paragraph.</p><img src="/dot.png" width=300 height=160 alt="A red field"><table><tr><th>Index</th><th>Cost</th></tr><tr><td>B-tree</td><td>4</td></tr></table>'
    + '<ul><li>First point</li><li>Second point</li></ul><pre>SELECT 1;</pre></article><footer>Footer words nobody needs</footer>')
PAGES["/login"] = '<title>Login</title><h1>Sign in to the vault</h1><p>Secret onboarding text about marzipan falcons that should never be stored anywhere at all.</p><form><input type=password name=p></form>'
PAGES["/cjk"] = '<title>漢字</title><article><h1>漢字の歴史</h1>' + "<p>漢字は中国で生まれ、東アジアの多くの国で使われてきた文字である。長い歴史の中で形と意味が変化した。</p>" * 12 + "</article>"
SLOW = bytes(range(256)) * 4096 * 5


def tone():
    rate, seconds = 8000, 2
    data = bytes(128 + (40 if n // 10 % 2 else -40) for n in range(rate * seconds))
    return b"RIFF" + (36 + len(data)).to_bytes(4, "little") + b"WAVEfmt " + (16).to_bytes(4, "little") + b"\1\0\1\0" + rate.to_bytes(4, "little") * 2 + b"\1\0\x08\0data" + len(data).to_bytes(4, "little") + data


def png(width, height, *, orientation=None):
    chunk = lambda kind, data: struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    rows = (b"\0" + bytes((200, 30, 60)) * width) * height
    header = chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
    if orientation is not None:
        # Little-endian TIFF with one SHORT entry for the EXIF orientation.
        header += chunk(b"eXIf", struct.pack("<2sHIHHHIII", b"II", 42, 8, 1, 274, 3, 1, orientation, 0))
    return b"\x89PNG\r\n\x1a\n" + header + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b"")


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def send(self, body, kind="text/html; charset=utf-8", code=200, **headers):
        self.send_response(code)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        for name, value in headers.items():
            self.send_header(name.replace("_", "-"), value)
        self.end_headers()
        try:
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def do_GET(self):
        path, _, query = self.path.partition("?")
        self.server.hits.append(self.path)
        if path == "/storage":
            cookie = self.headers.get("Cookie", "")
            if "who=me" in cookie:
                self.send(b"<title>Storage set who=me</title><p>Cookie active</p>")
            else:
                self.send(b"<title>Storage empty nocookie</title><p>No cookie</p>", Set_Cookie="who=me; Max-Age=86400; Path=/")
        elif path in self.server.pages:
            self.send(self.server.pages[path].encode())
        elif path == "/slow.bin":
            self.slow()
        elif path == "/evil":
            self.send(b"#!/bin/sh\n", "application/octet-stream", Content_Disposition='attachment; filename="../../.evil\u202etxt.command"'.encode().decode("latin-1"))
        elif path == "/quick.txt":
            self.send(b"quick", "application/octet-stream", Content_Disposition="attachment")
        elif path == "/dot.png":
            self.send(png(300, 160), "image/png")
        elif path == "/tone.wav":
            self.send(tone(), "audio/wav")
        elif path == "/private-area":
            if self.headers.get("Authorization") == "Basic " + base64.b64encode(b"ada:secret").decode():
                self.server.signed_in.append(self.path)
                self.send(b"<title>Signed in</title>ok")
            else:
                self.send(b"<title>Denied</title>no", code=401, WWW_Authenticate='Basic realm="Vault"')
        elif path == "/hang":
            time.sleep(6)
            self.send(b"<title>Late</title>")
        elif path == "/endless.png":
            # Whole for the page, endless for anyone else who asks.
            if self.headers.get("Referer"):
                self.send(png(300, 160), "image/png")
            else:
                self.send_response(200)
                self.send_header("Content-Type", "image/png")
                self.end_headers()
                try:
                    while True:
                        self.wfile.write(b"x" * 65536)
                        self.server.endless += 65536
                except (BrokenPipeError, ConnectionResetError):
                    self.close_connection = True
        elif path == "/attach":
            self.send(b"saved by a plan", "text/plain", Content_Disposition="attachment; filename=note.txt")
        elif path == "/fail/slow.bin":
            self.close_connection = True
        elif path == "/drop":
            self.close_connection = True
        elif path.startswith("/n/"):
            self.send(f"<title>Page {path[3:]}</title><h1>Page {path[3:]}</h1>{LONG}".encode())
        else:
            self.send(b"<title>Missing</title>", code=404)

    def slow(self):
        """About three seconds for the whole file, resumable by range."""
        start = 0
        match = re.match(r"bytes=(\d+)-", self.headers.get("Range", ""))
        if match:
            start = int(match[1])
        self.server.ranges.append(start)
        self.send_response(206 if match else 200)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("ETag", '"fixed"')
        self.send_header("Last-Modified", "Tue, 01 Dec 2026 10:00:00 GMT")
        self.send_header("Content-Length", str(len(SLOW) - start))
        if match:
            self.send_header("Content-Range", f"bytes {start}-{len(SLOW) - 1}/{len(SLOW)}")
        self.end_headers()
        try:
            for at in range(start, len(SLOW), 65536):
                self.wfile.write(SLOW[at:at + 65536])
                time.sleep(.08)
        except (BrokenPipeError, ConnectionResetError):
            pass


class Server(ThreadingHTTPServer):
    def handle_error(self, request, client_address):
        """Killed browsers drop connections. That is part of the test."""


def serve(pages=None, *, handler=Handler):
    server = Server(("127.0.0.1", 0), handler)
    server.pages = PAGES | (pages or {})
    server.hits, server.ranges, server.endless = [], [], 0
    server.signed_in = []
    server.origin = f"http://127.0.0.1:{server.server_port}"
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server

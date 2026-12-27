"""Talks to BloodletterReader over its framed pipes. See apps/reader/session.blood."""
import json
import pathlib
import struct
import subprocess

ROOT = pathlib.Path(__file__).resolve().parents[3]
FONTS = ROOT / "apps/desktop/macOS/Fonts"
ROLES = ["Literata-Regular", "Literata-Italic", "Literata-Bold", "Literata-BoldItalic",
         "JetBrainsMono-Regular", "GrenzeGotisch", "IchorSymbols-Regular"]


class Refused(Exception):
    def __init__(self, body):
        super().__init__(f"{body['code']}: {body['reason']}")
        self.code = body["code"]


def frame(kind, payload=b""):
    return struct.pack(">IB", len(payload), ord(kind)) + payload


class Reader:
    def __init__(self, binary, fonts=ROLES, prefix=()):
        self.process = subprocess.Popen([*prefix, str(binary)], stdin=subprocess.PIPE, stdout=subprocess.PIPE, env={})
        for role, name in enumerate(fonts):
            if name:
                path = pathlib.Path(name) if "/" in str(name) else FONTS / f"{name}.ttf"
                self.ask("F", bytes([role]) + path.read_bytes())

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()

    def close(self):
        self.process.stdin.close()
        self.process.stdout.close()
        self.process.wait(10)

    def send(self, kind, payload=b""):
        self.process.stdin.write(frame(kind, payload))
        self.process.stdin.flush()

    def receive(self):
        header = self.process.stdout.read(5)
        if len(header) != 5:
            raise EOFError(f"reader exited with {self.process.wait(10)}")
        size, kind = struct.unpack(">IB", header)
        payload = self.process.stdout.read(size)
        if len(payload) != size:
            raise EOFError("reader stopped inside a reply")
        if chr(kind) == "E":
            raise Refused(json.loads(payload))
        return chr(kind), payload

    def ask(self, kind, payload=b""):
        self.send(kind, payload)
        return self.receive()[1]

    def picture(self, number, width, height, rgb):
        self.ask("I", struct.pack(">III", number, width, height) + rgb)

    def document(self, document):
        self.ask("D", document if isinstance(document, bytes) else json.dumps(document, ensure_ascii=False).encode())

    def layout(self, **settings):
        return json.loads(self.ask("L", json.dumps(settings).encode()))

    def band(self, top, rows):
        payload = self.ask("B", struct.pack(">II", top, rows))
        width, height = struct.unpack(">II", payload[:8])
        assert height == rows and len(payload) == 8 + width * height * 3
        return width, height, payload[8:]

    def geometry(self, top, rows):
        return [json.loads(line) for line in self.ask("G", struct.pack(">II", top, rows)).splitlines()]

    def export(self, **settings):
        return self.ask("X", json.dumps(settings).encode())


def document(title, blocks, **fields):
    """A PageDocument whose blocks get the identities the host would assign."""
    count = 0

    def number(block):
        nonlocal count
        count += 1
        block = {"id": f"p{count}", **block}
        if "blocks" in block:
            block["blocks"] = [number(child) for child in block["blocks"]]
        return block

    return {"ichor_document": 1, "title": title, "source": "https://example.com/", "captured": 0.0,
            "omitted": [], "blocks": [number(block) for block in blocks], **fields}

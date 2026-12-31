"""Drive the helper and native transports in lockstep, with the existing CPU goldens."""
import hashlib
import json
from contextlib import ExitStack
from pathlib import Path
import struct
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tests/integration"))
import test_reader as reference  # Also loads the existing client, corpus and picture generator.

client = reference.client
readers = [(sys.argv[1], ()), (sys.argv[2], ())]
if len(sys.argv) > 3:
    readers.append((sys.argv[3], ("/usr/bin/xcrun", "simctl", "spawn", sys.argv[4])))


def digest(data):
    return hashlib.sha256(data).hexdigest()[:32]


def exchange(transports, name, kind, payload=b""):
    outputs = []
    for reader in transports:
        reader.send(kind, payload)
        try:
            outputs.append(reader.receive())
        except client.Refused as refusal:
            outputs.append(("E", refusal.code, str(refusal)))
    for i, output in enumerate(outputs[1:], 1):
        if output != outputs[0]:
            raise AssertionError(f"{name}, {kind}: {readers[i][0]} differs from the helper")
    return outputs[0]


def check_document(name, document, golden):
    with ExitStack() as stack:
        sessions = [stack.enter_context(client.Reader(path, prefix=prefix)) for path, prefix in readers]

        def ask(kind, payload=b"", expected="K"):
            reply = exchange(sessions, name, kind, payload)
            if reply[0] != expected:
                raise AssertionError(f"{name}, {kind}: {str(reply)[:160]}")
            return reply[1]

        for number, size in reference.pictures(document).items():
            pixels = reference.markup.picture(number, *size)
            ask("I", struct.pack(">III", number, *size) + pixels)
        ask("D", json.dumps(document, ensure_ascii=False).encode())
        first = b'{"width":704,"scale":2}'
        if "refused" in golden:
            assert ask("L", first, "E") == golden["refused"]
        else:
            layout = json.loads(ask("L", first, "M"))
            assert digest(json.dumps(layout, sort_keys=True).encode()) == golden["layout"], name
            rows = layout["pixel_height"]
            entire = struct.pack(">II", 0, rows)
            assert digest(ask("G", entire, "T")) == golden["geometry"], name
            pixels = hashlib.sha256()
            for top in range(0, rows, 3000):
                count = min(3000, rows - top)
                band = ask("B", struct.pack(">II", top, count), "P")
                assert struct.unpack(">II", band[:8]) == (1408, count)
                pixels.update(band[8:])
            assert pixels.hexdigest()[:32] == golden["pixels"], name
            scene = ask("S", entire, "S")
            assert scene[:4] == b"BLSC" and scene[6] & 1, name
            if golden["pdf"] == "unsupported":
                assert ask("X", b"{}", "E") == "unsupported"
            else:
                assert digest(ask("X", b"{}", "X")) == golden["pdf"], name

        mobile = b'{"width":390,"scale":3,"margin":20}'
        reply = exchange(sessions, name, "L", mobile)
        if reply[0] == "E":
            assert reply[1] == "unsupported" and name.startswith("table"), (name, reply)
        else:
            layout = json.loads(reply[1])
            assert layout["pixel_width"] == 1170
            rows = layout["pixel_height"]
            ask("G", struct.pack(">II", 0, rows), "T")
            span = struct.pack(">II", 0, min(rows, 1800))
            ask("B", span, "P")
            scene = ask("S", span, "S")
            assert scene[:4] == b"BLSC" and scene[6] & 1, name
            delta = ask("S", span, "S")
            assert not delta[6] & 1 and delta[-4:] == bytes(4), name
            # After a failed scene, the next valid request must be independently usable.
            assert ask("S", b"", "E") == "malformed"
            assert scene == ask("S", span, "S"), name
            # A relayout invalidates earlier presentation before its masks reach the atlas.
            ask("L", mobile, "M")
            assert scene == ask("S", span, "S"), name

    assert all(reader.process.returncode == 0 for reader in sessions), name


def check_inputs():
    with ExitStack() as stack:
        sessions = [stack.enter_context(client.Reader(path, fonts=[], prefix=prefix)) for path, prefix in readers]
        url = b"https://example.invalid/article"
        html = b'<h1>Title</h1><p><a href="/article">Linked</a></p><form><input name="q"></form>'
        reply = exchange(sessions, "HTML", "H", struct.pack(">I", len(url)) + url + html)
        assert reply[0] == "H" and json.loads(reply[1])["forms"]
        order = (b'<base href="books/editions/"><form action="data:,invalid" id="reserve"></form>'
                 b'<button form="reserve" formaction="../reserve" formmethod="post">Order</button>')
        reply = exchange(sessions, "form destination", "H", struct.pack(">I", len(url)) + url + order)
        extracted = json.loads(reply[1])
        assert reply[0] == "H" and extracted["forms"][0]["action"] == ""
        button, = extracted["controls"]
        assert button["form"] == 0 and button["formmethod"] == "POST"
        assert button["formaction"] == "https://example.invalid/books/reserve"
        # The enclosing frame also includes a four-byte URL length.
        largest = struct.pack(">I", 4096) + url.ljust(4096, b"a") + html.ljust(4 << 20)
        assert exchange(sessions, "maximum HTML and URL", "H", largest)[0] == "H"
        assert exchange(sessions, "oversized HTML", "H", bytes(4) + html.ljust((4 << 20) + 1))[:2] == ("E", "limit")
        index = b'<base href="/' + b"a" * 3750 + b'/"><article>' + b'<a href="chapter">Next</a> ' * 3200 + b"</article>"
        large = struct.pack(">I", len(url)) + url + index
        assert exchange(sessions, "expanded links", "H", large)[:2] == ("E", "limit")
        assert exchange(sessions, "after limit", "H", struct.pack(">I", len(url)) + url + order) == reply
        for kind, payload in [("F", b"\0invalid"), ("D", b"{"), ("I", bytes(12)), ("H", b"")]:
            assert exchange(sessions, "damaged input", kind, payload)[0] == "E"
        valid = json.dumps(client.document("No fonts", [])).encode()
        assert exchange(sessions, "valid document", "D", valid)[0] == "K"
        assert exchange(sessions, "missing fonts", "L", b'{"width":390}')[0] == "E"
        # The pipe helper rejects the header before reading any payload. The library receives
        # an actual borrowed slice, and must refuse it without parsing or retaining its contents.
        size = (4 << 20) + 1
        sessions[0].process.stdin.write(struct.pack(">Ic", size, b"D"))
        sessions[0].process.stdin.flush()
        for reader in sessions[1:]:
            reader.send("D", bytes(size))
        for reader in sessions:
            try:
                reader.receive()
                raise AssertionError("oversized document accepted")
            except client.Refused as refusal:
                assert refusal.code == "framing"
    assert sessions[0].process.returncode == 1
    assert all(reader.process.returncode == 0 for reader in sessions[1:])


if __name__ == "__main__":
    golden = json.loads(reference.GOLDEN.read_text())
    corpus = reference.corpus()
    assert sorted(golden) == sorted(corpus)
    for name, document in corpus.items():
        check_document(name, document, golden[name])
    check_inputs()
    print(f"{len(corpus)} documents × {len(readers)} transports: layout, geometry, BLSC, pixels, PDF and malformed inputs passed")

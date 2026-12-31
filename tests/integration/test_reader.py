"""Checks BloodletterReader as its host sees it.

usage: python3 test_reader.py READER [--record]

--record rewrites the golden checksums after an intended change to layout or drawing.
"""
import hashlib
import json
import pathlib
import re
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
VISUAL = ROOT / "tests/visual/document"
sys.path.insert(0, str(VISUAL))
import client  # noqa: E402
import fuzz  # noqa: E402
import markup  # noqa: E402

READER = pathlib.Path(sys.argv[1]).resolve()
GOLDEN = VISUAL / "golden.json"
FUZZ_CASES = 300


def pictures(document):
    found = {}

    def visit(blocks):
        for block in blocks:
            image = block.get("image") or {}
            if image.get("id") is not None:
                found[image["id"]] = image["width"], image["height"]
            visit(block.get("blocks") or [])
    visit(document["blocks"])
    return found


def digests(document):
    digest = lambda data: hashlib.sha256(data).hexdigest()[:32]
    with client.Reader(READER) as reader:
        for number, size in pictures(document).items():
            reader.picture(number, *size, markup.picture(number, *size))
        reader.document(document)
        out = {}
        try:
            layout = reader.layout(width=704, scale=2)
        except client.Refused as refusal:
            return {"refused": refusal.code}
        rows = layout["pixel_height"]
        out["layout"] = digest(json.dumps(layout, sort_keys=True).encode())
        out["missing"] = layout["missing"]
        pixels = hashlib.sha256()
        for top in range(0, rows, 3000):
            pixels.update(reader.band(top, min(3000, rows - top))[2])
        out["pixels"] = pixels.hexdigest()[:32]
        out["geometry"] = digest(reader.ask("G", struct.pack(">II", 0, rows)))
        try:
            out["pdf"] = digest(reader.export())
        except client.Refused as refusal:
            out["pdf"] = refusal.code
        return out


def corpus():
    return {path.stem: json.loads(path.read_text()) for path in sorted((VISUAL / "corpus").glob("*.json"))}


class Protocol(unittest.TestCase):
    def refused(self, code, work):
        with self.assertRaises(client.Refused) as caught:
            work()
        self.assertEqual(caught.exception.code, code)

    def test_requests_out_of_order_are_refused_and_the_session_survives(self):
        with client.Reader(READER) as reader:
            self.refused("state", lambda: reader.layout(width=700))
            self.refused("state", lambda: reader.band(0, 1))
            self.refused("state", lambda: reader.export())
            self.refused("malformed", lambda: reader.ask("Q"))
            self.refused("malformed", lambda: reader.ask("F", b"\x09font"))
            self.refused("malformed", lambda: reader.document(b"{"))
            reader.document(client.document("Still here", []))
            layout = reader.layout(width=700, scale=1)
            self.refused("malformed", lambda: reader.band(layout["pixel_height"], 1))
            self.refused("malformed", lambda: reader.band(0, 0))
            self.refused("malformed", lambda: reader.band(2**32 - 1, 2**32 - 1))
            self.assertEqual(reader.band(0, 10)[:2], (700, 10))
            self.refused("malformed", lambda: reader.layout(width=700, scale=8))
            self.refused("state", lambda: reader.band(0, 1))

    def test_without_fonts_layout_is_refused(self):
        with client.Reader(READER, fonts=[]) as reader:
            reader.document(client.document("No fonts", []))
            self.refused("malformed", lambda: reader.layout(width=700))

    def test_broken_framing_ends_the_session(self):
        for data in (b"\0", b"\0\0\0\2D{", b"\xff\xff\xff\xffD", b"\0\1\0\0L"):
            run = subprocess.run([READER], input=data, capture_output=True, timeout=10)
            self.assertEqual(run.returncode, 1, data)
            self.assertIn(b'"framing"', run.stdout)
        self.assertEqual(subprocess.run([READER], input=b"", timeout=10).returncode, 0)

    def test_pictures_must_match_their_dimensions(self):
        with client.Reader(READER, fonts=[]) as reader:
            self.refused("malformed", lambda: reader.picture(1, 2, 2, b"\0" * 11))
            self.refused("malformed", lambda: reader.picture(1, 2**32 - 1, 2**32 - 1, b"\0" * 3))
            reader.picture(1, 2, 2, b"\0" * 12)
            self.refused("malformed", lambda: reader.picture(1, 2, 2, b"\0" * 12))

    def test_every_character_that_no_font_draws_is_counted(self):
        # Arabic, a Han pair, an emoji with a joiner, Hebrew that Literata lacks and a reversing control.
        text = "ok سلام 漢字 🙂\u200d \u05d0 \u202e."
        with client.Reader(READER) as reader:
            reader.document(client.document("", [{"kind": "paragraph", "spans": [{"t": text}]}]))
            layout = reader.layout(width=700)
            self.assertEqual(layout["missing"], 9)
            self.assertEqual(sorted(map(chr, layout["unknown"])), sorted(set("سلام漢字🙂\u05d0\u202e")))

    def test_accents_attach_to_their_letters(self):
        with client.Reader(READER) as reader:
            widths = []
            for text in ("café naïve Ångström", "cafe\u0301 nai\u0308ve A\u030angstro\u0308m"):
                reader.document(client.document("", [{"kind": "paragraph", "spans": [{"t": text}]}]))
                layout = reader.layout(width=700)
                self.assertEqual(layout["missing"], 0)
                widths.append(sum(piece["w"] for piece in reader.geometry(0, layout["pixel_height"])))
            # Kerning may treat a composed letter differently from its base.
            self.assertAlmostEqual(*widths, delta=.5)

    def test_geometry_covers_a_range_and_nothing_else(self):
        with client.Reader(READER) as reader:
            reader.document(corpus()["docs-page"])
            layout = reader.layout(width=704, scale=2)
            whole = reader.geometry(0, layout["pixel_height"])
            part = reader.geometry(600, 400)
            self.assertEqual(part, [p for p in whole if p["y"] < 500 and p["y"] + p["h"] > 300])
            for piece in whole:
                self.assertEqual(len(piece["c"]), piece["n"] + 1)
                self.assertEqual(piece["c"], sorted(piece["c"]))

    def test_parent_offsets_do_not_depend_on_json_key_order(self):
        affected = {"deep-nesting": ["p3", "p6", "p9"], "lists-loose": ["p5"],
                    "lists-nested": ["p2", "p4", "p9", "p13"]}
        documents = corpus()

        def parents_first(block):
            children = block.get("blocks")
            if children:
                block["blocks"] = [parents_first(child) for child in children]
            return dict(sorted(block.items(), key=lambda item: item[0] == "blocks"))

        with client.Reader(READER) as reader:
            def draw(document):
                reader.document(document)
                layout = reader.layout(width=704, scale=2)
                return reader.geometry(0, layout["pixel_height"])

            for name, parents in affected.items():
                with self.subTest(name):
                    original = documents[name]
                    pieces = draw(original)
                    self.assertEqual(pieces, draw(parents_first(original)))
                    for parent in parents:
                        self.assertEqual(next(piece["o"] for piece in pieces if piece["b"] == parent), 0)


class Corpus(unittest.TestCase):
    def test_output_matches_the_recorded_checksums(self):
        golden = json.loads(GOLDEN.read_text())
        documents = corpus()
        self.assertGreaterEqual(len(documents), 25)
        self.assertEqual(sorted(golden), sorted(documents))
        for name, document in documents.items():
            with self.subTest(name):
                self.assertEqual(digests(document), golden[name])

    def test_export_is_a_readable_file_with_its_own_offsets(self):
        with client.Reader(READER) as reader:
            reader.document(corpus()["article-short"])
            data = reader.export()
        start = int(data.rsplit(b"startxref\n", 1)[1].split()[0])
        table = data[start:].split(b"\n")
        count = int(table[1].split()[1])
        for number in range(1, count):
            offset = int(table[2 + number].split()[0])
            self.assertTrue(data[offset:].startswith(b"%d 0 obj" % number))
        for forbidden in (b"/CreationDate", b"/ModDate", b"/JavaScript", b"/Launch"):
            self.assertNotIn(forbidden, data)


class Hostile(unittest.TestCase):
    def test_seeded_damage_never_stops_the_process(self):
        run = subprocess.run([sys.executable, "-B", VISUAL / "fuzz.py", READER, "1", str(FUZZ_CASES)],
                             capture_output=True, text=True)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        print(run.stdout.strip())

    def test_length_lies_do_not_reserve_memory(self):
        # The largest announced payload with one byte behind it.
        run = subprocess.run(["/usr/bin/time", "-l", READER], input=struct.pack(">IB", 134217740, ord("I")) + b"\0",
                             capture_output=True) if sys.platform == "darwin" else None
        if run:
            peak = int(re.search(rb"(\d+)\s+maximum resident", run.stderr)[1])
            self.assertLess(peak, 16 << 20)

    def test_documents_at_the_limits_answer_in_time(self):
        plain = lambda text: {"kind": "paragraph", "spans": [{"t": text}]}
        shapes = {
            "blocks": [plain("word " * 20)] * 19990, "word": [plain("w" * 2_000_000)],
            "code": [{"kind": "code", "text": " " * 2_000_000}], "marks": [plain("e" + "\u0301" * 900_000)],
            "table": [{"kind": "table", "rows": [[{"spans": [{"t": "a"}]}] * 10] * 14000}],
        }
        for name, blocks in shapes.items():
            with self.subTest(name), client.Reader(READER) as reader:
                timer = __import__("threading").Timer(10, reader.process.kill)
                timer.start()
                data = json.dumps(client.document("", blocks), ensure_ascii=False, separators=(",", ":")).encode()
                reader.document(data)
                rows = reader.layout(width=704, scale=2)["pixel_height"]
                reader.band(rows // 2, min(1000, rows - rows // 2))
                timer.cancel()


@unittest.skipUnless(sys.platform == "darwin" and shutil.which("xcrun"), "needs macOS and its compilers")
class Mac(unittest.TestCase):
    def setUp(self):
        self.work = pathlib.Path(tempfile.mkdtemp()).resolve()
        self.addCleanup(shutil.rmtree, self.work)

    def test_the_sandbox_refuses_files_sockets_and_processes(self):
        source = (ROOT / "apple/Sources/IchorReader/Confinement.swift").read_text()
        profile = re.search(r'static let confinement = """\n(.*?)"""', source, re.S)[1]
        probe, secret = self.work / "probe", self.work / "secret"
        subprocess.run(["xcrun", "clang", "-o", probe, VISUAL / "probe.c"], check=True)
        secret.write_text("secret")
        with socket.create_server(("127.0.0.1", 0)) as server:
            def attempt(prefix, output):
                arguments = [probe, secret, self.work / output, str(server.getsockname()[1])]
                run = subprocess.run([*prefix, *arguments], capture_output=True, text=True, env={}, timeout=20)
                return dict(line.split() for line in run.stdout.splitlines()), run.returncode
            free, _ = attempt([], "free")
            confined, status = attempt(["/usr/bin/sandbox-exec", "-D", f"HELPER={probe}", "-p", profile], "confined")
        # Without the profile every attempt works, and the last one replaces the probe before it can report.
        self.assertEqual(set(free.values()), {"allowed"}, free)
        self.assertEqual(len(free), 9)
        self.assertEqual(set(confined.values()), {"denied"}, confined)
        self.assertEqual((len(confined), status), (10, 0))
        self.assertFalse((self.work / "confined").exists())

    def test_the_swift_client_drives_the_sandboxed_helper(self):
        stuck = self.work / "stuck.c"
        stuck.write_text("#include <unistd.h>\nint main(void) { for (;;) pause(); }\n")
        subprocess.run(["xcrun", "clang", "-o", self.work / "stuck", stuck], check=True)
        subprocess.run([ROOT / "tools/swift-mac.sh", "-warnings-as-errors", "-O",
                        VISUAL / "renderer.swift", "-o", self.work / "renderer"], check=True)
        run = subprocess.run([self.work / "renderer", READER, client.FONTS, VISUAL / "corpus", self.work / "stuck"],
                             capture_output=True, text=True, timeout=60)
        self.assertIn("DocumentRenderer passed", run.stdout, run.stdout + run.stderr)


if __name__ == "__main__":
    if "--record" in sys.argv:
        GOLDEN.write_text(json.dumps({name: digests(document) for name, document in corpus().items()},
                                     indent=1, sort_keys=True) + "\n")
    else:
        unittest.main(argv=sys.argv[:1])

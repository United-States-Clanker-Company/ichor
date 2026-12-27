"""Compares Bloodletter's layout and pixels with WebKit's for every document in the corpus.

usage: python3 compare.py READER WEBKIT OUTPUT_DIR [NAME...]   (needs pillow and numpy)

Both engines get the same fonts, text and measurements. Reported per document:
  lines    text lines in each engine
  breaks   share of lines that begin at the same character
  shift    largest difference in a block's top edge, in points
  edge     largest difference in a line's left or right edge, in points
  ink      mean and worst difference in coverage over 8 x 8 point cells, 0 to 1
"""
import json
import pathlib
import shutil
import subprocess
import sys

import numpy as np
from PIL import Image

import client
import markup

HERE = pathlib.Path(__file__).resolve().parent
WIDTH = 704  # points
# Set from the observed corpus, with room for WebKit's own rounding. See docs/PERFORMANCE.md.
LIMITS = {"breaks": 0.99, "shift": 0.6, "edge": 1.25, "ink": 0.006}
# Where Bloodletter departs from WebKit on purpose. These are reported but do not fail.
DIFFERENT = {
    "code-long": "breaks a path after its slashes, as UAX #14 allows, where WebKit splits a word",
    "table-digest": "breaks a word too wide for its column, where WebKit lets the table overflow",
}


def ours(reader, document):
    with client.Reader(reader) as r:
        numbers = {}
        def visit(blocks):
            for block in blocks:
                image = block.get("image") or {}
                if image.get("id") is not None:
                    numbers[image["id"]] = image["width"], image["height"]
                visit(block.get("blocks") or [])
        visit(document["blocks"])
        for number, size in numbers.items():
            r.picture(number, *size, markup.picture(number, *size))
        r.document(document)
        layout = r.layout(width=WIDTH, scale=2)
        rows = layout["pixel_height"]
        pixels = b"".join(r.band(top, min(4000, rows - top))[2] for top in range(0, rows, 4000))
        lines, sizes = {}, {}
        for piece in r.geometry(0, rows):
            if "p" in piece:
                continue
            block = lines.setdefault(piece["b"], [])
            sizes[piece["b"]] = round(piece["h"] / 1.42, 2)
            # Pieces of one line touch, apart from the gaps left by collapsed spaces.
            near = block and abs(block[-1][3] - piece["y"]) < .01 and -.05 < piece["x"] - block[-1][2]
            if near and piece["o"] - block[-1][4] < 3 and piece["x"] - block[-1][2] < 1:
                block[-1][2:5] = piece["x"] + piece["w"], piece["y"], piece["o"] + piece["n"]
            else:
                block.append([piece["o"], piece["x"], piece["x"] + piece["w"], piece["y"],
                              piece["o"] + piece["n"]])
        image = Image.frombytes("RGB", (layout["pixel_width"], rows), pixels)
        return layout, lines, sizes, image


def starts(found, table):
    # Browser offsets count a table's cells without the separators our own text puts between them.
    return [line[0] for line in found] if not table else [round(line[1]) for line in found]


def cells(image, size):
    gray = np.asarray(image.convert("L"), dtype=float) / 255
    rows, columns = gray.shape[0] // size, gray.shape[1] // size
    return gray[:rows * size, :columns * size].reshape(rows, size, columns, size).mean((1, 3))


def compare(document, layout, mine, picture, reference, shot):
    tables = set()
    def visit(blocks):
        for block in blocks:
            if block["kind"] == "table":
                tables.add(block["id"])
            visit(block.get("blocks") or [])
    visit(document["blocks"])
    tops = {name: y for name, y, _ in layout["blocks"]}
    total = same = other = 0
    shift = edge = 0.0
    notes = []
    for name, block in reference["blocks"].items():
        theirs, found = block["lines"], mine.get(name, [])
        total += len(found)
        other += len(theirs)
        a, b = starts(found, name in tables), starts(theirs, name in tables)
        # Captions follow the alternative text, so compare offsets from the block's first line.
        a, b = [v - a[0] for v in a] if a else a, [v - b[0] for v in b] if b else b
        agreed = sum(1 for x, y in zip(a, b) if abs(x - y) <= (2 if name in tables else 0))
        same += agreed
        if agreed < max(len(a), len(b)):
            notes.append(f"{name}: {len(a)} lines, WebKit {len(b)}")
            continue
        for x, y in zip(found, theirs):
            edge = max(edge, abs(x[1] - y[1]), abs(x[2] - y[2]))
        if name in tops:
            shift = max(shift, abs(tops[name] - block["y"]))
    rows = min(picture.height, shot.height)
    box = (0, 0, min(picture.width, shot.width), rows)
    a, b = cells(picture.crop(box), 16), cells(shot.crop(box), 16)
    difference = np.abs(a - b)
    ink = max(1e-6, float(np.maximum(a.max() - a, b.max() - b).mean()))
    return {"lines": [total, other], "breaks": same / max(total, other) if total or other else 1.0, "shift": shift, "edge": edge,
            "ink": float(difference.mean()), "worst": float(difference.max()), "coverage": ink,
            "height": [layout["height"], reference["height"]], "notes": notes}


def main():
    reader, webkit, output = sys.argv[1:4]
    output = pathlib.Path(output).resolve()
    shutil.rmtree(output, ignore_errors=True)
    output.mkdir(parents=True)
    (output / "fonts").mkdir()
    for font in client.FONTS.glob("*.ttf"):
        shutil.copy(font, output / "fonts")
    results, results_by_name, pages = {}, {}, []
    for path in sorted((HERE / "corpus").glob("*.json")):
        if sys.argv[4:] and path.stem not in sys.argv[4:]:
            continue
        document = json.loads(path.read_text())
        try:
            layout, lines, sizes, picture = ours(reader, document)
        except client.Refused as refusal:
            results[path.stem] = {"refused": str(refusal)}
            continue
        if layout["missing"]:
            results[path.stem] = {"missing": layout["missing"]}
            continue
        picture.save(output / f"{path.stem}.ours.png")
        page = output / f"{path.stem}.html"
        page.write_text(markup.page(document, "fonts", sizes))
        pages.append(page)
        results_by_name[path.stem] = document, layout, lines, picture
    if pages:
        subprocess.run([webkit, output, output, str(WIDTH), *pages], check=True)
    failed, departed = [], []
    for name, (document, layout, lines, picture) in results_by_name.items():
        reference = json.loads((output / f"{name}.json").read_text())
        shot = Image.open(output / f"{name}.png").convert("RGB")
        r = results[name] = compare(document, layout, lines, picture, reference, shot)
        if (r["breaks"] < LIMITS["breaks"] or r["shift"] > LIMITS["shift"] or r["edge"] > LIMITS["edge"] or
                r["ink"] > LIMITS["ink"]):
            (departed if name in DIFFERENT else failed).append(name)
    for name, r in sorted(results.items()):
        if "lines" not in r:
            print(f"{name:16} {r}")
            continue
        print(f"{name:16} lines {r['lines'][0]:4}/{r['lines'][1]:<4} breaks {r['breaks']:7.2%} shift {r['shift']:5.2f} "
              f"edge {r['edge']:5.2f} ink {r['ink']:.4f} worst {r['worst']:.2f} height {r['height'][0]:.1f}/{r['height'][1]:.1f}"
              + ("  FAIL " + "; ".join(r["notes"][:4]) if name in failed else f"  DIFFERS: {DIFFERENT[name]}" if name in departed else ""))
    (output / "results.json").write_text(json.dumps(results, indent=1))
    within = len(results_by_name) - len(failed) - len(departed)
    print(f"{len(results)} documents: {within} within limits, {len(departed)} differ by design, {len(failed)} fail, "
          f"{len(results) - len(results_by_name)} left to WebKit")
    return 1 if failed else 0


sys.exit(main())

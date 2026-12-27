"""Checks Bloodletter's reading of real fonts against fontTools.

usage: python3 check_fonts.py READER FONT_DIR   (needs fonttools)

For each TrueType file, every character that both sides can draw must have the same advance, and
every pair of common letters the same kerning. Fonts without glyf outlines must be refused.
"""
import pathlib
import sys

from fontTools.ttLib import TTFont, TTLibError

import client

SIZE = 50
PAIRS = "AVWTYLPFavwytoerTo.,-"


def kerning(font):
    """Pair adjustments from the first matching GPOS kern subtable, as the engine reads them."""
    table = font["GPOS"].table if "GPOS" in font else None
    if not table or not table.FeatureList or not table.ScriptList:
        return lambda a, b: 0
    scripts = {r.ScriptTag: r.Script.DefaultLangSys for r in table.ScriptList.ScriptRecord}
    system = scripts.get("latn") or scripts.get("DFLT")
    subtables = []
    for index in system.FeatureIndex if system else []:
        record = table.FeatureList.FeatureRecord[index]
        if record.FeatureTag == "kern":
            for number in record.Feature.LookupListIndex:
                for sub in table.LookupList.Lookup[number].SubTable:
                    sub = getattr(sub, "ExtSubTable", sub)
                    if sub.LookupType == 2:
                        subtables.append(sub)

    def pair(a, b):
        for sub in subtables:
            if a not in sub.Coverage.glyphs:
                continue
            if sub.Format == 1:
                for record in sub.PairSet[sub.Coverage.glyphs.index(a)].PairValueRecord:
                    if record.SecondGlyph == b:
                        return getattr(record.Value1, "XAdvance", 0) if record.Value1 else 0
                continue
            row = sub.Class1Record[sub.ClassDef1.classDefs.get(a, 0)]
            value = row.Class2Record[sub.ClassDef2.classDefs.get(b, 0)].Value1
            return getattr(value, "XAdvance", 0) if value else 0
        return 0
    return pair


def main():
    checked = refused = glyphs = pairs = 0
    failed = []
    for path in sorted(pathlib.Path(sys.argv[2]).rglob("*.ttf")):
        try:
            font = TTFont(path)
            usable = "glyf" in font and any(t.format in (4, 12) and t.isUnicode() for t in font["cmap"].tables)
        except TTLibError:
            usable = False
        with client.Reader(sys.argv[1], fonts=[]) as reader:
            try:
                reader.ask("F", b"\0" + path.read_bytes())
            except client.Refused as refusal:
                refused += 1
                if usable:
                    failed.append(f"{path.name}: {refusal}")
                continue
            if not usable:
                failed.append(f"{path.name}: accepted without usable tables")
                continue
            checked += 1
            units, metrics, names = font["head"].unitsPerEm, font["hmtx"], font.getBestCmap()
            pair = kerning(font)

            def measure(texts):
                rows = [{"kind": "paragraph", "spans": [{"t": text}]} for text in texts]
                reader.document(client.document("", rows))
                layout = reader.layout(width=4000, measure=4000, size=SIZE, scale=1)
                return layout, {p["b"]: p for p in reader.geometry(0, layout["pixel_height"])}
            letters = [c for c in names if 33 <= c < 0x590 and not 0x300 <= c < 0x370 and not 0x483 <= c < 0x48A and c not in (0x7F, 0xA0, 0xAD)
                       and not 0x80 <= c < 0xA0]
            layout, found = measure([chr(c) for c in letters]) if letters else ({"unknown": []}, {})
            for i, c in enumerate(letters):
                glyphs += 1
                want = metrics[names[c]][0] * SIZE / units
                if c in layout["unknown"] or abs(found[f"p{i + 1}"]["w"] - want) > .02:
                    failed.append(f"{path.name}: U+{c:04X} is {found.get(f'p{i + 1}', {}).get('w')}, expected {want}")
            common = [a + b for a in PAIRS for b in PAIRS if ord(a) in names and ord(b) in names]
            _, found = measure(common) if common else (None, {})
            for i, text in enumerate(common):
                pairs += 1
                a, b = names[ord(text[0])], names[ord(text[1])]
                want = (metrics[a][0] + metrics[b][0] + pair(a, b)) * SIZE / units
                if abs(found[f"p{i + 1}"]["w"] - want) > .03:
                    failed.append(f"{path.name}: {text} is {found[f'p{i + 1}']['w']}, expected {want:.2f}")
    print(f"{checked} fonts agree on {glyphs} advances and {pairs} pairs, {refused} refused, {len(failed)} differences")
    print("\n".join(failed[:20]))
    return 1 if failed else 0


sys.exit(main())

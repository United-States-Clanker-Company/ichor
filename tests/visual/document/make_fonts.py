"""Rebuild the reading fonts from pinned google/fonts sources.

usage: python3 -I make_fonts.py SOURCE_DIR OUTPUT_DIR   (needs fonttools 4.60.1)

SOURCE_DIR holds the files named in SOURCES, saved under those names. Their digests are checked.
Each reading font is one static instance, without hinting, with every character of its source
and only the kerning and mark positioning that Bloodletter reads. IchorSymbols holds the arrows,
operators, shapes and dingbats that those fonts lack, merged from two Noto fonts.
"""
import hashlib
import pathlib
import sys

from fontTools import merge, subset
from fontTools.ttLib import TTFont
from fontTools.varLib import instancer

REVISION = "d50d12f162efc7bde4ce60f64b03949c56c9f317"  # github.com/google/fonts
SOURCES = {
    "Literata.var.ttf": ("ofl/literata/Literata[opsz,wght].ttf",
                         "b41138c9373112f32abb589cc22e8674b06ed4048b0c513be922bdd26f274440"),
    "Literata-Italic.var.ttf": ("ofl/literata/Literata-Italic[opsz,wght].ttf",
                                "d483dfaeba9cbf4ce71d32a52ee65df82f7e35b15fff8d1011cdb242d1fcd465"),
    "JetBrainsMono.var.ttf": ("ofl/jetbrainsmono/JetBrainsMono[wght].ttf",
                              "48715a42ec242c21e9f02692891e147d022299a52e48d5e413e1a942193ffeda"),
    "NotoSansMath.ttf": ("ofl/notosansmath/NotoSansMath-Regular.ttf",
                         "3f495fe933c06786e4d5f6d86b8ee70b6753a68ee3b9d87528726de0f6e2c47d"),
    "NotoSansSymbols2.ttf": ("ofl/notosanssymbols2/NotoSansSymbols2-Regular.ttf",
                             "7d5fb73b7ca67a6798101741f5d280a3d016a56a197afcd4199dbb57b4b82a21"),
}
INSTANCES = [
    ("Literata.var.ttf", "Literata-Regular", "Regular", {"opsz": 14, "wght": 400}),
    ("Literata-Italic.var.ttf", "Literata-Italic", "Italic", {"opsz": 14, "wght": 400}),
    ("Literata.var.ttf", "Literata-Bold", "Bold", {"opsz": 14, "wght": 700}),
    ("Literata-Italic.var.ttf", "Literata-BoldItalic", "Bold Italic", {"opsz": 14, "wght": 700}),
    ("JetBrainsMono.var.ttf", "JetBrainsMono-Regular", "Regular", {"wght": 400}),
]


SYMBOLS = [("NotoSansMath.ttf", [(0x2100, 0x2300), (0x25A0, 0x2600), (0x27C0, 0x27F0), (0x2900, 0x2980)]),
           ("NotoSansSymbols2.ttf", [(0x2300, 0x2400), (0x25A0, 0x27C0), (0x2B00, 0x2B60)])]


def rename(font, family, style, postscript):
    for record, text in ((1, family), (2, style), (4, f"{family} {style}"), (6, postscript)):
        font["name"].setName(text, record, 3, 1, 0x409)


def save(font, path):
    font.save(path)
    print(hashlib.sha256(path.read_bytes()).hexdigest(), path.stat().st_size, path.name)


def symbols(source, output):
    taken, parts, times = set(), [], []
    for name, ranges in SYMBOLS:
        font = TTFont(source / name, recalcTimestamp=False)
        wanted = {c for low, high in ranges for c in range(low, high) if c in font.getBestCmap()} - taken
        taken |= wanted
        options = subset.Options(hinting=False, layout_features=[], notdef_outline=True, recalc_timestamp=False,
                                 name_IDs=[0, 13, 14], drop_tables=["MATH", "GPOS", "GSUB", "GDEF", "meta", "DSIG", "vhea", "vmtx"])
        subsetter = subset.Subsetter(options)
        subsetter.populate(unicodes=wanted)
        subsetter.subset(font)
        times.append(font["head"].modified)
        parts.append(output / f".{name}")
        font.save(parts[-1])
    font = merge.Merger().merge([str(part) for part in parts])
    font.recalcTimestamp = False
    font["head"].created = font["head"].modified = max(times)
    for part in parts:
        part.unlink()
    rename(font, "Ichor Symbols", "Regular", "IchorSymbols-Regular")
    save(font, output / "IchorSymbols-Regular.ttf")


def main():
    source, output = map(pathlib.Path, sys.argv[1:3])
    for name, (_, digest) in SOURCES.items():
        if hashlib.sha256((source / name).read_bytes()).hexdigest() != digest:
            sys.exit(f"{name} differs from the pinned source")
    output.mkdir(parents=True, exist_ok=True)
    for name, postscript, style, axes in INSTANCES:
        font = TTFont(source / name, recalcTimestamp=False)
        family = font["name"].getDebugName(16) or font["name"].getDebugName(1)
        instancer.instantiateVariableFont(font, axes, inplace=True, overlap=instancer.OverlapMode.KEEP_AND_SET_FLAGS)
        options = subset.Options(hinting=False, layout_features=["kern", "mark"], notdef_outline=True,
                                 name_IDs=[0, 1, 2, 3, 4, 5, 6, 13, 14], recalc_timestamp=False,
                                 drop_tables=["DSIG", "VVAR", "vhea", "vmtx", "STAT", "gasp"])
        subsetter = subset.Subsetter(options)
        subsetter.populate(unicodes=font.getBestCmap())
        subsetter.subset(font)
        rename(font, family, style, postscript)
        save(font, output / f"{postscript}.ttf")
    symbols(source, output)


main()

"""Turns Web Platform Tests into line-breaking vectors that Bloodletter runs offline.

usage: python3 -I wpt.py WPT_CHECKOUT [--write]

Every test under DIRECTORIES counts. Three shapes of test become vectors:
  - text in Ahem, whose glyphs are all one em wide, against a reference with explicit breaks or
    against a red copy that the text has to cover
  - "may a line break at this character", judged by whether the box grew past one line
  - "which characters may begin or end a line", against a copy with an explicit break
Each property that affects layout must have an equivalent here. Anything else is unsupported,
with the first reason found. A vector's lines mark ink with X, blanks with a space and cells that
either result satisfies with ?.
--write replaces engine/bloodletter/document/wpt_tests.blood.
"""
import collections
import html.parser
import json
import pathlib
import re
import subprocess
import sys

REVISION = "4ad746aa56904f76f7ae069c404c66de1e30564d"
DIRECTORIES = [f"css/css-text/{name}" for name in
               ("line-breaking", "white-space", "overflow-wrap", "word-break", "tab-size", "hyphens", "i18n")]
TARGET = pathlib.Path(__file__).resolve().parents[3] / "engine/bloodletter/document/wpt_tests.blood"
VOID = {"br", "meta", "link", "img", "input", "hr", "wbr"}
# Painting and decoration never move text in these tests.
PAINT = {"color", "background", "background-color", "background-image", "background-size", "background-repeat",
         "background-position", "outline", "text-decoration", "z-index", "font-variant-ligatures", "border-color"}
INHERITED = {"font-family", "font-size", "white-space", "overflow-wrap", "word-wrap", "word-break", "line-break",
             "hyphens", "tab-size", "line-height", "text-align", "text-indent", "letter-spacing", "word-spacing"}
NEUTRAL = {"word-break": {"normal"}, "line-break": {"auto"}, "hyphens": {"manual", "none"}, "text-align": {"left", "start"},
           "text-indent": {"0"}, "letter-spacing": {"0", "normal"}, "word-spacing": {"0", "normal"}, "display": {"block"},
           "position": {"static", "relative"}, "margin": {"0", "0px"}, "padding": {"0", "0px"},
           "float": {"none"}, "overflow": {"hidden", "visible", "clip"}, "text-wrap": {"wrap"}}


class Unsupported(Exception):
    pass


class Node:
    def __init__(self, tag, attributes, parent):
        self.tag, self.attributes, self.parent, self.children = tag, dict(attributes), parent, []


class Tree(html.parser.HTMLParser):
    def __init__(self, text):
        super().__init__(convert_charrefs=True)
        self.root = self.at = Node("html", {}, None)
        self.feed(text)
        self.close()

    def handle_starttag(self, tag, attributes):
        if tag in ("html", "head", "body"):
            self.root.attributes.update(dict(attributes)) if tag == "body" else None
            return
        if tag == "p":
            node = self.at
            while node and node.tag != "p":
                node = node.parent
            if node:
                self.at = node.parent
        node = Node(tag, attributes, self.at)
        self.at.children.append(node)
        if tag not in VOID:
            self.at = node

    def handle_endtag(self, tag):
        node = self.at
        while node and node.tag != tag:
            node = node.parent
        if node and node.parent:
            self.at = node.parent

    def handle_data(self, data):
        self.at.children.append(data)


def rules_of(tree):
    out = []

    def visit(node):
        for child in node.children:
            if isinstance(child, Node):
                if child.tag == "style":
                    text = re.sub(r"/\*.*?\*/", "", "".join(c for c in child.children if isinstance(c, str)), flags=re.S)
                    if "@" in text:
                        raise Unsupported("at-rule")
                    for selector, body in re.findall(r"([^{}]+)\{([^{}]*)\}", text):
                        for one in selector.split(","):
                            out.append((one.strip(), body))
                visit(child)
    visit(tree.root)
    return out


def matches(selector, node):
    if re.fullmatch(r"[\w\-.#* >]+", selector) is None:
        raise Unsupported("selector")
    direct = re.fullmatch(r"([^ >]+) *> *([^ >]+)", selector)
    if direct:
        return matches(direct[2], node) and bool(node.parent) and matches(direct[1], node.parent)
    if ">" in selector:
        raise Unsupported("selector")
    parts = selector.split()
    found = re.fullmatch(r"(\*|[\w-]*)((?:[.#][\w-]+)*)", parts[-1])
    tag, rest = found[1], re.findall(r"[.#][\w-]+", found[2])
    if tag not in ("", "*", node.tag):
        return False
    for item in rest:
        value = node.attributes.get("class" if item[0] == "." else "id") or ""
        if item[1:] not in value.split():
            return False
    if len(parts) == 1:
        return True
    up = node.parent
    while up:
        if matches(" ".join(parts[:-1]), up):
            return True
        up = up.parent
    return False


def style_of(node, rules):
    own = {}
    ranked = [((s.count("#"), s.count("."), i), body) for i, (s, body) in enumerate(rules) if matches(s, node)]
    bodies = [body for _, body in sorted(ranked, key=lambda r: r[0])] + [node.attributes.get("style") or ""]
    if node.tag == "pre":
        own["white-space"] = "pre"
    for body in bodies:
        for declaration in filter(str.strip, body.split(";")):
            name, _, value = declaration.partition(":")
            name, value = name.strip().lower(), value.replace("!important", "").strip().lower()
            if name == "font":
                size = re.match(r"(?:normal |bold )?([\d.]+(?:px|em|rem|pt))(?:/\S+)?\s+(.+)", value)
                if not size:
                    raise Unsupported("font shorthand")
                own["font-size"], own["font-family"] = size[1], size[2]
            else:
                own["overflow-wrap" if name == "word-wrap" else name] = value
    inherited = {k: v for k, v in node.parent.style.items() if k in INHERITED} if node.parent else {}
    node.style = {**inherited, **own}
    node.own = own
    for child in node.children:
        if isinstance(child, Node):
            style_of(child, rules)


def pixels(value, size):
    found = re.fullmatch(r"([\d.]+)(px|em|ch|ic)?", value)
    if not found:
        raise Unsupported(f"length {value.split('(')[0]}")
    return float(found[1]) * (size if found[2] in ("em", "ch", "ic") else 1)


def size_of(node):
    size = node.style.get("font-size", "16px")
    if size.endswith("em"):
        raise Unsupported("relative font size")
    return pixels(size, 16)


def text_of(node, inside):
    out = ""
    for child in node.children:
        if isinstance(child, str):
            out += child
        elif child.tag == "br":
            out += "\ue000"
        elif child.tag == "wbr":
            out += "\u200b"
        elif child.tag in ("script", "style"):
            continue
        elif child.tag in ("span", "b", "i", "em", "strong", "a", "bdi", "mark"):
            extra = {k for k in child.own if k not in PAINT and not (k in inside.style and inside.style[k] == child.own[k])}
            if extra:
                raise Unsupported(f"span with {sorted(extra)[0]}")
            if any(name.startswith("background") for name in child.own):
                raise Unsupported("span with its own background")
            if child.own.get("color") in ("transparent", "white"):
                raise Unsupported("transparent text")
            out += text_of(child, inside)
        else:
            raise Unsupported(f"<{child.tag}> inside text")
    return out


def boxes(node):
    """Blocks in flow that hold Ahem text. Red overlays, which must stay hidden, are out of flow."""
    if node.style.get("position") in ("absolute", "fixed") or node.style.get("display") == "none":
        return
    blocks = [c for c in node.children if isinstance(c, Node) and c.tag in ("div", "p", "pre", "section", "main")]
    words = any(isinstance(c, str) and c.strip(" \n\t\r") for c in node.children) or \
        any(isinstance(c, Node) and c.tag in ("span", "br") for c in node.children)
    if words and "ahem" in node.style.get("font-family", ""):
        if blocks:
            raise Unsupported("text beside blocks")
        yield node
    elif words and node.tag in ("div", "pre") and not blocks:
        raise Unsupported("text not in Ahem")
    else:
        for block in blocks:
            yield from boxes(block)


def lines_of(node):
    """A reference's lines, each written out with explicit breaks."""
    space = node.style.get("white-space", "normal")
    text = text_of(node, node)
    if space in ("normal", "nowrap", "pre-line"):
        if space != "pre-line":
            text = text.replace("\n", " ")
        text = re.sub(r"[ \t]*([\n\ue000])[ \t]*", r"\1", re.sub(r"[ \t]+", " ", text)).strip(" ")
    elif space not in ("pre", "pre-wrap"):
        raise Unsupported(f"white-space {space}")
    return [line.rstrip(" ") for line in re.split("[\n\ue000]", text)]


def layout_of(node):
    if node.style.get("color") == "transparent":
        raise Unsupported("transparent text")
    if any(name.startswith("background") and "red" not in value and "blue" not in value and value not in ("none", "transparent", "white")
           for name, value in node.own.items() if name in ("background", "background-color")):
        raise Unsupported("box with its own background")
    for name, value in node.style.items():
        if name in PAINT or name in ("font-family", "font-size", "line-height", "width", "white-space", "overflow-wrap", "border", "tab-size"):
            continue
        if name not in NEUTRAL or value not in NEUTRAL[name]:
            raise Unsupported(name)
    space = node.style.get("white-space", "normal")
    if space not in ("normal", "pre-wrap", "pre-line"):
        raise Unsupported(f"white-space {space}")
    if "width" not in node.own:
        raise Unsupported("no width")
    size = size_of(node)
    width = pixels(node.own["width"], size) / size
    text = text_of(node, node)
    if space == "normal":
        text = text.replace("\n", " ")
    elif "\ue000" in text and space == "pre-wrap":
        pass
    tab = node.style.get("tab-size", "8")
    if not tab.isdigit():
        raise Unsupported("tab-size length")
    return int(tab), width, space == "pre-wrap", node.style.get("overflow-wrap", "normal") == "normal", text.replace("\ue000", "\n")


BLANK = " \u00a0\u1680\u2000\u2001\u2002\u2003\u2004\u2005\u2006\u2007\u2008\u2009\u200a\u202f\u205f\u3000"


def ink(line, mark="X"):
    return "".join(" " if c in BLANK else "" if c in "\u200b\u2060\u00ad\u200d" else mark for c in line)


def shaped(text):
    """Whether Bloodletter reports a character as undrawable whatever the font. See needs_shaping."""
    return any(0x590 <= ord(c) <= 0x109F or 0x1700 <= ord(c) <= 0x1C7F or 0xA800 <= ord(c) <= 0xABFF or ord(c) >= 0x10800 or
               c in "\u202b\u202e\u2067" for c in text)


def overlay(tree):
    """The red copy that a passing test hides, as patterns, when the page has exactly one."""
    found = []

    def visit(node):
        if node.style.get("position") == "absolute" and "ahem" in node.style.get("font-family", ""):
            found.append(node)
        for child in node.children:
            if isinstance(child, Node):
                visit(child)
    visit(tree.root)
    if len(found) != 1 or found[0].style.get("color") != "red":
        raise Unsupported("reference is a shared picture")
    node = found[0]
    if any(node.style.get(edge, "0") not in ("0", "0px", "auto") for edge in ("top", "left", "margin", "padding")):
        raise Unsupported("overlay is offset")
    if node.style.get("white-space", "normal") not in ("normal", "pre"):
        raise Unsupported("overlay is not plain")
    rows = [""]
    for child in node.children:
        if isinstance(child, str):
            text, mark = child, "X"
        elif child.tag == "br":
            rows.append("")
            continue
        elif child.tag == "span":
            mark = "X" if child.style.get("color") == "red" else "?"
            text = text_of(child, child)
            *whole, text = text.split("\ue000")
            for row in whole:
                rows[-1] += ink(row.strip("\n"), mark)
                rows.append("")
        else:
            raise Unsupported("overlay is not plain")
        rows[-1] += ink(text.replace("\n", ""), mark)
    return size_of(node), rows


def ahem_vectors(root, path, source):
    link = re.search(r"<link[^>]*rel=[\"']?match[\"']?[^>]*href=[\"']?([^\"'> ]+)", source)
    if not link:
        raise Unsupported("no reference")
    if "ahem" not in source.lower():
        raise Unsupported("not in Ahem")
    href = link[1]
    reference = root / href.lstrip("/") if href.startswith("/") else path.parent / href
    tree = Tree(source)
    style_of(tree.root, rules_of(tree))
    tests = list(boxes(tree.root))
    pairs = []
    try:
        size, rows = overlay(tree)
        if len(tests) == 1 and size_of(tests[0]) == size:
            pairs = [(tests[0], rows)]
    except Unsupported as reason:
        if str(reason) != "reference is a shared picture" or not reference.exists():
            raise
    if not pairs and reference.exists():
        other = Tree(reference.read_text())
        style_of(other.root, rules_of(other))
        expected = list(boxes(other.root))
        if tests and len(tests) == len(expected):
            for test, node in zip(tests, expected):
                lines = lines_of(node)
                if "width" in node.own and node.style.get("white-space", "normal") not in ("pre", "nowrap"):
                    if max(map(len, lines)) * size_of(node) > pixels(node.own["width"], size_of(node)):
                        raise Unsupported("reference wraps")
                pairs.append((test, [ink(line) for line in lines]))
    if not pairs:
        raise Unsupported("reference has other boxes")
    out = []
    for test, lines in pairs:
        tab, width, preserve, keep, text = layout_of(test)
        out.append({"width": round(width * 100), "pre": preserve, "keep": keep, "text": text, "lines": lines, "tab": tab})
    return out


def break_vectors(tree, source):
    style_of(tree.root, [rule for rule in rules_of(tree)])
    out = []

    def visit(node):
        if (node.attributes.get("id") or "").startswith("breakable") or node.attributes.get("id", "").startswith("test"):
            space = node.style.get("white-space", "normal")
            claim = re.search(r"getElementById\('%s'\)\.offsetHeight\s*([<>])\s*35" % node.attributes["id"], source.split("assert_true", 1)[1])
            if space != "break-spaces" and claim:
                text = text_of(node, node).replace("\ue000", "\n")
                out.append({"width": 5000, "pre": space == "pre-wrap", "keep": True,
                            "text": text if space != "normal" else text.replace("\n", " "),
                            "lines": ["broken" if claim[1] == ">" else "whole"], "tab": 8})
        for child in node.children:
            if isinstance(child, Node):
                visit(child)
    visit(tree.root)
    if not out:
        raise Unsupported("script")
    return out


def edge_vectors(tree):
    found = {}

    def visit(node):
        name = node.attributes.get("class")
        if name in ("test", "ref") and node.tag == "div":
            found.setdefault(name, []).append(node)
        for child in node.children:
            if isinstance(child, Node):
                child.own = child.style = {}
                visit(child)
    tree.root.style = tree.root.own = {}
    visit(tree.root)
    if len(found.get("test", [])) != 1 or len(found.get("ref", [])) != 1:
        raise Unsupported("reference has other boxes")
    text, expected = (text_of(found[name][0], found[name][0]).strip() for name in ("test", "ref"))
    # The page sets three and a bit full-width characters to a line.
    return [{"width": 300, "pre": False, "keep": True, "text": text, "lines": [ink(line) for line in expected.split("\ue000")], "tab": 8}]


def vector(root, path):
    source = re.sub(r"<!--.*?-->", "", path.read_text(errors="strict"), flags=re.S)
    if re.match(r"css3-text-line-break-baspglwj", path.name):
        out = break_vectors(Tree(source), source)
    elif re.match(r"css3-text-line-break-opclns", path.name):
        out = edge_vectors(Tree(source))
    elif "<script" in source:
        raise Unsupported("script")
    else:
        out = ahem_vectors(root, path, source)
    if any(shaped(v["text"]) for v in out):
        raise Unsupported("characters always left to WebKit")
    return out


def quote(text):
    out = ""
    for c in text:
        if c in '"\\$':
            out += {'"': '\\"', "\\": "\\\\", "$": "$$"}[c]
        elif c in "\n\t":
            out += {"\n": "\\n", "\t": "\\t"}[c]
        elif ord(c) < 127:
            out += c
        else:
            out += "\\u{%x}" % ord(c)
    return f'"{out}"'


def main():
    root = pathlib.Path(sys.argv[1])
    head = subprocess.run(["git", "-C", root, "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
    if head != REVISION:
        sys.exit(f"expected web-platform-tests at {REVISION}, found {head}")
    vectors, reasons, total = [], collections.Counter(), 0
    for directory in DIRECTORIES:
        for path in sorted((root / directory).rglob("*.html")):
            name = path.relative_to(root)
            if re.search(r"-(not)?ref\.html$", path.name) or {"reference", "resources", "support"} & set(name.parts):
                continue
            total += 1
            try:
                vectors += [(str(name), v) for v in vector(root, path)]
            except Unsupported as reason:
                reasons[str(reason)] += 1
                if len(sys.argv) > 2 and sys.argv[2] == str(reason):
                    print(name)
    names = len({name for name, _ in vectors})
    print(f"{total} tests: {names} translated into {len(vectors)} vectors, {total - names} unsupported")
    for reason, count in reasons.most_common(25):
        print(f"  {count:5} {reason}")
    if "--write" in sys.argv:
        rows = "".join(
            f'        WebCase {{ name: {quote(name[13:-5])}, width: {v["width"]}, tab: {v["tab"]}, pre: {str(v["pre"]).lower()}, '
            f'keep: {str(v["keep"]).lower()}, text: {quote(v["text"])}, lines: [{", ".join(map(quote, v["lines"]))}] }},\n'
            for name, v in vectors)
        TARGET.write_text(TARGET.read_text().split("    let cases: Vec<WebCase> = [\n")[0] +
                          "    let cases: Vec<WebCase> = [\n" + rows + "    ]\n" + TAIL)


TAIL = """    let failed = Vec.new<str>()
    for case in cases {
        if !case.holds()? && !failed.contains(case.name) { failed.push(case.name.clone()) }
    }
    assert failed == known
}
"""

main()

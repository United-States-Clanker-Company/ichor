"""Translates a PageDocument to the HTML and CSS that Bloodletter's layout is meant to match."""
import base64
import html
import io

CSS = """
@font-face { font-family: Body; src: url(FONTS/Literata-Regular.ttf) }
@font-face { font-family: Body; font-style: italic; src: url(FONTS/Literata-Italic.ttf) }
@font-face { font-family: Body; font-weight: 700; src: url(FONTS/Literata-Bold.ttf) }
@font-face { font-family: Body; font-weight: 700; font-style: italic; src: url(FONTS/Literata-BoldItalic.ttf) }
@font-face { font-family: Mono; src: url(FONTS/JetBrainsMono-Regular.ttf) }
@font-face { font-family: Display; src: url(FONTS/GrenzeGotisch.ttf); font-weight: 400 }
@font-face { font-family: Symbols; src: url(FONTS/IchorSymbols-Regular.ttf) }
* { margin: 0; padding: 0; font-synthesis: none }
html { font-size: 18px; background: #FAF7F2; color: #1C1917; -webkit-text-size-adjust: none }
body { font: 1rem/1.55 Body, Mono, Symbols, Display; font-kerning: normal; font-variant-ligatures: none;
       -webkit-font-smoothing: antialiased; overflow-wrap: break-word; white-space: pre-line }
main { width: WIDTHpx; margin: 0 auto; padding: 32px 0; display: flow-root; position: relative }
.byline { font-size: .88rem; line-height: 1.45; color: #6B625C; margin-bottom: .9rem }
.top { height: .5px; background: #D9D2C7; margin: .9rem 0 1.5rem }
h1, h2, h3, h4, h5, h6 { font-weight: 700; line-height: 1.27; margin: 1.35rem 0 .5rem }
h1 { font-size: 1.7rem; margin-top: 1.7rem } h2 { font-size: 1.4rem; margin-top: 1.7rem } h3 { font-size: 1.18rem }
h1.title { font: 400 2.7rem/1.08 Display; margin: 0 0 .7rem }
h1.plain { font: 700 2rem/1.22 Body, Mono; margin: 0 0 .7rem }
h4 { font-size: 1rem } h5 { font-size: .92rem } h6 { font-size: .86rem; color: #6B625C }
p, ul { margin: .85rem 0 } ul { list-style: none; padding-left: 1.5rem } li { margin: .3rem 0; position: relative } li ul { margin: .3rem 0 }
li p.own, li > p.own { margin: 0 }
.dot { position: absolute; left: -.75rem; top: calc(.775rem + .02rem); width: .3rem; height: .3rem; border-radius: 50%; background: #1C1917 }
.number { position: absolute; right: calc(100% + .45rem); white-space: nowrap }
blockquote { margin: 1rem 0; padding-left: calc(1.2rem - 2px); border-left: 2px solid #8B1E2D }
blockquote > :first-child { margin-top: 0 } blockquote > :last-child { margin-bottom: 0 }
pre { font: .82rem/1.5 Mono, Body, Symbols; margin: 1rem 0; padding: .7rem .9rem; background: #F0EBE1; tab-size: 4;
      white-space: pre-wrap; text-indent: 2ch hanging each-line }
code, sup, sub { line-height: 0 } code { font-family: Mono, Body, Symbols; font-size: .86em; background: #F0EBE1; font-weight: 400; font-style: normal }
sup { font-size: .72em; vertical-align: .4722em } sub { font-size: .72em; vertical-align: -.2222em }
mark { background: #F3E3A6; color: inherit } a { color: #8B1E2D; text-underline-offset: .14em; text-decoration-thickness: .055em; text-decoration-skip-ink: none }
table { font-size: .9rem; line-height: 1.42; margin: 1.1rem 0; border-spacing: 0; box-shadow: inset 0 .5px #D9D2C7 }
td, th { padding: .42em .6em; text-align: left; vertical-align: top; box-shadow: inset 0 -.5px #D9D2C7 } th { box-shadow: inset 0 -.5px #6B625C }
figure { margin: 1.2rem 0 } img { display: block; max-width: 100%; height: auto }
figcaption { font-size: .88rem; line-height: 1.45; color: #6B625C; margin-top: .5rem }
.alt { font-size: .9rem; line-height: 1.45; font-style: italic; color: #6B625C; padding: .9rem; box-shadow: inset 0 0 0 .5px #D9D2C7 }
.rule { height: .5px; width: 33.333%; background: #D9D2C7; margin: 1.7rem auto }
"""
TAGS = [("code", "code"), ("strong", "strong"), ("em", "em"), ("sub", "sub"), ("sup", "sup"),
        ("mark", "mark"), ("strike", "s")]


# A numbered list indents by its last marker when that is wider than the usual indent.
SCRIPT = """
document.fonts.ready.then(() => { for (const list of [...document.querySelectorAll('ul')].reverse()) {
  const marks = list.querySelectorAll(':scope > li > .number')
  if (marks.length) list.style.paddingLeft = Math.max(27, marks[marks.length - 1].getBoundingClientRect().width + 8.1) + 'px'
} })
"""


def picture(number, width, height):
    """The test pattern standing in for picture `number`, as packed RGB."""
    return bytes(value for y in range(height) for x in range(width)
                 for value in (x * 255 // width, y * 255 // height, 60 + number * 40 % 196))


def spans(items):
    out = []
    for span in items or []:
        text = html.escape(span["t"])
        for mark, tag in TAGS:
            if mark in (span.get("m") or []):
                text = f"<{tag}>{text}</{tag}>"
        if span.get("h"):
            text = f'<a href="{html.escape(span["h"])}">{text}</a>'
        out.append(text)
    return "".join(out)


def block(item, sizes, marker=""):
    kind, own = item["kind"], spans(item.get("spans"))
    name = f'data-b="{item["id"]}"'
    inner = "".join(block(child, sizes) for child in item.get("blocks") or [])
    if kind == "heading":
        level = item.get("level") or 1
        return (f"<h{level} {name}>{own}</h{level}>" if own else "") + inner
    if kind == "list":
        children, number = [], item.get("start", 1)
        for child in item.get("blocks") or []:
            if child["kind"] == "item":
                mark = f'<span class="number">{number}.</span>' if item.get("ordered") else '<span class="dot"></span>'
                children.append(block(child, sizes, mark))
                number += 1
            else:
                children.append(block(child, sizes))
        text = f'<p {name} class="own">{own}</p>' if own else ""
        return f'{text}<ul>{"".join(children)}</ul>'
    if kind == "item":
        text = f'<p {name} class="own">{own}</p>' if own else ("" if inner else "<p class='own'>&nbsp;</p>")
        return f"<li>{marker}{text}{inner}</li>"
    if kind == "quote":
        text = f"<p {name}>{own}</p>" if own else ""
        return f"<blockquote>{text}{inner}</blockquote>"
    if kind == "code":
        return f'<pre {name}>{html.escape(item.get("text") or "")}</pre>{inner}'
    if kind == "table":
        rows = []
        for row in item.get("rows") or []:
            cells = []
            for cell in row:
                tag = "th" if cell.get("header") else "td"
                cells.append(f'<{tag} colspan="{cell.get("colspan") or 1}" rowspan="{cell.get("rowspan") or 1}">'
                             f'{spans(cell["spans"]) or "&nbsp;"}</{tag}>')
            rows.append(f'<tr>{"".join(cells)}</tr>')
        return f'<table {name} style="font-size:{sizes[item["id"]]}px">{"".join(rows)}</table>{inner}' if rows else inner
    if kind == "figure":
        image, out = item.get("image"), ""
        if image and image.get("id") is not None:
            from PIL import Image
            file = io.BytesIO()
            size = image["width"], image["height"]
            Image.frombytes("RGB", size, picture(image["id"], *size)).save(file, "PNG")
            data = base64.b64encode(file.getvalue()).decode()
            out = f'<img width="{size[0]}" height="{size[1]}" src="data:image/png;base64,{data}">'
        elif image:
            out = f'<div class="alt">{html.escape(image["alt"]) or "Picture unavailable"}</div>'
        if own:
            out += f"<figcaption>{own}</figcaption>"
        return f"<figure {name}>{out}</figure>{inner}"
    if kind == "rule":
        return f'<div class="rule"></div>{inner}'
    return (f"<p {name}>{own}</p>" if own else "") + inner


def page(document, fonts, sizes, measure=640):
    """The page as HTML. `sizes` holds the text size of each table, which shrinks when columns do not fit."""
    blocks = list(document["blocks"])
    title = f'<h1 class="title" data-b="title">{html.escape(document["title"])}</h1>' if document["title"] else ""
    if any(ord(c) > 0x24F and not 0x2010 <= ord(c) <= 0x2026 for c in document["title"]):
        title = title.replace('class="title"', 'class="plain"')
    if blocks and blocks[0]["kind"] == "heading" and not blocks[0].get("blocks"):
        if "".join(span["t"] for span in blocks[0].get("spans") or []).strip() == document["title"].strip():
            title = title.replace("data-b=\"title\"", f'data-b="{blocks[0]["id"]}"')
            blocks = blocks[1:]
    credit = " · ".join(html.escape(document[key]) for key in ("byline", "site") if document.get(key))
    byline = f'<div class="byline" data-b="byline">{credit}</div>' if credit else ""
    top = '<div class="top"></div>' if title or credit else ""
    style = CSS.replace("FONTS", fonts).replace("WIDTH", str(measure))
    return (f'<!doctype html><meta charset="utf-8"><style>{style}</style><main>{title}{byline}{top}'
            f'{"".join(block(item, sizes) for item in blocks)}</main><script>{SCRIPT}</script>')

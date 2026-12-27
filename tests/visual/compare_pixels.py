"""Compare renderer binaries on a seeded corpus. Usage: compare_pixels.py OLD NEW"""
from pathlib import Path
from random import Random
from subprocess import run
from sys import argv
from tempfile import TemporaryDirectory


def cases():
    yield "", (), 0
    yield "<p>" + "W" * 65529 + "</p>", (), 0
    yield "<p>" * 64 + "depth" + "</p>" * 64, (), 0
    yield "<style>p{padding:4096px;background-color:#FFA600}</style><p>clip</p>", (), 0
    yield "<p>all</p>", ("2", "".join(map(chr, range(32, 127)))), 0
    rng = Random(20261226)
    for i in range(32):
        css = []
        for tag in ("main", "section", "p", "footer"):
            size = i % 16 + 1 if tag == "p" else rng.randint(1, 4)
            css.append(f"{tag}{{padding:{rng.randrange(20)}px;font-size:{size * 8}px;"
                       f"color:#{rng.randrange(1<<24):06x};margin-bottom:{rng.randrange(9)}px;"
                       f"background-color:#{rng.randrange(1<<24):06x}}}")
        text = rng.choice(("A", "ab 12\t Z", "W" * 165, "xy / 3? " * 24))
        html = ("<style>" + "".join(css) + "aside{display:none}</style>"
                f"<main><section><p>{text}</p><aside>hidden</aside><p>next</p></section>"
                "<footer>end</footer></main>")
        yield html, (), 0
        yield html, ("4", rng.choice(("", "edit", "shift lower " * 62, text))), 0
    for bad in ("<p></q>", "<style>p{font-size:1px}</style>", "x" * 65537, "caf\xe9"):
        yield bad, (), 1
    yield "<p>ok</p>", ("1", "invalid index"), 1


def render(binary, number, html, edit, expected):
    with TemporaryDirectory() as tmp:
        folder = Path(tmp).resolve()
        source, output = folder / "in.html", folder / "out.ppm"
        source.write_text(html, encoding="utf-8")
        proc = run([binary, source, output, *edit], cwd=folder, capture_output=True, timeout=10)
        if proc.returncode != expected or output.exists() != (expected == 0):
            raise SystemExit(f"case {number}: {binary} exit {proc.returncode}, {proc.stderr!r}")
        if expected:
            # Normalize only the old CLI name. The full diagnostic must still match.
            if proc.stderr.startswith(b"flint: "):
                return b"ichor: " + proc.stderr[len(b"flint: "):]
            return proc.stderr
        data = output.read_bytes()
        header = b"P6\n960 600\n255\n"
        if not data.startswith(header) or len(data) != len(header) + 960 * 600 * 3:
            raise SystemExit(f"case {number}: malformed frame from {binary}")
        return data


if __name__ == "__main__":
    if len(argv) != 3:
        raise SystemExit(__doc__)
    old, new = (Path(name).resolve(strict=True) for name in argv[1:])
    for number, (html, edit, expected) in enumerate(cases(), 1):
        if render(old, number, html, edit, expected) != render(new, number, html, edit, expected):
            raise SystemExit(f"case {number}: {'diagnostic' if expected else 'pixel'} mismatch")
    print(f"{number} cases matched")

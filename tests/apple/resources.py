"""Canonical Ichor resources, bundled copies and offline website checks."""
import hashlib
from html.parser import HTMLParser
import json
import os
from pathlib import Path
import re
import struct
import subprocess
from urllib.parse import unquote, urlsplit


ART = Path("assets/artwork/Etching")
FONTS = Path("assets/fonts")
ICON = Path("assets/icons/Ichor.icon")
IMAGE = ICON / "Assets/Ichor.png"
SITE = Path("site")
SAMPLES = ("field", "orbit", "solar")
TYPEFACES = {"GrenzeGotisch", "JetBrainsMono-Regular", "IchorSymbols-Regular", "Literata-Regular",
             "Literata-Italic", "Literata-Bold", "Literata-BoldItalic"}
LICENSES = {"OFL.txt", "Literata-OFL.txt", "JetBrainsMono-OFL.txt", "IchorSymbols-OFL.txt"}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def check_copy(original, copy):
    require(not copy.is_symlink() and copy.read_bytes() == original.read_bytes(),
            f"{copy} is not a packaged copy of {original}")


def png_size(path):
    # iOS-optimized PNGs can have a CgBI chunk before IHDR.
    with path.open("rb") as source:
        data = source.read(128)
    header = data.find(b"IHDR")
    require(data.startswith(b"\x89PNG\r\n\x1a\n") and header >= 12, f"Invalid PNG header in {path}")
    return struct.unpack_from(">II", data, header + 4)


def check_canonical():
    require({p.stem for p in FONTS.glob("*.ttf")} == TYPEFACES, "Shared typeface set has changed")
    for license_file in LICENSES:
        require("OPEN FONT LICENSE" in (FONTS / license_file).read_text().upper(), f"Missing {license_file}")
    for path in FONTS.glob("*.ttf"):
        data = path.read_bytes()
        count = struct.unpack_from(">H", data, 4)[0]
        tables = {data[p:p+4] for p in range(12, 12 + 16 * count, 16)}
        require({b"cmap", b"head", b"glyf", b"name"} <= tables, f"Incomplete TrueType font {path}")
    for sample in SAMPLES:
        require((Path("examples") / (sample + ".html")).stat().st_size, f"Missing {sample} example")
        png_size(ART / (sample + ".png"))
    png_size(ART / "Mark.png")
    for name, signature in (("Pass.jpg", b"\xff\xd8"), ("Pass.mp4", b"ftyp")):
        with (ART / name).open("rb") as source:
            require(signature in source.read(12), f"Invalid {name}")
    layers = json.loads((ICON / "icon.json").read_text())["groups"]
    require(any(layer.get("image-name") == IMAGE.name for group in layers for layer in group["layers"]),
            "The iOS app icon no longer uses the Mac and website icon source")
    w, h = png_size(IMAGE)
    require(w == h and w >= 1024, f"{IMAGE} needs a square, high-resolution source")

    # Compare bytes, not filenames. For example, the CLI's field.png and
    # Reader's illustration are different images and both are intentional.
    canonical = [*FONTS.glob("*.ttf"), *ART.glob("*.*"), IMAGE]
    hashes = {hashlib.sha256(p.read_bytes()).digest(): p for p in canonical}
    require(len(hashes) == len(canonical), "Duplicate canonical artwork or font")
    for folder in ("apps", "apple", "site", "examples", "assets"):
        for root, dirs, files in os.walk(folder):
            dirs[:] = [name for name in dirs if not name.startswith(".")]
            for file in files:
                path = Path(root) / file
                if path.suffix.lower() in {".ttf", ".jpg", ".png", ".mp4"} and path not in canonical:
                    other = hashes.get(hashlib.sha256(path.read_bytes()).digest())
                    require(not other, f"{path} duplicates {other}")


def check_resources(destination):
    preview = destination / "Pass-preview.jpg"
    dimensions = subprocess.check_output(["sips", "-g", "pixelWidth", "-g", "pixelHeight", preview], text=True)
    require("pixelWidth: 512" in dimensions and "pixelHeight: 384" in dimensions,
            f"Missing or invalid first-frame artwork in {destination}")
    for folder, subdir, pattern in ((ART, "", "*"), (FONTS, "Fonts", "*"), (Path("examples"), "Examples", "*.html")):
        for path in folder.glob(pattern):
            if path.is_file() and not path.name.startswith("."):
                check_copy(path, destination / subdir / path.name)


class References(HTMLParser):
    def __init__(self):
        super().__init__()
        self.targets = set()
        self.downloads = set()

    def handle_starttag(self, tag, attrs):
        attributes = dict(attrs)
        for key in ("href", "src", "poster"):
            if key in attributes:
                self.targets.add(attributes[key])
        if tag == "a" and "download" in attributes:
            self.downloads.add((attributes.get("href"), attributes["download"]))


def checksum(path):
    match = re.fullmatch(r"([a-f0-9]{64})  (Ichor-[0-9]+\.[0-9]+\.[0-9]+-macos-arm64\.dmg)\n", path.read_text())
    require(match, f"Bad Mac download name or checksum in {path}")
    return match.groups()


def check_site(staged=None, published=False):
    released = checksum(SITE / "download.sha256")
    digest, name = released
    if staged is not None:
        checksums = list(staged.glob("*.dmg.sha256"))
        require(len(checksums) == 1, f"Expected one disk image checksum in {staged}")
        digest, name = checksum(checksums[0])
        require(checksums[0].name == name + ".sha256", "Checksum filename does not match its disk image")
        require(list(staged.glob("*.dmg")) == [staged / name], f"Expected only {name} in {staged}")
        require(not published or (digest, name) == released, "Published download name or digest changed")
    template = (SITE / "index.html").read_bytes()
    require(b"@MAC_DMG@" in template, "Missing Mac download placeholder")
    rendered = template.replace(b"@MAC_DMG@", name.encode())
    if staged is not None:
        index = staged / "index.html"
        require(not index.is_symlink() and index.read_bytes() == rendered, f"Wrong download or page in {index}")
    html = rendered.decode()
    script = (SITE / "pass.js").read_text()
    links = References()
    links.feed(html)
    links.targets.update(re.findall(r"""url\(\s*['"]?([^'")\s]+)""", html))
    links.targets.update(re.findall(r"""\.src\s*=\s*['"]([^'"]+)""", script))
    local = set()
    for target in links.targets:
        parsed = urlsplit(target)
        if not parsed.scheme and not parsed.netloc and parsed.path:
            local.add(unquote(parsed.path))
    require(links.downloads == {(name, name)}, f"Expected the Mac download link to save {name}")
    files = [ART / "Pass.jpg", ART / "Pass.mp4", FONTS / "GrenzeGotisch.ttf", FONTS / "OFL.txt"]
    expected = {path.name for path in files} | {"icon.png", name, "pass.js"}
    require(local == expected - {"OFL.txt"}, f"Unexpected or missing website references: {local ^ (expected - {'OFL.txt'})}")
    distribution = Path("tools/build-site.sh").read_text()
    for source in [*files, IMAGE, Path(".build/Ichor.app")]:
        require(str(source) in distribution, f"tools/build-site.sh no longer references {source}")
    config = json.loads(Path("vercel.json").read_text())
    require(config["outputDirectory"] == ".build/site" and config["buildCommand"] == "tools/build-site.sh --web" and
            config["ignoreCommand"] == "tools/build-site.sh --unchanged", "Website build settings disagree")
    print("PASS canonical fonts, licenses, artwork, icon and local website references")
    if staged is None:
        print("INFO website source only. Supply --site DIR to check a built disk image and staged assets.")
        return
    for path in [*files, SITE / "pass.js"]:
        check_copy(path, staged / path.name)
    require(png_size(staged / "icon.png") == (256, 256), "Website icon should be 256 x 256")
    image = staged / name
    observed = hashlib.sha256()
    with image.open("rb") as source:
        for chunk in iter(lambda: source.read(1 << 20), b""):
            observed.update(chunk)
        source.seek(-512, os.SEEK_END)
        require(source.read(4) == b"koly", f"Missing UDIF disk image trailer in {image}")
    require(observed.hexdigest() == digest, f"{image} differs from its checksum")
    print(f"PASS {staged} staged assets and {name} SHA-256 {digest}")

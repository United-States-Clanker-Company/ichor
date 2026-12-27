"""Seeded fuzzing of BloodletterReader's frames, documents, settings and fonts.

usage: python3 fuzz.py READER [SEED [CASES]]

Every case must end in replies or a clean refusal, within its deadline and memory cap. A trap, a
signal, a hang or an oversized process fails the run and prints the seed that repeats it.
"""
import json
import pathlib
import random
import resource
import struct
import subprocess
import sys

import client

HERE = pathlib.Path(__file__).resolve().parent
MEMORY = 512 << 20
SECONDS = 10


def mutate(random_, data):
    """Bit flips, truncation, splices, repeated runs and boundary integers."""
    data = bytearray(data)
    for _ in range(random_.choice([1, 1, 2, 4, 16])):
        if not data:
            break
        at = random_.randrange(len(data))
        action = random_.randrange(7)
        if action == 0:
            data[at] ^= 1 << random_.randrange(8)
        elif action == 1:
            del data[at:]
        elif action == 2:
            del data[at:at + random_.randrange(1, 64)]
        elif action == 3:
            data[at:at] = data[at:at + random_.randrange(1, 64)] * random_.randrange(1, 8)
        elif action == 4:
            size = random_.choice([1, 2, 4])
            value = random_.choice([0, 1, 0x7F, 0x80, 0xFF, 0x7FFF, 0x8000, 0xFFFF, 0x7FFFFFFF, 0xFFFFFFFF])
            data[at:at + size] = (value & (1 << size * 8) - 1).to_bytes(size, "big")
        elif action == 5:
            data[at] = random_.randrange(256)
        else:
            other = random_.randrange(len(data))
            data[at:at + 32] = data[other:other + 32]
    return bytes(data)


def mutate_font(random_, data):
    """Damages one table at a time, so that a case gets past the font's directory."""
    count = struct.unpack(">H", data[4:6])[0]
    record = 12 + 16 * random_.randrange(count)
    at, size = struct.unpack(">II", data[record + 8:record + 16])
    if random_.random() < .1:
        return mutate(random_, data[:12 + count * 16]) + data[12 + count * 16:]
    window = random_.randrange(at, at + max(1, size - 256)) if random_.random() < .6 else at
    piece = mutate(random_, data[window:window + 256])[:256].ljust(256, b"\0")
    return data[:window] + piece[:len(data) - window] + data[window + 256:]


def garble(random_, value, depth=0):
    """A structurally valid document with surprising values."""
    if isinstance(value, dict):
        out = {key: garble(random_, child, depth + 1) for key, child in value.items() if random_.random() > .0005}
        if random_.random() < .003:
            out[random_.choice(["kind", "colspan", "rowspan", "start", "level", "t", "extra"])] = random_.choice(
                [0, 1, 64, 1000, 10**6, -1, 2**63, 1e300, "table", "list", None, [], {}])
        return out
    if isinstance(value, list):
        out = [garble(random_, child, depth + 1) for child in value]
        if out and random_.random() < .05:
            out += [random_.choice(out)] * random_.randrange(1, 70)
        return out
    if isinstance(value, str) and random_.random() < .05:
        return random_.choice(["", " ", "\n" * 20, "\t", "W" * 3000, "a-" * 500, "\u0301" * 50, "e\u0301" * 40, "\u200b" * 30,
                               "漢字" * 40, "🙂" * 20, "\ufeff", "\u202e abc", value * 30])
    if isinstance(value, int) and not isinstance(value, bool) and random_.random() < .05:
        return random_.choice([0, 1, 2, 63, 64, 65, 999, 1000, 100000, 10**6])
    return value


def case(random_, documents, fonts):
    frames = []
    target = random_.choice(["font", "json", "garble", "garble", "frame", "settings", "picture"])
    for role, data in enumerate(fonts):
        if target == "font" and random_.random() < .5:
            data = mutate_font(random_, data)
        frames.append(client.frame("F", bytes([role]) + data))
    document = random_.choice(documents)
    text = json.dumps(garble(random_, document) if target in ("garble", "font") else document, ensure_ascii=False).encode()
    if target == "json":
        text = mutate(random_, text)
    size = random_.choice([1, 2, 7, 64])
    pixels = b"\x40" * (size * size * 3 + (random_.choice([-1, 1]) if target == "picture" else 0))
    declared = random_.choice([size, 0, 2**32 - 1, 16385]) if target == "picture" else size
    frames.append(client.frame("I", struct.pack(">III", random_.choice([1, 2, 3, 7]), size, declared) + pixels))
    frames.append(client.frame("D", text))
    for _ in range(random_.randrange(1, 4)):
        settings = {"width": random_.choice([100, 200, 320, 704, 1400, 4096]), "scale": random_.choice([.5, 1, 1.5, 2, 4]),
                    "size": random_.choice([8, 12, 18, 40, 64]), "margin": random_.choice([0, 16, 32])}
        if target == "settings":
            settings[random_.choice(list(settings) + ["leading", "colors", "measure"])] = random_.choice(
                [-1, 0, 1e9, 1e-9, None, "1", {"paper": "#12345"}, {"ink": "#abcdef"}])
        frames.append(client.frame("L", json.dumps(settings).encode()))
        for kind in "BGB":
            top = random_.choice([0, 0, 0, 0, 30, 60, 100, 400, 2**31, 2**32 - 1])
            frames.append(client.frame(kind, struct.pack(">II", top, random_.choice([1, 50, 50, 90, 200, 600, 0, 2**32 - 1]))))
    frames.append(client.frame("X", random_.choice([b"{}", b"{}", b'{"page_width":300,"margin":20}', b'{"size":64}'])))
    if target == "frame":
        index = random_.randrange(len(frames))
        frames[index] = mutate(random_, frames[index]) if random_.random() < .5 else (
            struct.pack(">IB", random_.choice([0, 1, 8, 2**31, 2**32 - 1]), random_.randrange(256)) + frames[index][5:])
    return target, b"".join(frames)


def judge(process, output):
    """Why this run is unacceptable, or None. Also counts replies by kind."""
    kinds, at = {}, 0
    if process.returncode not in (0, 1):
        return f"exit status {process.returncode}", kinds
    while at < len(output):
        if at + 5 > len(output):
            return "truncated reply", kinds
        size, kind = struct.unpack(">IB", output[at:at + 5])
        at += 5 + size
        if at > len(output) or chr(kind) not in "KMPTXE":
            return "malformed reply", kinds
        kinds[chr(kind)] = kinds.get(chr(kind), 0) + 1
    return None, kinds


def main():
    reader = str(pathlib.Path(sys.argv[1]).resolve())
    seed = int(sys.argv[2]) if len(sys.argv) > 2 else 1
    count = int(sys.argv[3]) if len(sys.argv) > 3 else 300
    documents = [json.loads(path.read_text()) for path in sorted((HERE / "corpus").glob("*.json"))
                 if path.stat().st_size < 6000]
    fonts = [(client.FONTS / f"{name}.ttf").read_bytes() for name in client.ROLES]
    totals, targets, peak = {}, {}, 0
    for number in range(seed, seed + count):
        target, data = case(random.Random(number), documents, fonts)
        before = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss
        try:
            run = subprocess.run([reader], input=data, capture_output=True, timeout=SECONDS, env={})
            fault, kinds = judge(run, run.stdout)
        except subprocess.TimeoutExpired:
            run, fault, kinds = None, f"no answer in {SECONDS} seconds", {}
        peak = max(peak, resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss)
        if peak > MEMORY and before <= MEMORY:
            fault = fault or f"used {peak >> 20} MiB"
        if fault:
            sys.exit(f"seed {number} ({target}): {fault} {run.stderr[:300] if run else ''}")
        targets[target] = targets.get(target, 0) + 1
        for kind, seen in kinds.items():
            totals[kind] = totals.get(kind, 0) + seen
    print(f"{count} cases from seed {seed} held: targets {targets}, replies {totals}, peak {peak >> 20} MiB")


if __name__ == "__main__":
    main()

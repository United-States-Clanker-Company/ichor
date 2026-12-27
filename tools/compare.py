"""Alternating release builds. Run python3 tools/compare.py benchmarks/baselines/Flint-0.1.0.zip."""
import json
import os
from pathlib import Path
import shutil
import statistics
import subprocess
import sys
import tempfile
import time
import zipfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
BLOOD = shutil.which("blood") or str(Path.home() / ".blood/bin/blood")
EDITS = 6000
PAIRS = 7
TEXT = ("The doors closed. A single red light slipped past the water tower and vanished "
        "into the pines. Somewhere down the line, a switch clicked back into place.")


def copy_workspace(destination):
    for path, dirs, files in os.walk(ROOT):
        dirs[:] = [d for d in dirs if not d.startswith(".")]
        for name in files:
            if name.endswith(".blood") or name == "package.lock":
                source = Path(path) / name
                target = destination / source.relative_to(ROOT)
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(source, target)


def build(path, original):
    def compile_entry(entry, output):
        cmd = [BLOOD, "build", entry, "--opt", "3", "--symbols", "-o", output]
        subprocess.run(cmd, cwd=path, check=True, stdout=sys.stderr)

    compile_entry("flint.main" if original else "headless.main", "ichor")
    if original:
        shutil.copyfile(HERE / "baseline.blood.in", path / "baseline.blood")
    package = path if original else path / "benchmarks"
    shutil.copyfile(HERE / "driver.blood.in", package / "driver.blood")
    compile_entry("benchmarks.main", "timed")


def run(folder, args, log):
    # wait4 reports the child alone. Unlike RUSAGE_CHILDREN it excludes the compiler.
    with log.open("w") as f:
        action = [(os.POSIX_SPAWN_DUP2, f.fileno(), 2)]
        argv = [str(folder / args[0]), *map(str, args[1:])]
        start = time.perf_counter_ns()
        pid = os.posix_spawn(argv[0], argv, os.environ, file_actions=action)
        _, status, usage = os.wait4(pid, 0)
        elapsed = time.perf_counter_ns() - start
    if status:
        raise RuntimeError(log.read_text())
    rss = usage.ru_maxrss * (1 if sys.platform == "darwin" else 1024)
    return elapsed, rss, (usage.ru_utime + usage.ru_stime) * 1e6


def trial(folder, work):
    log = work / "stderr"
    result, signatures = {}, []
    for name in ("reflow", "letter"):
        _, rss, _ = run(folder, ["timed", name, EDITS], log)
        dt, heap, sample, first, second, final = map(int, log.read_text().split())
        if first == second or second != final or dt <= 0:
            raise RuntimeError(f"invalid {name} result")
        signatures.append([sample, first, second, final])
        result[name + "_ns"] = dt / EDITS
        result[name + "_new_bytes"] = heap / EDITS
        result[name + "_rss"] = rss
    target = work / "output.ppm"
    # A freshly created empty destination forces the writer to deliver every byte.
    target.write_bytes(b"")
    args = ["ichor", ROOT / "examples/field.html", target, 12, TEXT]
    dt, rss, cpu = run(folder, args, log)
    result.update(cli_ms=dt / 1e6, cli_rss=rss, cli_cpu_us=cpu)
    data = target.read_bytes()
    if not data.startswith(b"P6\n960 600\n255\n") or len(data) != 1728015:
        raise RuntimeError("bad PPM")
    return result, (signatures, data)


def compare(work, archive):
    old, new = work / "old", work / "new"
    old.mkdir()
    new.mkdir()
    with zipfile.ZipFile(archive) as z:
        for name in z.namelist():
            if name.startswith("Flint/") and name.endswith(".blood"):
                (old / Path(name).name).write_bytes(z.read(name))
    copy_workspace(new)
    build(old, True)
    build(new, False)
    raw = {"old": [], "new": []}
    golden = None
    for pair in range(PAIRS + 1):
        for folder in (old, new):
            values, check = trial(folder, work)
            if golden is None:
                golden = check
            if check != golden:
                raise RuntimeError(f"checksum or PPM mismatch in pair {pair}")
            if pair:
                raw[folder.name].append(values)
    summary = {}
    for key in raw["old"][0]:
        def stats(side):
            rows = [trial[key] for trial in raw[side]]
            return [min(rows), statistics.median(rows), max(rows)]
        a, b = stats("old"), stats("new")
        summary[key] = {"old": a, "new": b, "median_ratio": a[1] / b[1] if b[1] else None}
    return dict(edits=EDITS, pairs=PAIRS, order="min median max", errors=0,
                checksums=golden[0], summary=summary, trials=raw)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit(__doc__)
    with tempfile.TemporaryDirectory() as tmp:
        print(json.dumps(compare(Path(tmp), sys.argv[1]), indent=2))

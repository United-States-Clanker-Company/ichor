"""Compare release builds. Use --check to enforce the retained-edit budgets."""
import argparse
import hashlib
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
BASELINE = ROOT / "benchmarks/baselines/Flint-0.1.0.zip"
BASELINE_SHA256 = "d89910c8074f8740c8ddfc31749c57668485b550da48ff857ee7d251fc80b974"
EDITS = 6000
PAIRS = 7
MIN_RATIO = 100
GATED = ("letter_ns", "letter_new_bytes", "reflow_new_bytes")
LABELS = {
    "letter_ns": "Letter ns/edit",
    "letter_new_bytes": "Letter heap B/edit",
    "reflow_new_bytes": "Reflow heap B/edit",
    "reflow_ns": "Reflow ns/edit",
    "letter_rss": "Letter peak RSS B",
    "reflow_rss": "Reflow peak RSS B",
    "cli_ms": "CLI wall ms",
    "cli_cpu_us": "CLI CPU µs",
    "cli_rss": "CLI peak RSS B",
}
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
        raise RuntimeError(f"{folder.name} {args[0]} exited {os.waitstatus_to_exitcode(status)}: {log.read_text()}")
    rss = usage.ru_maxrss * (1 if sys.platform == "darwin" else 1024)
    return elapsed, rss, (usage.ru_utime + usage.ru_stime) * 1e6


def trial(folder, work):
    log = work / "stderr"
    result, signatures = {}, []
    for name in ("reflow", "letter"):
        _, rss, _ = run(folder, ["timed", name, EDITS], log)
        dt, heap, sample, first, second, final = map(int, log.read_text().split())
        if first == second or final != (first if EDITS % 2 else second) or dt <= 0 or heap <= 0:
            raise RuntimeError(f"invalid {folder.name} {name} result: {log.read_text().strip()}")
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


def compare(work, archive, *, check=False):
    digest = hashlib.sha256(archive.read_bytes()).hexdigest()
    if check:
        if digest != BASELINE_SHA256:
            raise RuntimeError("--check requires the original Flint 0.1.0 archive")
        reference = json.loads((ROOT / "benchmarks/results.json").read_text())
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
    compiler = subprocess.check_output([BLOOD, "--version"], text=True).strip()
    load = os.getloadavg()
    raw = {"old": [], "new": []}
    golden = None
    for pair in range(PAIRS + 1):
        for folder in (old, new):
            values, output = trial(folder, work)
            if golden is None:
                golden = output
                if check and (EDITS != reference.get("edits") or golden[0] != reference.get("checksums")):
                    raise RuntimeError("workload or sampled pixels differ from the recorded benchmark")
            if output != golden:
                raise RuntimeError(f"checksum or PPM mismatch for {folder.name} in pair {pair}")
            if pair:
                raw[folder.name].append(values)
    return dict(edits=EDITS, pairs=PAIRS, order="min median max", errors=0,
                baseline_sha256=digest, compiler=compiler, logical_cpus=os.cpu_count(), load_average=load,
                checksums=golden[0], summary=summarize(raw), trials=raw)


def summarize(raw):
    summary = {}
    for key in raw["old"][0]:
        def stats(side):
            rows = [trial[key] for trial in raw[side]]
            return [min(rows), statistics.median(rows), max(rows)]
        a, b = stats("old"), stats("new")
        summary[key] = {"old": a, "new": b, "median_ratio": a[1] / b[1] if b[1] else None}
    return summary


def check_budgets(result):
    summary = result["summary"]
    failed = [key for key in GATED if summary[key]["new"][1] * MIN_RATIO > summary[key]["old"][1]]
    result["minimum_ratios"] = dict.fromkeys(GATED, MIN_RATIO)
    result["failures"] = failed

    def describe(values):
        low, median, high = values
        fmt = ",.0f" if all(float(v).is_integer() for v in values) else ",.3f"
        return f"{median:{fmt}} [{low:{fmt}}–{high:{fmt}}]"

    print(f"Flint → Ichor, {result['pairs']} pairs of {result['edits']} edits, median [min–max]", file=sys.stderr)
    for key, label in LABELS.items():
        row = summary[key]
        verdict = "INFO"
        if key in GATED:
            status = "FAIL" if key in failed else "PASS"
            verdict = f"{status} {row['median_ratio']:.3f}× (minimum {MIN_RATIO}×)"
        print(f"{label:19} {describe(row['old'])} → {describe(row['new'])}  {verdict}", file=sys.stderr)
    return not failed


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path, nargs="?", default=BASELINE,
                        help="trusted baseline archive (default: bundled Flint 0.1.0)")
    parser.add_argument("--check", action="store_true", help=f"fail if a retained-edit improvement falls below {MIN_RATIO}×")
    args = parser.parse_args(argv)
    try:
        with tempfile.TemporaryDirectory() as tmp:
            result = compare(Path(tmp), args.archive, check=args.check)
    except (OSError, RuntimeError, ValueError, subprocess.CalledProcessError, zipfile.BadZipFile) as error:
        print(f"Invalid benchmark: {error}", file=sys.stderr)
        print(json.dumps(dict(errors=1, error=str(error))))
        return 2
    passed = not args.check or check_budgets(result)
    print(json.dumps(result, indent=2))
    return 0 if passed else 1


if __name__ == "__main__":
    sys.exit(main())

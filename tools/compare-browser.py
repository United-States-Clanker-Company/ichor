"""Measure whole-browser speed, memory and energy against a baseline revision. Run from the repo root.

python3 tools/compare-browser.py BASELINE [--baseline-app OLD.app] [--trials N] [--only NAME] > report.jsonl
Trials alternate builds. Memory and energy include Ichor and the renderer
processes in its coalition. Older baselines may also have WebKit processes."""
import argparse
import ctypes
import json
import os
import plistlib
import re
import shutil
import sqlite3
import subprocess
import sys
import time
import uuid
from concurrent.futures import ThreadPoolExecutor
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from statistics import median
from tempfile import TemporaryDirectory
from threading import Thread

ROOT = Path(__file__).resolve().parents[1]
MAIN = Path("apps/macos")
ARTICLES = "".join(f"<article><h3>Story {n}</h3><p>This is a paragraph on an interactive test page about the city and its people.</p></article>" for n in range(800))
CLICK = "<button onclick=\"document.querySelector('output').textContent=1\">Next</button><output>0</output>"
STYLE = "<style>main{display:grid;grid-template-columns:repeat(3,1fr);gap:16px}article{padding:12px;background:#efe}</style>"


class Site(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def do_GET(self):
        kind, _, number = self.path[1:].partition("/")
        if kind == "n":
            time.sleep(.040)
            body = f"<title>Page {number}</title>{STYLE}{CLICK}<main>{ARTICLES}</main>"
        else:
            # A small document tab.
            body = f"<title>Tab {number}</title>{CLICK}{'<p>Notes for this tab. </p>' * 200}"
        body = body.encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def build(folder, revision, package):
    folder.mkdir()
    bundle = folder / "Trial.app"
    shutil.copytree(package, bundle, symlinks=True)
    plist = bundle / "Contents/Info.plist"
    info = plistlib.loads(plist.read_bytes())
    info["CFBundleIdentifier"] = "org.ichor.trial." + folder.name
    info.pop("CFBundleURLTypes", None)
    plist.write_bytes(plistlib.dumps(info))
    sources = []
    compiler = ["tools/swift-mac.sh"]
    env = {k: v for k, v in os.environ.items() if not k.endswith("_API_KEY")}
    if revision:
        names = subprocess.check_output(["git", "ls-tree", "-r", "--name-only", revision, str(MAIN)], text=True).split("\n")
        if not any(names):
            # Revisions before the shared package compiled the whole application as one module.
            legacy = "apps/desktop/macOS"
            names = subprocess.check_output(["git", "ls-tree", "-r", "--name-only", revision, legacy], text=True).splitlines()
            compiler = ["xcrun", "swiftc", "-parse-as-library", "-swift-version", "6", "-target", os.uname().machine + "-apple-macosx14.0"]
        else:
            subprocess.run(["git", "archive", "-o", folder / "shared.tar", revision, "apple"], check=True)
            subprocess.run(["tar", "-xf", folder / "shared.tar", "-C", folder], check=True)
            env["ICHOR_SWIFT_PACKAGE"] = str(folder / "apple")
        files = {n: subprocess.check_output(["git", "show", f"{revision}:{n}"], text=True) for n in names if n.endswith(".swift")}

    else:
        files = {str(p): p.read_text() for p in MAIN.rglob("*.swift")}
    if not files:
        raise RuntimeError(f"No browser sources at {revision!r}")
    extra = Path("tools/BrowserTrialExtra.swift").read_text()
    for index, (name, code) in enumerate(files.items()):
        if name.endswith("/Ichor.swift"):
            if code.count("app.run()") == 1:
                hook = "Trial.start(delegate.browser)"
                code = code.replace("app.run()", f"AppDelegate.onDidFinishLaunching = {{ delegate in {hook} }}\n        app.run()")
            elif code.count(".onOpenURL {") == 1:
                hook = "Trial.start(browser)"
                code = code.replace(".onOpenURL {", f".task {{ {hook} }}\n                .onOpenURL {{")
            else:
                raise RuntimeError("Cannot attach the trial to Ichor's window")
        if name.endswith("/Palette.swift"):
            code = code.replace("struct Palette: View {", "struct Palette: View {\n    @MainActor static var searches = 0", 1)
            code = code.replace("    private func row(_ entry: Entry, selected: Bool) -> some View {\n", "    private func row(_ entry: Entry, selected: Bool) -> some View {\n        let _ = (Palette.searches += 1)\n        return ", 1)
        path = folder / f"{index}-{Path(name).name}"
        path.write_text(code)
        sources.append(path)
    (folder / "Extra.swift").write_text(extra)
    subprocess.run([*compiler, "-O", "-wmo", "-num-threads", "4",
                    *sources, folder / "Extra.swift", "tests/ui/Focus.swift", "tools/BrowserTrial.swift", "-o", bundle / "Contents/MacOS/Ichor"], check=True, env=env)
    subprocess.run(["codesign", "-f", "-s", "-", bundle], check=True, capture_output=True)


def coalition(pid):
    text = subprocess.run(["launchctl", "print", f"pid/{pid}"], capture_output=True, text=True).stdout
    found = re.search(r"resource coalition = \{\s+ID = (\d+)", text)
    return found[1] if found else None


def members(pid):
    group = coalition(pid)
    if not group:
        raise RuntimeError("Missing app process group")
    pids = [pid]
    for line in subprocess.check_output(["ps", "-A", "-o", "pid=,comm="], text=True).splitlines():
        other, command = line.split(None, 1)
        if ("/com.apple.WebKit." in command or "Bloodletter" in command) and int(other) != pid and coalition(other) == group:
            pids.append(int(other))
    return pids


class Usage(ctypes.Structure):
    """rusage_info_v6 from <sys/resource.h>."""
    _fields_ = [("uuid", ctypes.c_uint8 * 16)] + [(n, ctypes.c_uint64) for n in (
        "user_time system_time pkg_idle_wkups interrupt_wkups pageins wired resident footprint start_abs exit_abs child_user child_system child_pkg child_int child_pageins "
        "child_elapsed disk_read disk_written cpu_default cpu_maintenance cpu_background cpu_utility cpu_legacy cpu_user_initiated cpu_user_interactive billed_system serviced_system "
        "logical_writes lifetime_max_footprint instructions cycles billed_energy serviced_energy interval_max_footprint runnable_time flags user_ptime system_ptime pinstructions pcycles "
        "energy_nj penergy_nj secure_time secure_ptime neural neural_max").split()] + [("reserved", ctypes.c_uint64 * 9)]


LIBC = ctypes.CDLL("/usr/lib/libSystem.B.dylib")


def usage(pids):
    total = {"footprint": 0, "cpu": 0, "energy": 0, "processes": 0, "missing": 0}
    for pid in pids:
        data = Usage()
        if LIBC.proc_pid_rusage(pid, 6, ctypes.byref(data)):
            total["missing"] += 1
            continue
        total["processes"] += 1
        total["footprint"] += data.footprint
        # Mach absolute time is 125/3 ns a tick on Apple silicon.
        total["cpu"] += (data.user_time + data.system_time) * 125 / 3
        total["energy"] += data.energy_nj
    return total


def idle():
    """Percent of CPU time unused over one second. The load average lags too far behind to decide with."""
    text = subprocess.check_output(["top", "-l", "2", "-n", "0", "-s", "1"], text=True)
    return float(re.findall(r"([\d.]+)% idle", text)[-1])


def trial(server, folder, phases, home=None):
    home = home or folder / f"home-{uuid.uuid4().hex[:6]}"
    output = folder / "output"
    output.write_text("")
    (folder / "ack").unlink(missing_ok=True)
    subprocess.run(["open", "-n", "-g", "--stdout", output, "--stderr", folder / "stderr", "--env", f"ICHOR_TRIAL={folder}", "--env", f"ICHOR_ORIGIN=http://127.0.0.1:{server.server_port}",
                    "--env", f"ICHOR_PHASES={','.join(phases)}", "--env", f"ICHOR_HOME={home}", folder / "Trial.app", "--args", "-ApplePersistenceIgnoreState", "YES"], check=True,
                   env={k: v for k, v in os.environ.items() if not k.endswith("_API_KEY")})
    values, seen, pid, last = {}, 0, None, None
    deadline = time.monotonic() + 160
    while True:
        lines = output.read_text().split("\n")[:-1]
        for line in lines[seen:]:
            item = json.loads(line)
            name, value = item["name"], item["value"]
            if name == "error":
                raise RuntimeError(f"{folder.name}: {value}")
            if name == "pid":
                pid = value
            elif name == "sample":
                # A helper can exit between being listed and being read. Any other gap is an error.
                for attempt in range(4):
                    now = usage(members(pid)) | {"at": time.monotonic()}
                    if not now["missing"]:
                        break
                    time.sleep(.2)
                else:
                    raise RuntimeError("A helper could not be measured")
                values.setdefault(value + "_MiB", []).append(now["footprint"] / 2**20)
                values.setdefault(value + "_processes", []).append(now["processes"])
                if last and value.endswith("_idle"):
                    seconds = now["at"] - last["at"]
                    values.setdefault(value + "_cpu_percent", []).append((now["cpu"] - last["cpu"]) / 1e9 / seconds * 100)
                    values.setdefault(value + "_milliwatts", []).append((now["energy"] - last["energy"]) / 1e6 / seconds)
                last = now
                (folder / "ack").write_text("")
            elif name == "done":
                return values
            else:
                values.setdefault(name, []).extend(value if isinstance(value, list) else [value])
        seen = len(lines)
        if time.monotonic() > deadline:
            raise RuntimeError(f"{folder.name} timed out in {phases}: {values}")
        time.sleep(.01)


def library(home, count):
    """A saved session with many archived tabs, written by the schema Ichor itself created."""
    with sqlite3.connect(home / "Library.sqlite") as db:
        space = db.execute("SELECT id FROM workspaces").fetchone()[0]
        for n in range(count):
            history = json.dumps([f"https://site{n % 90}.example.org/articles/{n}?page={k}" for k in range(5)])
            db.execute("INSERT INTO tabs VALUES(?, ?, ?, ?, ?, 4, 0, NULL, 100, 0, ?, ?)", (str(uuid.uuid4()).upper(), space, n + 1, f"Article {n} about a reasonably long subject line", history, time.time() - n, os.urandom(1500)))


def main():
    options = argparse.ArgumentParser(description=__doc__)
    options.add_argument("baseline")
    options.add_argument("--baseline-app", type=Path,
                         help="Use this revision's built helpers and resources for the baseline. By default both hosts use the current bundle.")
    options.add_argument("--trials", type=int, default=5)
    options.add_argument("--only", default="")
    options = options.parse_args()
    # Both versions run the same driver and workload.
    suites = {
        "navigate": ["navigate", "scroll", "idle"],
        "tabs10": ["sample:start", "tabs:1", "sample:one", "tabs:9", "switch:40", "sample:ten", "wait:5", "sample:ten_idle", "close", "sample:closed"],
        "rest10": ["keep", "tabs:12", "rest", "archived:10"],
        "chrome": ["tabs:3", "palette:12", "chrome:12"],
        "hundred": ["tabs:100", "sample:hundred", "wait:5", "sample:hundred_idle"],
        "settled": ["tabs:100", "wait:75", "sample:settled", "wait:5", "sample:settled_idle"],
        "thousand": ["sample:thousand", "chrome:12", "palette:12"],
        "empty": ["sample:empty"],
    }
    results = {}
    with TemporaryDirectory(prefix="ichor-bench-") as work, ThreadingHTTPServer(("127.0.0.1", 0), Site) as server:
        work = Path(work).resolve()
        Thread(target=server.serve_forever, daemon=True).start()
        with ThreadPoolExecutor(max_workers=2) as pool:
            current = ROOT / ".build/Ichor.app"
            builders = [pool.submit(build, work / "baseline", options.baseline, options.baseline_app or current),
                        pool.submit(build, work / "current", None, current)]
            for builder in builders:
                builder.result()
        print(json.dumps({"baseline": options.baseline, "separate_bundles": options.baseline_app is not None,
                          "load": os.getloadavg(), "cpus": os.cpu_count()}), flush=True)
        homes = {}
        for count in (0, 1000):
            home = work / f"home-{count}"
            trial(server, work / "current", ["wait:1"], home)
            library(home, count)
            homes[count] = home
        for number in range(options.trials):
            for suite, phases in suites.items():
                if options.only and suite not in options.only.split(",") or suite in ("hundred", "settled") and number > 2:
                    continue
                for name in ("baseline", "current") if number % 2 == 0 else ("current", "baseline"):
                    saved = {"thousand": 1000, "empty": 0}.get(suite)
                    home = None
                    if saved is not None:
                        home = work / f"run-{uuid.uuid4().hex[:6]}"
                        shutil.copytree(homes[saved], home)
                    # Wait for other work to pause, but not forever. The row records how quiet it was.
                    for _ in range(20):
                        quiet = idle()
                        if quiet >= 55:
                            break
                        time.sleep(2)
                    values = trial(server, work / name, phases, home)
                    print(json.dumps({"build": name, "suite": suite, "trial": number, "idle_percent": quiet, "load": os.getloadavg()[0], "values": values}), flush=True)
                    for key, found in values.items():
                        label = f"{suite}.{key}" if key == "launch_ms" else key
                        results.setdefault(label, {}).setdefault(name, []).append(found)
    print(f"{'metric':34}{'build':10}{'median':>9}{'p95':>9}{'min':>9}{'max':>9}  samples", file=sys.stderr)
    for key, builds in results.items():
        for name, runs in builds.items():
            flat = sorted(v for run in runs for v in run)
            print(f"{key:34}{name:10}{median(flat):9.2f}{flat[min(len(flat) - 1, int(len(flat) * .95))]:9.2f}{flat[0]:9.2f}{flat[-1]:9.2f}  {len(flat)} in {len(runs)} trials", file=sys.stderr)


if __name__ == "__main__":
    main()

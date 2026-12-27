"""Compare same-site address entry in two optimized macOS builds. Run from the repo root."""
import json
import os
import plistlib
import re
import shutil
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from statistics import median
from subprocess import check_output, run
from tempfile import TemporaryDirectory
from threading import Thread


def page(index):
    articles = "".join(
        f"<article><h3>Story {n}</h3><p>Issue {index}. This is a paragraph on an interactive "
        "test page about the city and its people.</p></article>" for n in range(800)
    )
    return f"""<!doctype html>
    <style>main{{display:grid;grid-template-columns:repeat(3,1fr);gap:16px}}
    article{{padding:12px;background:#efe}}</style>
    <button onclick="document.querySelector('output').textContent={index + 1}">Next</button>
    <output>0</output><main>{articles}</main>
    <script>onload=()=>{{if(document.querySelector('main').offsetHeight>1000)
        document.title='Ready {index}'}}</script>""".encode()


PAGES = {f"/{i}": page(i) for i in range(11)}


class Site(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        self.server.hits.append(self.path)
        if self.path not in PAGES:
            self.send_error(404)
            return
        body = PAGES[self.path]
        time.sleep(0.040)
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def build(folder, revision):
    bundle = folder / "Trial.app"
    shutil.copytree(".build/Ichor.app", bundle)
    plist = bundle / "Contents/Info.plist"
    info = plistlib.loads(plist.read_bytes())
    info["CFBundleIdentifier"] = "org.ichor.webtrial." + folder.name
    plist.write_bytes(plistlib.dumps(info))
    sources = []
    for source in sorted(Path("apps/desktop/macOS").glob("*.swift")):
        code = check_output(["git", "show", f"{revision}:{source}"], text=True) if revision else source.read_text()
        if source.name == "Ichor.swift":
            marker = ".onOpenURL { url in"
            if code.count(marker) != 1:
                raise RuntimeError("Cannot attach the trial to Ichor's window")
            code = code.replace(marker, ".task { await webTrial(browser) }\n                " + marker)
        dest = folder / source.name
        dest.write_text(code)
        sources.append(dest)
    run(["xcrun", "swiftc", "-parse-as-library", "-swift-version", "6", "-target",
         os.uname().machine + "-apple-macosx14.0", "-O", *sources, "tools/WebTrial.swift",
         "-o", bundle / "Contents/MacOS/Ichor"], check=True)
    run(["codesign", "-f", "-s", "-", bundle], check=True)


def coalition(pid):
    proc = run(["launchctl", "print", f"pid/{pid}"], capture_output=True, text=True)
    match = re.search(r"resource coalition = \{\s+ID = (\d+)", proc.stdout)
    return match[1] if match else None


def memory(pid, folder, active):
    # WebKit helpers belong to launchd, so parent PID alone misses their memory.
    group = coalition(pid)
    if not group:
        raise RuntimeError("Missing app resource coalition")
    pids = [str(pid)]
    for line in check_output(["ps", "-A", "-o", "pid=,comm="], text=True).splitlines():
        other, cmd = line.split(None, 1)
        if "/com.apple.WebKit." in cmd and coalition(other) == group:
            pids.append(other)
    path = folder / "memory.json"
    check_output(["footprint", "--noCategories", "-j", path, *pids])
    data = json.loads(path.read_text())
    if data["errors"] or len(data["processes"]) != len(pids):
        raise RuntimeError(data)
    sizes = {}
    for proc in data["processes"]:
        name = proc["name"].split(".")[-1]
        sizes[name] = sizes.get(name, 0) + proc["auxiliary"]["phys_footprint"] / 2**20
    if active and not {"Ichor", "WebContent", "GPU", "Networking"} <= sizes.keys():
        raise RuntimeError(f"Missing WebKit processes in {sizes}")
    return sizes


def trial(server, folder):
    server.hits = []
    (folder / "origin").write_text(f"http://127.0.0.1:{server.server_port}")
    run(["open", "-n", "--stderr", folder / "stderr", folder / "Trial.app"], check=True)
    result = {"build": folder.name}
    for phase in ("idle", "first", "last"):
        flag = folder / phase
        deadline = time.monotonic() + 20
        while not flag.exists():
            if time.monotonic() > deadline:
                raise RuntimeError(f"Timeout at {phase}: " + (folder / "stderr").read_text())
            time.sleep(.02)
        data = json.loads(flag.read_text())
        if phase == "idle":
            pid = data["pid"]
        result[phase] = memory(pid, folder, phase != "idle")
        flag.unlink()
    if server.hits != list(PAGES) or len(data) != len(PAGES):
        raise RuntimeError(f"Unexpected loads: {server.hits}")
    result.update(rows=data, cold_ms=data[0]["ms"], repeat_ms=median(r["ms"] for r in data[1:]))
    return result


def main(revision):
    with TemporaryDirectory() as work, ThreadingHTTPServer(("127.0.0.1", 0), Site) as server:
        root = Path(work)
        build(root / "baseline", revision)
        build(root / "candidate", None)
        Thread(target=server.serve_forever, daemon=True).start()
        print(json.dumps({"baseline": revision, "load": os.getloadavg(), "cpus": os.cpu_count()}), flush=True)
        builds = {"baseline": [], "candidate": []}
        for _ in range(7):
            for name, runs in builds.items():
                result = trial(server, root / name)
                runs.append(result)
                print(json.dumps(result), flush=True)
        for name, runs in builds.items():
            print(f"{name} median [min, max]", file=sys.stderr)
            for key in ("cold_ms", "repeat_ms", "idle", "first", "last"):
                if key.endswith("_ms"):
                    values = [r[key] for r in runs]
                else:
                    values = [sum(r[key].values()) for r in runs]
                    key += "_MiB"
                print(f"  {key} {median(values):.2f} [{min(values):.2f}, {max(values):.2f}]", file=sys.stderr)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("Usage: python3 tools/compare-web.py BASELINE_REVISION")
    main(sys.argv[1])

"""Build a trial copy of Ichor with a driver inside, and control it."""
import json
import os
import plistlib
import select
import shutil
import signal
import subprocess
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


def build(folder, extra=(), optimize="-Onone", hook="Driver.start { delegate.active }"):
    """Copies the built app and swaps in a binary that differs only by the driver."""
    folder = Path(folder)
    folder.mkdir(parents=True, exist_ok=True)
    bundle = folder / "Trial.app"
    shutil.rmtree(bundle, ignore_errors=True)
    shutil.copytree(ROOT / ".build/Ichor.app", bundle, symlinks=True)
    plist = bundle / "Contents/Info.plist"
    info = plistlib.loads(plist.read_bytes())
    info["CFBundleIdentifier"] = "org.ichor.trial"
    del info["CFBundleURLTypes"]
    plist.write_bytes(plistlib.dumps(info))
    sources = [p for p in (ROOT / "apps/macos").rglob("*.swift") if p.name != "Ichor.swift"]
    main = (ROOT / "apps/macos/Ichor.swift").read_text()
    marker = "app.run()"
    if main.count(marker) != 1:
        raise RuntimeError("Cannot attach the driver to Ichor's main entry point")
    (folder / "Ichor.swift").write_text(main.replace(marker, f"AppDelegate.onDidFinishLaunching = {{ delegate in {hook} }}\n        {marker}"))
    subprocess.run([ROOT / "tools/swift-mac.sh", optimize, "-wmo", "-num-threads", "4",
                    *sources, folder / "Ichor.swift", ROOT / "tests/ui/Focus.swift", ROOT / "tests/ui/Driver.swift", *extra, "-o", bundle / "Contents/MacOS/Ichor"], check=True)
    subprocess.run(["codesign", "-f", "--options", "runtime", "--entitlements", ROOT / "apps/macos/Ichor.entitlements", "-s", "-", bundle], check=True, capture_output=True)
    return bundle


class App:
    def __init__(self, bundle, home, activate=True, mock_provider=False):
        env = {k: v for k, v in os.environ.items() if not k.endswith("_API_KEY")} | {"ICHOR_HOME": str(home)}
        if mock_provider:
            if bundle.name != "Loopback.app":
                raise ValueError("Synthetic keys require the loopback helper")
            env.update(OPENAI_API_KEY="mock-only-openai", ANTHROPIC_API_KEY="mock-only-anthropic")
        self.log = open(Path(home).with_suffix(".stderr"), "a")
        self.process = subprocess.Popen([bundle / "Contents/MacOS/Ichor", "-ApplePersistenceIgnoreState", "YES"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                        stderr=self.log, env=env, text=True, bufsize=1)
        first = self.process.stdout.readline()
        if not first.startswith("ready"):
            raise RuntimeError(f"Ichor did not start: {first!r}")
        if activate:
            self("activate")

    def __call__(self, command):
        self.process.stdin.write(command + "\n")
        ready, _, _ = select.select([self.process.stdout], [], [], 20)
        if not ready:
            raise RuntimeError(f"{command}: no reply")
        reply = self.process.stdout.readline()
        if not reply or reply.startswith(("error", "timeout")):
            raise RuntimeError(f"{command}: {reply.strip() or 'app exited'}")
        return reply.rstrip("\n")

    @property
    def state(self):
        return json.loads(self("state"))

    def shot(self, path):
        # The window server sometimes refuses for a moment. Pictures are evidence, not a test.
        for _ in range(4):
            if subprocess.run(["screencapture", "-x", "-o", "-l", self("window"), str(path)], capture_output=True).returncode == 0:
                return
            time.sleep(.3)

    def wait(self, check, what, seconds=10):
        deadline = time.monotonic() + seconds
        while not check(self.state):
            if time.monotonic() > deadline:
                raise RuntimeError(f"Timed out waiting for {what}: {self.state}")
            time.sleep(.03)

    def quit(self):
        self("quit")
        self.process.wait(15)

    def kill(self):
        self.process.send_signal(signal.SIGKILL)
        self.process.wait(5)

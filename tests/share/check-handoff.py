#!/usr/bin/env python3
"""Exercise both native Share extensions together. Run from the repository root."""
from datetime import datetime, timezone
import json
from pathlib import Path
import plistlib
import sys
import uuid

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tests/ios"))
import fixture
import run

STANDARD = "org.ichor.ios"
EXPERIMENTAL = STANDARD + ".experimental"
APPS = {STANDARD: "Ichor.app", EXPERIMENTAL: "Ichor Experimental.app"}


class Site(fixture.site_.Handler):
    # No pooled connections may survive when the fixture goes offline.
    protocol_version = "HTTP/1.0"

    def do_GET(self):
        if not self.path.startswith("/checkpoint/"):
            self.server.requests.append({"path": self.path, "agent": self.headers.get("User-Agent")})
            return super().do_GET()
        stage = self.path.split("/")[-1]
        inboxes = {}
        for identifier, folder in self.server.inboxes.items():
            inboxes[identifier] = [plistlib.loads(file.read_bytes())["address"] for file in folder.glob("*.link")]
        self.server.observations[stage] = {"requests": self.server.hits.copy(), "links": inboxes}
        if stage == "offline":
            self.server.shutdown()
            self.server.server_close()
        self.send(b"Checked", "text/plain")


def verify(server):
    # Each original loads twice. Opening the link and choosing a destination
    # are the only actions that should visit the site. In particular UIKit
    # must not fetch a link preview when the user opens or cancels the sheet.
    expected = []
    for name, destination in [("outbound", EXPERIMENTAL), ("return", STANDARD)]:
        path = "/" + name
        expected.append(path)
        initial = server.observations[name + "-live"]["requests"]
        for step in ("live", "sheet", "confirm", "cancel", "accept", "choose", "saved"):
            stage = name + "-" + step
            event = server.observations[stage]
            if step == "saved":
                expected.append(path)
            elif event["requests"] != initial:
                raise RuntimeError(f"{stage} fetched a preview before the destination was confirmed.")
            received = [p for p in event["requests"] if p != "/dot.png"]
            if received != expected:
                raise RuntimeError(f"{stage} contacted {received}, expected {expected}")
            links = {app: [] for app in APPS}
            if step in ("accept", "choose"):
                links[destination] = [server.origin + path]
            if event["links"] != links:
                raise RuntimeError(f"{stage} unexpected inbox contents {event['links']}")
    if "offline" not in server.observations or [p for p in server.hits if p != "/dot.png"] != expected:
        raise RuntimeError(f"Offline check did not complete cleanly. Requests were {server.hits}")


def check_handoff(device, products, configuration, folder):
    """Use a disposable run.simulator device and two build-for-testing products."""
    device = str(uuid.UUID(device)).upper()  # Never accept a wildcard such as "booted".
    folder, products = Path(folder).resolve(), Path(products).resolve()
    folder.mkdir(parents=True, exist_ok=False)
    target = "Ichor iOS Tests"
    spec = max(products.glob("Ichor iOS_iphonesimulator*.xctestrun"), key=lambda path: path.stat().st_mtime)
    settings = plistlib.loads(spec.read_bytes())
    platform = configuration + "-iphonesimulator"
    if platform + "/" not in settings[target]["UITargetAppPath"]:
        raise RuntimeError("Build both test targets in the same configuration first.")
    print(f"Testing Share extensions · {device} · {folder}", flush=True)
    config = products / (uuid.uuid4().hex + ".xctestrun")
    result = folder / "Share.xcresult"
    run.remove_test_apps(device, *APPS)
    try:
        inboxes = {}
        for identifier, app in APPS.items():
            run.simctl("install", device, products / platform / app)
            group = run.simctl("get_app_container", device, identifier, "group." + identifier)
            inboxes[identifier] = Path(group) / "Links"
        server = fixture.site_.serve({
            "/outbound": fixture.ARTICLE.replace("Under the index", "Archive of lanterns"),
            "/return": fixture.ARTICLE.replace("Under the index", "Return in winter"),
        }, handler=Site)
        server.inboxes, server.observations, server.requests = inboxes, {}, []
        try:
            settings[target]["EnvironmentVariables"]["ICHOR_SHARE_FIXTURE"] = server.origin
            config.write_bytes(plistlib.dumps(settings))
            command = ["xcodebuild", "test-without-building", "-xctestrun", config,
                       "-destination", "platform=iOS Simulator,id=" + device, "-parallel-testing-enabled", "NO",
                       "-only-testing:" + target + "/ShareExtensionTests/testShareBothWays", "-resultBundlePath", result]
            status = run.xctest(device, STANDARD, command, folder)
        finally:
            config.unlink(missing_ok=True)
            server.shutdown()
            server.server_close()
            (folder / "requests.json").write_text(json.dumps({
                "origin": server.origin, "requests": server.requests, "observations": server.observations,
            }, indent=2))
        if result.exists():
            run.attachments(result, folder)
        log = (folder / "xcode.log").read_text()
        if status or "Executed 1 test, with 0 failures" not in log or "was skipped" in log.lower():
            raise RuntimeError(f"Share extension UI check failed, see {folder / 'xcode.log'}")
        verify(server)
    finally:
        run.remove_test_apps(device, *APPS)
    print("Native sharing, cancellation, isolated inboxes and offline relaunch passed.")


if __name__ == "__main__":
    if Path.cwd() != ROOT:
        sys.exit("Run from the repository root.")
    output = ROOT / ".build/verify-ichor" / datetime.now(timezone.utc).strftime("share-%Y%m%d-%H%M%S")
    with run.simulator("compact") as device:
        for scheme in ("Ichor iOS", "Ichor iOS Experimental"):
            run.build(device, scheme, "Debug")
        check_handoff(device, run.PRODUCTS, "Debug", output)

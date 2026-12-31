#!/usr/bin/env python3
"""Exercise each product on fresh, isolated simulators. Run from the repo root."""
import argparse
import contextlib
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import plistlib
import re
import runpy
import shutil
import subprocess
import sys
import sqlite3
import tempfile
import time
import uuid

import fixture
import measurements

ROOT = Path(__file__).resolve().parents[2]
DERIVED = ROOT / ".build/xcode"
PRODUCTS = DERIVED / "Build/Products"
DEVICES = {
    "compact": "iPhone-SE-3rd-generation",
    "phone": "iPhone-17",
    "large": "iPhone-17-Pro-Max",
    "tablet": "iPad-Pro-11-inch-M4-8GB",
}


def call(*args, **kwargs):
    return subprocess.run(args, text=True, check=True, **kwargs)


def simctl(*args):
    return call("xcrun", "simctl", *args, stdout=subprocess.PIPE).stdout.strip()


def device_type(model):
    return "com.apple.CoreSimulator.SimDeviceType." + DEVICES[model]


def runtimes_for(models):
    """Check every requested size before creating the first disposable device."""
    try:
        runtimes = json.loads(simctl("list", "runtimes", "-j"))["runtimes"]
    except (OSError, subprocess.CalledProcessError) as error:
        sys.exit(f"Could not list Simulator runtimes. Select full Xcode for command-line tools. {error}")
    available = [r for r in runtimes if r["isAvailable"] and r["identifier"].split(".")[-1].startswith("iOS-")
                 and "iPhone" not in r["identifier"] and int(r["version"].split(".")[0]) >= 17]
    if not available:
        sys.exit("No available iOS 17 or newer Simulator runtime. Install an iOS runtime in "
                 "Xcode Settings > Components. Ichor's UI tests use iOS 27.3.")
    available.sort(key=lambda r: tuple(map(int, r["version"].split("."))), reverse=True)
    selected = {}
    for model in models:
        for runtime in available:
            # Older simctl versions leave compatibility checking to 'create'.
            devices = runtime.get("supportedDeviceTypes")
            if devices is None or device_type(model) in (
                    item["identifier"] if isinstance(item, dict) else item for item in devices):
                selected[model] = runtime
                break
        else:
            names = ", ".join(r["name"] for r in available)
            sys.exit(f"No installed runtime ({names}) supports {DEVICES[model]} for --device {model}. "
                     "Install the iOS 27.3 Simulator runtime or choose a supported --device.")
    return selected


@contextlib.contextmanager
def simulator(model, runtime=None):
    runtime = runtime or runtimes_for([model])[model]
    try:
        device = simctl("create", f"Ichor test {uuid.uuid4().hex[:8]}", device_type(model), runtime["identifier"])
    except subprocess.CalledProcessError:
        sys.exit(f"Could not create {DEVICES[model]} on {runtime['name']}. Check Xcode's installed device "
                 "types with 'xcrun simctl list devicetypes' and the simctl diagnostic above.")
    try:
        print(f"Starting {model} on {runtime['name']} · {device}", flush=True)
        simctl("bootstatus", device, "-b")
        yield device
    finally:
        subprocess.run(["xcrun", "simctl", "shutdown", device], capture_output=True)
        simctl("delete", device)


def build(device, scheme, configuration):
    call("xcodebuild", "build-for-testing", "-project", "Ichor.xcodeproj", "-scheme", scheme,
         "-configuration", configuration, "-destination", "platform=iOS Simulator,id=" + device,
         "-derivedDataPath", DERIVED, "-jobs", "3", "-quiet")


def remove_test_apps(device, *identifiers):
    # Xcode can stop the simulator after a runner exits. A failed container
    # lookup on a stopped device says nothing about the previous installation.
    simctl("bootstatus", device, "-b")
    for identifier in identifiers:
        simctl("uninstall", device, identifier)


def attachments(result, folder):
    exports = folder / "attachments"
    call("xcrun", "xcresulttool", "export", "attachments", "--path", result, "--output-path", exports,
         stdout=subprocess.DEVNULL)
    for case in json.loads((exports / "manifest.json").read_text()):
        for entry in case.get("attachments", []):
            name = entry.get("suggestedHumanReadableName", "")
            source = exports / entry["exportedFileName"]
            if name and source.suffix.lower() in (".png", ".jpg", ".jpeg", ".heic"):
                target = folder / (Path(name).stem.split("_")[0] + ".png")
                if source.suffix == ".png":
                    shutil.copyfile(source, target)
                else:
                    call("sips", "-s", "format", "png", source, "--out", target, stdout=subprocess.DEVNULL)


@contextlib.contextmanager
def large_type(device):
    """Use the real system settings on our disposable Simulator."""
    previous = {key: simctl("ui", device, key) for key in ("content_size", "increase_contrast")}
    try:
        simctl("ui", device, "content_size", "accessibility-extra-large")
        simctl("ui", device, "increase_contrast", "enabled")
        if simctl("ui", device, "content_size") != "accessibility-extra-large" or simctl("ui", device, "increase_contrast") != "enabled":
            raise RuntimeError("Simulator did not apply accessibility settings")
        yield
    finally:
        for key, value in previous.items():
            simctl("ui", device, key, value)


class IdleTimeout(RuntimeError):
    """XCTest failed to receive multiple idle replies before any test failure."""


def xctest(device, identifier, command, folder):
    # On iPadOS 27.3 XCTest can wait for the animation-idle reply on every
    # gesture even with an idle run loop and no animations on the screen.
    # Keep XCTest's normal synchronization. Record the interrupted run.
    log = folder / "xcode.log"
    deadline = time.monotonic() + 600
    with log.open("w") as output, subprocess.Popen(command, stdout=output, stderr=subprocess.STDOUT) as process:
        while True:
            try:
                return process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                if time.monotonic() >= deadline:
                    process.kill()
                    raise
                text = log.read_text(errors="replace")
                if text.count("App animations complete notification not received") < 2:
                    continue
                if "error:" in text or "Test Case" not in text or any(
                        outcome in text for outcome in (" failed (", " passed (", " skipped (")):
                    continue
                with contextlib.suppress(subprocess.TimeoutExpired):
                    subprocess.run(["xcrun", "simctl", "io", device, "screenshot", folder / "idle-timeout.png"],
                                   capture_output=True, timeout=20)
                if process.poll() is not None:
                    return process.returncode
                try:
                    subprocess.run(["xcrun", "simctl", "terminate", device, identifier], check=True,
                                   capture_output=True, timeout=20)
                    process.wait(timeout=60)
                except subprocess.SubprocessError:
                    process.kill()
                    raise
                raise IdleTimeout("XCTest missed two animation-idle notifications")


def run_test(device, scheme, test, folder, configuration="Debug"):
    """The application sees only UI input. The test process knows the local origin."""
    folder.mkdir(parents=True, exist_ok=False)
    server = fixture.serve()
    identifier = "org.ichor.ios" + (".experimental" if scheme.endswith("Experimental") else "")
    target = scheme + " Tests"
    config = PRODUCTS / (uuid.uuid4().hex + ".xctestrun")
    result = folder / "Run.xcresult"
    print(f"Running {scheme} {test} · {folder}", flush=True)
    try:
        if test.endswith("LargeCollection"):
            prepare_tabs(device, identifier, server.origin, configuration)
        if test.endswith("UnavailableLibrary"):
            product = "Ichor Experimental.app" if identifier.endswith("experimental") else "Ichor.app"
            simctl("install", device, PRODUCTS / (configuration + "-iphonesimulator") / product)
            blocked = home(device, identifier)
            blocked.parent.mkdir(exist_ok=True, parents=True)
            with blocked.open("xb") as file:
                file.write(b"Unavailable library")
        links = {"testFailedSharedLink": "/shared-retry", "testInterruptedSharedLink": "/shared-delayed",
                 "testSharedAttachment": "/quick.txt"}
        if link := links.get(test.split("/")[-1]):
            queue = prepare_link(device, identifier, server.origin + link, configuration)
        if test.endswith("SharedLinkDuringSearch"):
            server.queue_link = lambda: publish_link(device, identifier, server.origin + "/read")
        if test.endswith("InterruptedAttachment"):
            def staged(expected):
                root = home(device, identifier)
                deadline = time.monotonic() + 10
                while time.monotonic() < deadline:
                    files = list(root.glob("Profiles/*/IncomingDownloads/*/*"))
                    if not expected and not files:
                        return True
                    if expected and any(f.is_file() and f.stat().st_size > 0 for f in files):
                        return True
                    time.sleep(0.05)
                return False
            server.staged = staged
        spec = max(PRODUCTS.glob(scheme + "_iphonesimulator*.xctestrun"), key=os.path.getmtime)
        settings = plistlib.loads(spec.read_bytes())
        if configuration + "-iphonesimulator/" not in settings[target]["UITargetAppPath"]:
            raise RuntimeError(f"Build {scheme} for testing in {configuration} first")
        settings[target]["EnvironmentVariables"]["ICHOR_ORIGIN"] = server.origin
        if os.getenv("ICHOR_CAPTURE") == "1" and test.endswith("Performance"):
            settings[target]["EnvironmentVariables"]["ICHOR_CAPTURE"] = "1"
        config.write_bytes(plistlib.dumps(settings))
        options = large_type(device) if test.endswith("LargeTypeAndPrivacy") else contextlib.nullcontext()
        command = ["xcodebuild", "test-without-building", "-xctestrun", config, "-destination",
                   "platform=iOS Simulator,id=" + device, "-parallel-testing-enabled", "NO",
                   "-only-testing:" + target + "/" + test, "-resultBundlePath", result]
        with options:
            code = xctest(device, identifier, command, folder)
    finally:
        config.unlink(missing_ok=True)
        server.release.set()
        server.shutdown()
        server.server_close()
        (folder / "requests.json").write_text(json.dumps(server.hits, indent=2))
    if result.exists():
        attachments(result, folder)
    log = (folder / "xcode.log").read_text()
    if code or "Executed 1 test, with 0 failures" not in log or "was skipped" in log.lower():
        print("\n".join(line for line in log.splitlines() if "error:" in line or "failed" in line or "skipped" in line)[-1600:])
        raise RuntimeError(f"Failed {test}, see {folder / 'xcode.log'}")
    if test.endswith("ReturnsOffline") and server.hits.count("/once") != 1:
        raise RuntimeError(f"The original was contacted again: {server.hits}")
    if test.endswith("ReturnsOffline") and server.hits.count("/once.png") != 2:
        raise RuntimeError(f"Expected one live and one save request for the photo: {server.hits}")
    if test.endswith("AddressWithOpenTab"):
        visits = [path for path in server.hits if path in ("/index", "/read")]
        if visits != ["/index", "/read"]:
            raise RuntimeError(f"Address entry revisited or skipped a page: {server.hits}")
    if test.endswith("SampleRestoration") and server.hits:
        raise RuntimeError(f"Bundled Reader contacted the fixture: {server.hits}")
    if test.endswith("LargeCollection"):
        pages = {path for path in server.hits if path.startswith("/n/")}
        if pages != {"/n/775"}:
            raise RuntimeError(f"Unexpected resting tab traffic: {pages}")
        root = Path(simctl("get_app_container", device, identifier, "data")) / "tmp"
        measurements.collection(root, folder)
    if test.endswith("ChangedPassage") and server.hits.count("/changed") != 2:
        raise RuntimeError(f"Expected exactly two live editions: {server.hits}")
    if test.endswith("RecallInOpenTab") and server.hits.count("/read") != 1:
        raise RuntimeError(f"Returning to an open result reloaded the page: {server.hits}")
    if test.endswith("TrackedRecall"):
        articles = [path for path in server.hits if path.partition("?")[0] == "/read"]
        if articles != ["/read?utm_source=fixture"]:
            raise RuntimeError(f"Recall or history requested a second edition: {server.hits}")
    if test.endswith("RecentlyRead"):
        visits = [p for p in server.hits if p.partition("?")[0] in ("/read", "/index", "/article")]
        if visits != ["/read?utm_campaign=local", "/index", "/article"]:
            raise RuntimeError(f"Unexpected requests when resuming from Start: {server.hits}")
    if test.endswith("Problems") and server.hits.count("/cjk") != 1:
        raise RuntimeError(f"Leaving the unsupported Reader reloaded the live page: {server.hits}")
    if test.endswith("FormDestinations"):
        requests = [hit for hit in server.hits if hit != "/favicon.ico"]
        if requests != ["/catalog/order", "POST /books/reserve edition=linen&order=yes"]:
            raise RuntimeError(f"Unexpected form destination, method or fields: {server.hits}")
    if test.endswith("FormAfterRotation"):
        editions = [path for path in server.hits if path.startswith("/catalog")]
        if editions != ["/catalog?entry=Maps&format=cloth&notes=yes"]:
            raise RuntimeError(f"The form lost its checked, selected or reset value: {editions}")
    if test.endswith(("OfflinePassageToLive", "OfflinePassageMenuToLive")):
        if server.hits.count("/changed") != 2:
            raise RuntimeError(f"Expected only the original and the explicit live request: {server.hits}")
        memory, = home(device, identifier).rglob("Memory.sqlite")
        with sqlite3.connect(memory.as_uri() + "?mode=ro", uri=True) as recall:
            position = recall.execute("SELECT position FROM pages WHERE address = ?", (server.origin + "/changed",)).fetchone()
        if position != (0.0,):
            raise RuntimeError(f"Opening a saved passage live replaced the original reading position: {position}")
    if test.endswith("CoveredFailedPassage") and server.hits.count("/vanished") < 2:
        raise RuntimeError(f"Expected a successful first visit and a failed revisit: {server.hits}")
    if test.endswith("PassageAfterSwitch"):
        if server.hits.count("/delayed-passage") != 2 or "/hold-passage.png" not in server.hits:
            raise RuntimeError(f"Expected an original and a delayed passage visit: {server.hits}")
    if test.endswith("SaveWhileRestingOtherTabs"):
        if server.hits.count("/late.png") != 2 or server.hits.count("/slow-copy") != 1:
            raise RuntimeError(f"Expected one live and one offline image fetch: {server.hits}")
    if test.endswith("ImportSharedLink"):
        group = Path(simctl("get_app_container", device, identifier, "group." + identifier))
        if list((group / "Links").glob("*.link")):
            raise RuntimeError("A consumed link was left in the extension inbox")
    if test.endswith("FailedSharedLink"):
        if list(queue.glob("*.link")) or server.hits.count("/shared-retry") != 2 or server.hits.count("/read") != 1:
            raise RuntimeError(f"Wrong import or retry count: {server.hits}")
    if test.endswith("InterruptedSharedLink"):
        if len(list(queue.glob("*.link"))) != 1 or server.hits.count("/shared-delayed") != 1:
            raise RuntimeError(f"Interrupted link was consumed or duplicated: {server.hits}")
    if test.endswith("SharedLinkDuringSearch"):
        pending = Path(simctl("get_app_container", device, identifier, "group." + identifier)) / "Links"
        if server.hits != ["/queue-link"] or len(list(pending.glob("*.link"))) != 1:
            raise RuntimeError(f"Unconfirmed link was fetched or consumed: {server.hits}")
    if test.endswith("InterruptedAttachment"):
        count = 2 if identifier.endswith("experimental") else 1
        if server.hits.count("/waiting-file") != count:
            raise RuntimeError(f"An interrupted download was replayed: {server.hits}")
        root = home(device, identifier)
        if list(root.glob("Profiles/*/IncomingDownloads")) or list(root.glob("Profiles/*/Downloads/still-writing*")):
            raise RuntimeError("Restoration left an incomplete transfer in the profile")
    if test.endswith(("DirectAttachment", "SharedAttachment", "InterruptedAttachment")) and server.hits.count("/quick.txt") != 1:
        raise RuntimeError(f"The attachment should load exactly once: {server.hits}")
    if test.endswith("SharedAttachment") and list(queue.glob("*.link")):
        raise RuntimeError("A discarded attachment was left in Shared links")
    if test.endswith(("FormsAndDownloads", "DirectAttachment", "SharedAttachment", "InterruptedAttachment")):
        if test.endswith("FormsAndDownloads") and "/search?topic=storage" not in server.hits:
            raise RuntimeError(f"The form did not reach the server: {server.hits}")
        files = list(home(device, identifier).glob("**/Downloads/quick.txt"))
        if len(files) != 1 or files[0].read_bytes() != b"quick":
            raise RuntimeError("The actual download was missing or changed")
    # Reinstalling a test build can change the app container's absolute path.
    if test.endswith("UnavailableLibrary") and home(device, identifier).read_bytes() != b"Unavailable library":
        raise RuntimeError("The fallback session changed an unavailable library")
    if test.endswith("PrivateTermination") and server.hits.count("/sensitive?hidden-violet-743") != 1:
        raise RuntimeError(f"Expected one private navigation across resume and relaunch: {server.hits}")
    if test.endswith(("PrivateBrowsing", "PrivateTermination")):
        if not re.fullmatch("me-[0-9a-f]{32}", server.private_cookie or ""):
            raise RuntimeError("The private page never received its test cookie")
    if test.endswith(("PrivateBrowsing", "PrivateTermination", "PrivateExport", "LastPrivateTab", "UnavailableLibrary")):
        verify_privacy(device, identifier, server.private_cookie)
    if test.endswith(("PrivateExport", "ExportPDF")):
        root = Path(simctl("get_app_container", device, identifier, "data"))
        if list(root.rglob("*.pdf")):
            raise RuntimeError("Interrupted export left a PDF in the app container")
    if test.endswith("InlineDocument"):
        if identifier.endswith("experimental"):
            if len(server.hits) != 1 or server.hits[0] not in ("/table", "/table-large"):
                raise RuntimeError(f"Rotation caused a refetch: {server.hits}")
        else:
            files = list(home(device, identifier).glob("**/Downloads/paper.pdf"))
            if len(files) != 1 or files[0].read_bytes() != fixture.paper() or server.hits.count("/paper.pdf") != 2:
                raise RuntimeError(f"Inline PDF was replayed or saved incorrectly: {server.hits}")
    if test.endswith("PostDownload"):
        transfers = [path for path in server.hits if "export.txt" in path]
        if transfers != ["POST /export.txt note=first+edition"]:
            raise RuntimeError(f"Expected one original POST, got {transfers}")
        files = list(home(device, identifier).glob("**/Downloads/edition.txt"))
        if len(files) != 1 or files[0].read_bytes() != b"Saved first edition\n":
            raise RuntimeError("POST response missing or incorrect")
    if test.endswith("ProcessLaunch"):
        result_json = call("xcrun", "xcresulttool", "get", "test-results", "metrics", "--path", result,
                           stdout=subprocess.PIPE).stdout
        (folder / "metrics.json").write_text(result_json)
        metrics = [metric for case in json.loads(result_json) for run in case["testRuns"] for metric in run["metrics"]]
        if len(metrics) < 2 or any(len(metric["measurements"]) < 4 for metric in metrics):
            raise RuntimeError("Expected first-frame and responsive launch measurements")
    if test.endswith("Performance"):
        root = Path(simctl("get_app_container", device, identifier, "data")) / "tmp"
        measurements.collect(root, folder, os.getenv("ICHOR_CAPTURE") == "1")
    if test.endswith("ArtworkLifecycle"):
        root = Path(simctl("get_app_container", device, identifier, "data")) / "tmp"
        measurements.artwork(root, folder)
    if test.endswith("ToolbarMotion"):
        root = Path(simctl("get_app_container", device, identifier, "data")) / "tmp"
        measurements.toolbar(root, folder)
    print(f"Passed {test}", flush=True)


def home(device, identifier):
    return Path(simctl("get_app_container", device, identifier, "data")) / "Library/Application Support/Ichor"


def prepare_link(device, identifier, url, configuration):
    """Stage the extension's published record before the first launch.

    ImportSharedLink separately exercises the installed extension through UIKit.
    """
    product = "Ichor Experimental.app" if identifier.endswith("experimental") else "Ichor.app"
    simctl("install", device, PRODUCTS / (configuration + "-iphonesimulator") / product)
    return publish_link(device, identifier, url)


def publish_link(device, identifier, url):
    queue = Path(simctl("get_app_container", device, identifier, "group." + identifier)) / "Links"
    queue.mkdir(exist_ok=True)
    if list(queue.glob("*.link")):
        raise RuntimeError("Expected a fresh extension inbox")
    record = {"address": url, "date": datetime.now(timezone.utc).replace(tzinfo=None)}
    (queue / (str(uuid.uuid4()).upper() + ".link")).write_bytes(plistlib.dumps(record, fmt=plistlib.FMT_BINARY))
    return queue


def verify_privacy(device, identifier, private_cookie):
    container = Path(simctl("get_app_container", device, identifier, "data"))
    group = Path(simctl("get_app_container", device, identifier, "group." + identifier))
    markers = ["hidden-violet-743", "private violet voyage", "amber narwhal"]
    if private_cookie:
        markers.append(private_cookie)
    for root in (container, group):
        for path in root.rglob("*"):
            if not path.is_file() or path.is_symlink():
                continue
            data = path.read_bytes().lower()
            for needle in markers:
                if any(needle.encode(encoding) in data for encoding in ("utf-8", "utf-16le", "utf-16be")):
                    raise RuntimeError(f"Private browsing text persisted in {path.relative_to(root)}")


def prepare_tabs(device, identifier, origin, configuration):
    """Populate a profile created by this build, with no changes to the app."""
    product = "Ichor Experimental.app" if identifier.endswith("experimental") else "Ichor.app"
    simctl("install", device, PRODUCTS / (configuration + "-iphonesimulator") / product)
    simctl("launch", device, identifier)
    db = home(device, identifier) / "Library.sqlite"
    for _ in range(100):
        if db.exists():
            try:
                with sqlite3.connect(db) as library:
                    if library.execute("SELECT id FROM workspaces").fetchone():
                        break
            except sqlite3.OperationalError:
                pass
        time.sleep(.2)
    else:
        raise RuntimeError("No workspace created")
    simctl("terminate", device, identifier)
    with sqlite3.connect(db) as library:
        space, = library.execute("SELECT id FROM workspaces").fetchone()
        collections = [
            {"id": str(uuid.uuid4()).upper(), "name": name, "collapsed": i == 3}
            for i, name in enumerate(["Laboratory", "Essays", "Travel", "Reading", "Research"])
        ]
        library.execute("UPDATE workspaces SET groups = ?", (json.dumps(collections),))
        for n in range(1000):
            notes = ("The art of reading long headlines on a narrow screen", "How indexes find a row",
                     "A history of the public library", "Notes from the final night train", "Ocean light at sunset")
            title = f"{notes[n % len(notes)]} · {n + 1}"
            if n == 774:
                title = "Permafrost and the northern crossing"
            url = origin + "/n/" + str(n + 1)
            group = collections[n // 200]["id"] if n >= 3 else None
            library.execute("INSERT INTO tabs VALUES (?, ?, ?, ?, ?, 0, ?, ?, 100, 0, ?, NULL)",
                            (str(uuid.uuid4()).upper(), space, n + 1, title, json.dumps([url]), int(n < 3), group, time.time() - n))


def cases():
    # Each XCTestCase lives in its namesake file. The extension handoff
    # needs both apps at once and runs separately on the first iPhone.
    for source in sorted((ROOT / "tests/ios/UI").glob("*Tests.swift")):
        if source.stem == "ShareExtensionTests":
            continue
        for method in re.findall(r"^\s*func (test\w+)\(\)", source.read_text(), re.M):
            yield source.stem + "/" + method


def verify(model, products, tests, folder, engines, configuration, runtime=None):
    failed = []
    with simulator(model, runtime) as device:
        if engines:
            call("tests/share/check.sh", device)
            call("tests/ffi/run.sh", device)
            call("tools/check-webkit.sh", device)
        for product in products:
            scheme = "Ichor iOS" + (" Experimental" if product == "experimental" else "")
            bundle = "org.ichor.ios" + (".experimental" if product == "experimental" else "")
            build(device, scheme, configuration)
            product_name = "Ichor Experimental.app" if product == "experimental" else "Ichor.app"
            call("tools/check-products.sh", PRODUCTS / (configuration + "-iphonesimulator") / product_name)
            for test in tests:
                remove_test_apps(device, bundle)
                try:
                    case = folder / model / product / test.split("/")[-1]
                    try:
                        run_test(device, scheme, test, case, configuration)
                    except IdleTimeout as error:
                        stalled = case.with_name(case.name + "-interrupted")
                        case.rename(stalled)
                        print(f"{error}. Retained in {stalled}. Running the entire test once on a fresh install.",
                              file=sys.stderr, flush=True)
                        remove_test_apps(device, bundle)
                        run_test(device, scheme, test, case, configuration)
                except (RuntimeError, subprocess.SubprocessError, OSError) as error:
                    print(error, file=sys.stderr)
                    failed.append(f"{model} {product} {test}")
        if engines and len(products) == 2 and model != "tablet":
            handoff = runpy.run_path(str(ROOT / "tests/share/check-handoff.py"))
            handoff["check_handoff"](device, PRODUCTS, configuration, folder / model / "share-extension")
    return failed


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     epilog="The UI tests use English system controls. The iOS 27.3 runtime "
                                            "supports all four sizes. The default phone is an iPhone 17.")
    parser.add_argument("--device", choices=DEVICES, action="append", help="Run on one or more simulator sizes (default phone)")
    parser.add_argument("--matrix", action="store_true", help="Run all tests on all simulator sizes, one at a time")
    parser.add_argument("--product", choices=("standard", "experimental", "both"), default="both")
    parser.add_argument("--test", action="append", help="Select a test by method name, e.g. StartAndBrowsing")
    parser.add_argument("--engines", action="store_true", help="Also check the Share inbox, transport parity, WebKit and paired iPhone sharing once")
    parser.add_argument("--release", action="store_true", help="Use optimized simulator builds for UI tests and performance measurements")
    parser.add_argument("--output", type=Path, help="New directory for logs, screenshots and result bundles")
    args = parser.parse_args()
    if Path.cwd() != ROOT:
        parser.error("Run from the repository root.")
    if args.matrix and args.device:
        parser.error("Choose either --matrix or --device.")
    models = list(DEVICES) if args.matrix else list(dict.fromkeys(args.device or ["phone"]))
    products = ["standard", "experimental"] if args.product == "both" else [args.product]
    tests = list(cases())
    if args.test:
        names = {test.split("/test")[-1]: test for test in tests}
        try:
            tests = [names[name.removeprefix("test")] for name in dict.fromkeys(args.test)]
        except KeyError as error:
            parser.error(f"Unknown test {error}. Choose from {', '.join(names)}.")
    if not tests:
        parser.error("No UI tests found.")
    runtimes = runtimes_for(models)
    if args.output:
        folder = args.output.resolve()
        folder.mkdir(parents=True, exist_ok=False)
    else:
        root = ROOT / ".build/verify-ichor"
        root.mkdir(parents=True, exist_ok=True)
        folder = Path(tempfile.mkdtemp(prefix="ios-", dir=root))
    print(f"Saving UI results in {folder}", flush=True)
    failures = []
    for index, model in enumerate(models):
        failures += verify(model, products, tests, folder, args.engines and index == 0,
                           "Release" if args.release else "Debug", runtimes[model])
    if failures:
        sys.exit("Failed iOS scenarios\n" + "\n".join(failures))
    print(f"{len(tests) * len(models) * len(products)} iOS scenarios passed. Screenshots in {folder}")


if __name__ == "__main__":
    main()

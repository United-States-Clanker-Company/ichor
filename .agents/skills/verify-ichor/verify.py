#!/usr/bin/env python3
"""Check the shared Apple package, isolated Mac windows and disposable iOS simulators."""
import argparse
import ast
import json
import os
import select
import subprocess
import sys
import time
from pathlib import Path
from tempfile import TemporaryDirectory, mkdtemp

ROOT = Path(__file__).resolve().parents[3]
APP_BUNDLE = ROOT / ".build/Ichor.app"
EVIDENCE = ROOT / ".build/verify-ichor"
sys.dont_write_bytecode = True
sys.path.insert(0, str(ROOT / "tests/ui"))
from app import App, build  # noqa: E402
from site_ import serve  # noqa: E402

STARTPAGE_RUNNER = r"""
import AppKit
import Foundation
import IchorCore
import IchorMetal
import IchorUI
import Metal
import QuartzCore

@MainActor enum VerifyStartPageRunner {
    static var started = false

    static func metalLayers(in window: NSWindow) -> [CAMetalLayer] {
        var found: [CAMetalLayer] = []
        var seen: Set<ObjectIdentifier> = []
        func walk(_ layer: CALayer) {
            let id = ObjectIdentifier(layer)
            guard seen.insert(id).inserted else { return }
            if let metal = layer as? CAMetalLayer { found.append(metal) }
            for child in layer.sublayers ?? [] { walk(child) }
        }
        if let root = window.contentView?.layer { walk(root) }
        return found
    }

    static func report(_ window: NSWindow, _ browser: Browser) -> [String: Any] {
        let ctrl = window.windowController as? BrowserWindowController
        let startPanes = ctrl?.visibleStartPaneCount ?? browser.workspace.visible.filter { $0.url == nil && $0.reader == nil }.count
        let ready = (Etching.hasVideoFrame || Etching.stillReady != nil) ? startPanes : 0
        let visible = (Etching.hasVideoFrame && Etching.isPlaying) ? startPanes : 0
        let time = Etching.currentTimeSeconds
        return [
            "hasPlayer": Etching.hasPlayer,
            "isPlaying": Etching.isPlaying,
            "metalLayerCount": metalLayers(in: window).count,
            "layerCount": startPanes,
            "readyCount": ready,
            "visibleCount": visible,
            "hasVideoFrame": Etching.hasVideoFrame,
            "framesSubmitted": MetalContext.shared.stats.framesSubmitted,
            "muted": Etching.isMuted,
            "preventsSleep": Etching.preventsDisplaySleep,
            "time": time.isFinite ? time : -1,
            "windowNumber": window.windowNumber,
        ]
    }

    static func start(_ browser: @escaping () -> Browser) {
        guard !started else { return }
        started = true
        Focus.simulate()
        Task {
            @MainActor func emit(_ phase: String, _ window: NSWindow) async {
                let data = try! JSONSerialization.data(
                    withJSONObject: ["phase": phase, "pid": getpid(), "state": report(window, browser())],
                    options: .sortedKeys
                )
                print(String(decoding: data, as: UTF8.self))
                fflush(stdout)
                await Task.detached { _ = readLine() }.value
            }

            let win = NSApp.windows.last { $0.isVisible && $0.canBecomeKey && $0.identifier != nil } ?? NSApp.windows[0]
            Focus.move(to: win)
            let deadline = ContinuousClock.now + .seconds(4)
            while ContinuousClock.now < deadline {
                let r = report(win, browser())
                if (r["isPlaying"] as? Bool) == true && (r["readyCount"] as? Int) == 1 && (r["visibleCount"] as? Int) == 1 {
                    break
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            await emit("start_initial", win)
            try? await Task.sleep(for: .milliseconds(1600))
            await emit("start_after_1600ms", win)

            _ = Commands.run("pane.right", in: browser())
            let splitDeadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < splitDeadline {
                let r = report(win, browser())
                if (r["layerCount"] as? Int) == 2 && (r["readyCount"] as? Int) == 2 && (r["visibleCount"] as? Int) == 2 {
                    break
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            await emit("split_two_startpages", win)

            _ = Commands.run("pane.close", in: browser())
            let origin = ProcessInfo.processInfo.environment["VERIFY_ORIGIN"]!
            browser().address = origin + "/"
            browser().submit()
            try? await Task.sleep(for: .milliseconds(400))
            await emit("navigated_away", win)

            browser().newTab()
            let resumeDeadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < resumeDeadline {
                let r = report(win, browser())
                if (r["isPlaying"] as? Bool) == true && (r["readyCount"] as? Int) == 1 && (r["visibleCount"] as? Int) == 1 {
                    break
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            await emit("resumed_new_tab", win)
            exit(0)
        }
    }
}
"""


def environment():
    return {k: v for k, v in os.environ.items()
            if not k.endswith("_API_KEY") and k not in {"ICHOR_HOME", "ICHOR_APP_BUNDLE", "ICHOR_ORIGIN"}}


def check_bundle():
    if not APP_BUNDLE.exists():
        raise SystemExit(f"FAIL: missing {APP_BUNDLE}; run tools/build-desktop.sh first")
    subprocess.run(["codesign", "--verify", "--deep", "--strict", str(APP_BUNDLE)], check=True)
    resources = APP_BUNDLE / "Contents/Resources"
    for rel in ("Pass.jpg", "Pass.mp4", "Mark.png", "Fonts/GrenzeGotisch.ttf"):
        path = resources / rel
        if not path.is_file() or path.stat().st_size == 0:
            raise SystemExit(f"FAIL: missing or empty resource {path}")
    helper = APP_BUNDLE / "Contents/MacOS/BloodletterReader"
    if not helper.is_file() or not os.access(helper, os.X_OK):
        raise SystemExit(f"FAIL: missing executable {helper}")


def cmd_doctor(_args):
    check_bundle()
    with TemporaryDirectory(prefix="ichor-doctor-") as scratch:
        scratch = Path(scratch)
        bundle = build(scratch)
        home = scratch / "home"
        home.mkdir()
        app = App(bundle, home)
        pid = app.process.pid
        try:
            state = app.state
            win = int(app("window"))
            titles = [t["title"] for t in state["tabs"]]
            assert state["key"] is True, f"window not key: {state}"
            assert titles == ["Start Page"], f"unexpected initial tabs: {titles}"
            assert win > 0, f"invalid window id: {win}"
            app.quit()
        finally:
            if app.process.poll() is None:
                app.kill()
        assert app.process.poll() is not None, f"trial process {pid} still running"
    print(f"doctor: ok (bundle signed, resources present, Trial.app pid {pid} ready and exited cleanly)")


def capture_window(window_id, path):
    for _ in range(4):
        if subprocess.run(["screencapture", "-x", "-o", "-l", str(window_id), str(path)], capture_output=True).returncode == 0:
            return
        time.sleep(0.3)
    raise RuntimeError(f"screencapture failed for window {window_id}")


def cmd_startpage(args):
    check_bundle()
    out = Path(args.out).resolve()
    out.mkdir(parents=True, exist_ok=True)
    site = serve()
    pid = None
    try:
        with TemporaryDirectory(prefix="ichor-startpage-") as scratch:
            scratch = Path(scratch)
            runner = scratch / "VerifyStartPageRunner.swift"
            runner.write_text(STARTPAGE_RUNNER)
            bundle = build(scratch, extra=(runner,), hook="VerifyStartPageRunner.start { delegate.active }")
            home = scratch / "home"
            home.mkdir()
            env = environment() | {"ICHOR_HOME": str(home), "VERIFY_ORIGIN": site.origin}
            # Keep diagnostics even if the child fails before the first frame.
            with (out / "stderr.log").open("w") as log:
                proc = subprocess.Popen(
                    [bundle / "Contents/MacOS/Ichor", "-ApplePersistenceIgnoreState", "YES"],
                    stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=log,
                    text=True, env=env, bufsize=1,
                )
            pid = proc.pid
            results = {}
            try:
                for _ in range(5):
                    if not select.select([proc.stdout], [], [], 20)[0]:
                        raise RuntimeError(f"Trial.app stopped responding. See {out / 'stderr.log'}")
                    line = proc.stdout.readline()
                    if not line:
                        raise RuntimeError("Trial.app exited before reporting all phases")
                    msg = json.loads(line)
                    phase = msg["phase"]
                    state = msg["state"]
                    results[phase] = state
                    capture_window(state["windowNumber"], out / f"{phase}.png")
                    proc.stdin.write("ok\n")
                    proc.stdin.flush()
                if proc.wait(10):
                    raise RuntimeError(f"Trial.app failed. See {out / 'stderr.log'}")
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait(5)
                proc.stdin.close()
                proc.stdout.close()

            s0 = results["start_initial"]
            s1 = results["start_after_1600ms"]
            sp = results["split_two_startpages"]
            nav = results["navigated_away"]
            res = results["resumed_new_tab"]

            assert s0["hasPlayer"] and s0["isPlaying"], f"not playing initially: {s0}"
            assert s0["layerCount"] == 1 and s0["readyCount"] == 1 and s0["visibleCount"] == 1, f"layer not visible: {s0}"
            assert s0["muted"] is True and s0["preventsSleep"] is False, f"bad audio/sleep policy: {s0}"
            assert s1["time"] != s0["time"] and s1["time"] > 0, f"playback time stalled: {s0['time']} -> {s1['time']}"
            assert s1["metalLayerCount"] > 0 and s1["framesSubmitted"] > s0["framesSubmitted"], "no new Metal frames"
            assert sp["layerCount"] == 2 and sp["readyCount"] == 2 and sp["visibleCount"] == 2, f"split pane failed: {sp}"
            assert nav["isPlaying"] is False and nav["layerCount"] == 0, f"did not pause on navigate: {nav}"
            assert res["isPlaying"] is True and res["readyCount"] == 1 and res["visibleCount"] == 1, f"did not resume: {res}"

            b0 = (out / "start_initial.png").read_bytes()
            b1 = (out / "start_after_1600ms.png").read_bytes()
            assert b0 != b1, "screenshots 1.6s apart were byte-identical"

            report = {
                "pid": pid,
                "phases": results,
                "screenshots": {
                    **{f"{name}.png": (out / f"{name}.png").stat().st_size for name in results},
                    "frames_differ": b0 != b1,
                },
            }
            (out / "report.json").write_text(json.dumps(report, indent=2, sort_keys=True) + "\n")
    finally:
        site.shutdown()
        site.server_close()
    print(f"startpage: ok (pid {pid} exited; evidence in {out})")


def cmd_ui(args):
    suite = ROOT / "tests/ui/test_app.py"
    cases = [node.name for node in ast.parse(suite.read_text()).body
             if isinstance(node, ast.FunctionDef) and node.name.startswith("test_")]
    if not any(args.k in case for case in cases):
        raise SystemExit(f"No Mac UI test matches {args.k!r}")
    check_bundle()
    out = Path(args.out).resolve()
    out.mkdir(parents=True, exist_ok=True)
    cmd = [sys.executable, "-B", str(suite), "--shots", str(out)]
    if args.k:
        cmd.extend(["-k", args.k])
    subprocess.run(cmd, check=True, env=environment())
    print(f"ui: ok (evidence in {out})")


def cmd_apple(args):
    check_bundle()
    if args.out:
        out = args.out
        out.mkdir(parents=True, exist_ok=False)
    else:
        EVIDENCE.mkdir(parents=True, exist_ok=True)
        out = Path(mkdtemp(prefix="apple-", dir=EVIDENCE))
    log = out / "swift.log"
    print(f"Running the Apple package tests. See {log}", flush=True)
    with log.open("x") as output:
        subprocess.run(["swift", "test", "--package-path", "apple", "-j", "3"], check=True,
                       env=environment() | {"ICHOR_APP_BUNDLE": str(APP_BUNDLE)},
                       stdout=output, stderr=subprocess.STDOUT)
    print(f"apple: ok (test log in {log})")


def cmd_ios(args):
    # run.py owns the fixture, disposable simulators, result bundles and cleanup.
    cmd = [sys.executable, "-B", "tests/ios/run.py", "--product", args.product]
    for model in args.device:
        cmd.extend(["--device", model])
    for test in args.test:
        cmd.extend(["--test", test])
    for flag in ("matrix", "engines", "release"):
        if getattr(args, flag):
            cmd.append("--" + flag)
    if args.out:
        cmd.extend(["--output", str(args.out)])
    subprocess.run(cmd, check=True, env=environment())


def new_directory(value):
    path = Path(value)
    if path.exists() or path.is_symlink():
        raise argparse.ArgumentTypeError(f"Choose a new output directory. {path} already exists.")
    return path.resolve()


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    sub = parser.add_subparsers(dest="cmd", required=True)
    sub.add_parser("doctor", help="Verify signed bundle and clean isolated Trial.app startup")
    sp = sub.add_parser("startpage", help="Prove Start Page animation, split pane, pause, and resume")
    sp.add_argument("--out", required=True, help="Evidence output directory")
    ui = sub.add_parser("ui", help="Run targeted tests/ui/test_app.py cases with screenshots")
    ui.add_argument("-k", default="", help="Substring filter for test_app.py cases")
    ui.add_argument("--out", required=True, help="Evidence output directory")
    apple = sub.add_parser("apple", help="Run shared Swift tests with the signed Mac bundle's helper")
    apple.add_argument("--out", type=new_directory, help="New directory for swift.log")
    ios = sub.add_parser("ios", allow_abbrev=False, help="Run iOS UI tests on disposable simulators")
    ios.add_argument("--product", choices=("standard", "experimental", "both"), default="both")
    size = ios.add_mutually_exclusive_group()
    size.add_argument("--device", choices=("compact", "phone", "large", "tablet"), action="append",
                      default=[], help="Simulator size, repeatable (default phone)")
    size.add_argument("--matrix", action="store_true", help="All four simulator sizes")
    ios.add_argument("--test", action="append", default=[], help="UI test method, repeatable (default all)")
    ios.add_argument("--engines", action="store_true", help="Also check the Share inbox, transport parity and WebKit on the first simulator")
    ios.add_argument("--release", action="store_true", help="Use optimized simulator builds")
    ios.add_argument("--out", type=new_directory, help="New directory for logs, screenshots and XCTest results")
    args = parser.parse_args()
    if Path.cwd() != ROOT:
        parser.error("Run from the repository root.")
    if not __debug__:
        parser.error("Enable Python assertions for verification.")
    {"doctor": cmd_doctor, "startpage": cmd_startpage, "ui": cmd_ui,
     "apple": cmd_apple, "ios": cmd_ios}[args.cmd](args)


if __name__ == "__main__":
    main()

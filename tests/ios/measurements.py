"""Report simulator host timings. Metal submission and scroll callbacks are
separate from physical display time. Never infer battery or hardware FPS here."""
import json
import math
from pathlib import Path
import shutil
import statistics


def distribution(values):
    values = sorted(values)
    if not values:
        return {"count": 0}
    return {"count": len(values), "p50": round(statistics.median(values), 3),
            "p95": round(values[math.ceil(len(values) * .95) - 1], 3), "max": round(max(values), 3)}


def continuous(times):
    # Separate gestures and pauses. Include all gaps up to 150 ms.
    gaps = [b - a for a, b in zip(times, times[1:])]
    return {**distribution(gap for gap in gaps if 0 < gap <= 150),
            "excluded": distribution(gap for gap in gaps if gap <= 0 or gap > 150)}


def summarize(samples):
    points = samples["points"]
    frames = samples["frames"]
    ink = [frame for frame in frames if frame["layer"] == "DocumentView"]
    starts = [frame for frame in frames if frame["layer"] == "StartPage" and frame["time"] >= samples["etching"]]
    full = next(frame for frame in starts if frame["time"] >= samples.get("fullArtwork", samples["etching"]))
    reader = next(p["phase"] for p in points if p["event"] == "reader")
    ready = next(p for p in points if p["event"] == "rest" and p["phase"] == reader)
    warmed = ready["time"]
    background = next(p["time"] for p in points if p["event"] == "background")
    gestures = [frame for frame in ink if warmed < frame["time"] < background]
    drags = [p["time"] for p in points if p["event"] == "drag" and p["phase"] == reader]
    sizes = [key for key in ("resident", "footprint", "metal", "allocated", "buffers", "textures") if key in points[0]]
    result = {
        "launchCheckpointsMs": samples.get("launch", {}),
        "metalSetupMs": samples.get("metalSetup", {}),
        "failedSubmissions": samples["failedSubmissions"],
        "firstArtworkCostsMs": {key: starts[0][key] for key in ("composition", "drawable", "inFlight", "encode", "total")},
        "launchToArtworkSubmissionMs": round(starts[0]["time"], 3),
        "launchToFullArtworkSubmissionMs": round(full["time"], 3),
        "launchToArtworkGPUEndMs": starts[0].get("gpuEnd"),
        "layoutAndGeometryMs": distribution(samples["layout"]),
        "webScrollCallbackIntervalMs": continuous(samples["webScroll"]),
        "documentSubmissionIntervalMs": continuous([frame["time"] for frame in ink]),
        "documentDrawMs": distribution(frame["total"] for frame in ink),
        "documentEncodeMs": distribution(frame["encode"] for frame in ink),
        "documentGpuMs": distribution(frame["gpu"] for frame in ink if "gpu" in frame),
        "warmReaderScroll": {
            "frames": len(gestures),
            "layouts": sum(p["event"] == "layout" and warmed < p["time"] < background for p in points),
            "drags": len(drags),
            "additionalUploads": gestures[-1]["uploads"] - ready["uploads"] if gestures else None,
            "submissionIntervalMs": continuous([frame["time"] for frame in gestures]),
            "componentsMs": {key: distribution(frame[key] for frame in gestures)
                             for key in ("composition", "inFlight", "drawable", "encode")},
            "drawMs": distribution(frame["total"] for frame in gestures),
        },
        "artworkSubmissionIntervalMs": continuous([frame["time"] for frame in starts]),
        "firstFrameBySurfaceMs": {},
        "peakSampledBytes": {key: max(point[key] for point in points) for key in sizes},
        "idle": [], "background": [], "layouts": [], "transitions": [],
    }
    for frame in frames:
        result["firstFrameBySurfaceMs"].setdefault(frame["layer"], round(frame["time"], 3))
    for index, point in enumerate(points):
        event = point["event"]
        if event == "layout":
            result["layouts"].append({key: point[key] for key in ("time", "uploads", "footprint", "metal")})
        if event in ("panel", "address"):
            destination = "PanelHeading" if event == "panel" else "AddressEditor"
            draw = next((f for f in frames if f["layer"] == destination and f["time"] >= point["time"]), None)
            if draw:
                result["transitions"].append({"surface": destination, "firstSubmissionMs": round(draw["time"] - point["time"], 3)})
        if index == 0:
            continue
        before = points[index-1]
        if before["event"] == "settled" and event == "rest" and before["sample"] == point["sample"] and before["phase"] == point["phase"]:
            elapsed = point["time"] - before["time"]
            result["idle"].append({"ms": round(elapsed), "frames": point["frames"] - before["frames"],
                                   "uploads": point["uploads"] - before["uploads"],
                                   "cpuPercentOneCore": round(100 * (point["cpu"] - before["cpu"]) / elapsed, 2)})
        if before["event"] == "background" and event == "postSweep":
            result["background"].append({key: [before[key], point[key]] for key in sizes})
    return result


def verify_artwork_release(samples):
    if not any(point["artworkTextures"] for point in samples["points"]):
        raise RuntimeError("No artwork textures observed on Start")
    retained = [(point["event"], point["artworkTextures"]) for point in samples["points"]
                if point["event"] in ("rest", "postSweep") and (point["artworkTextures"] or point["hasArtwork"])]
    if retained:
        raise RuntimeError(f"Artwork survived dismissal of Start: {retained}")


def artwork(root, folder):
    data = folder / "timings.json"
    shutil.copyfile(root / "IchorMetrics.json", data)
    samples = json.loads(data.read_text())
    verify_artwork_release(samples)
    points = samples["points"]
    # A provisional surface and the later WebKit commit each emit "live".
    # Validate actual transitions, including the foreground return to Start.
    transitions = []
    for point in points:
        if point["event"] in ("start", "live") and (not transitions or point["event"] != transitions[-1]["event"]):
            transitions.append(point)
    settled = [point for point in points if point["event"] == "rest"]
    swept = [point for point in points if point["event"] == "postSweep"]
    if [point["event"] for point in transitions] != ["start", "live"] * 4 or len(settled) < 3 or len(swept) < 2:
        raise RuntimeError("Expected three trips through Start and two background transitions")
    frames = [frame["time"] for frame in samples["frames"] if frame["layer"] == "StartPage"]
    for start, end in zip(transitions[::2], transitions[1::2]):
        if not any(start["time"] < frame < end["time"] for frame in frames):
            raise RuntimeError("No artwork presentation on return to Start")
    resume = next((point for point in points if point["event"] == "active" and point["time"] > swept[0]["time"]), None)
    if not resume or not any(resume["time"] < frame < transitions[5]["time"] for frame in frames):
        raise RuntimeError("No artwork presentation on foregrounding Start")
    playback = [frame - transitions[2]["time"] for frame in frames if transitions[2]["time"] < frame < transitions[3]["time"]]
    if not any(1000 < time < 8500 for time in playback) or not any(time > 10000 for time in playback):
        raise RuntimeError("Expected Etching to animate through a full loop")
    report = {"submissionIntervalMs": continuous([time for time in playback if time > 1000]),
              "nearLoopMs": distribution(b - a for a, b in zip(playback, playback[1:]) if a < 10000 and b > 8500)}
    (folder / "artwork.json").write_text(json.dumps(report, indent=2))


def collect(root, folder, capture):
    data = Path(folder) / "timings.json"
    shutil.copyfile(root / "IchorMetrics.json", data)
    if capture:
        shutil.copytree(root / "Document.gputrace", folder / "Document.gputrace")
    samples = json.loads(data.read_text())
    result = summarize(samples)
    (folder / "summary.json").write_text(json.dumps(result, indent=2))
    print(json.dumps(result, separators=(",", ":")), flush=True)
    if "fullArtwork" not in samples:
        raise RuntimeError("Start never advanced beyond the small launch preview")
    verify_artwork_release(samples)
    if len(result["idle"]) < 3 or not any(item["frames"] == 0 and item["uploads"] == 0 for item in result["idle"]):
        raise RuntimeError("No stable idle interval")
    if len(result["background"]) < 3:
        raise RuntimeError("Missing background transitions")
    if result["layoutAndGeometryMs"]["count"] < 5 or result["documentDrawMs"]["count"] < 15:
        raise RuntimeError("Expected repeated Reader layout and drawing")
    scroll = result["warmReaderScroll"]
    if scroll["frames"] < 15 or scroll["drags"] < 8 or scroll["layouts"] or scroll["additionalUploads"] != 0:
        raise RuntimeError(f"Reader did not reuse layout and glyphs while scrolling: {scroll}")
    if len([item for item in result["idle"] if item["frames"] == item["uploads"] == 0]) < 3:
        raise RuntimeError("Expected three idle windows without GPU submissions or uploads")


def collection(root, folder):
    """The test opens a 1,001-tab workspace, drags and activates a resting tab."""
    data = folder / "timings.json"
    shutil.copyfile(root / "IchorMetrics.json", data)
    samples = json.loads(data.read_text())
    points = [p for p in samples["points"] if p["event"].startswith("tabs.")]
    drags = [p["time"] for p in points if p["event"] == "tabs.drag"]
    if not drags or len(samples["listScroll"]) < 10:
        raise RuntimeError("Missing tab list gestures")
    start, end = drags[0], max(points[-1]["time"], drags[-1])
    # Stop before filtering and activating a tab.
    ticks = [t for t in samples["listScroll"] if start <= t <= end]
    frames = [f for f in samples["frames"] if start <= f["time"] <= end and f["layer"] in ("MetalList", "RowCanvas")]
    result = {
        "drags": len(drags),
        "listScrollCallbackIntervalMs": continuous(ticks),
        "seconds": round((end - start) / 1000, 3),
        "submissions": len(frames),
        "failedSubmissions": samples["failedSubmissions"],
        "listWorkMs": round(sum(f["total"] for f in frames), 3),
        "listDrawMs": distribution(f["total"] for f in frames),
        "listComposeMs": distribution(f["composition"] for f in frames),
        "cpuMs": round(points[-1]["cpu"] - points[0]["cpu"], 1),
        "uploads": points[-1]["uploads"] - points[0]["uploads"],
        "peakSampledBytes": {key: max(p[key] for p in points) for key in ("resident", "footprint", "buffers", "textures")},
    }
    (folder / "summary.json").write_text(json.dumps(result, indent=2))
    print(json.dumps(result, separators=(",", ":")), flush=True)



def toolbar(root, folder):
    """Measure the app's Metal work while the native scroll view moves."""
    data = folder / "timings.json"
    shutil.copyfile(root / "IchorMetrics.json", data)
    samples = json.loads(data.read_text())
    events = [p for p in samples["points"] if p["event"] in ("contract", "expand")]
    if len(events) < 6:
        raise RuntimeError(f"Missing toolbar transitions: {len(events)}")
    start = events[0]["time"]
    inactive = next(p["time"] for p in samples["points"] if p["event"] == "inactive" and p["time"] > events[-1]["time"])
    bars = [frame for frame in samples["frames"] if frame["layer"] == "Toolbar" and start <= frame["time"] < inactive]
    ticks = [t for t in samples["webScroll"] if start <= t < inactive]
    groups = []
    for i, event in enumerate(events):
        end = events[i + 1]["time"] if i + 1 < len(events) else inactive
        frames = [frame for frame in bars if event["time"] <= frame["time"] < end]
        if not frames:
            raise RuntimeError("No toolbar frame after " + event["event"])
        groups.append({
            "action": event["event"],
            "count": len(frames),
            "firstMs": round(frames[0]["time"] - event["time"], 3),
            "lastMs": round(frames[-1]["time"] - event["time"], 3),
            "workMs": round(sum(frame["total"] for frame in frames), 3),
            "intervalMs": continuous([frame["time"] for frame in frames]),
        })
    result = {
        "transitions": groups,
        "webScrollCallbackIntervalMs": continuous(ticks),
        "toolbarDrawMs": distribution(frame["total"] for frame in bars),
        "toolbarGpuMs": distribution(frame["gpu"] for frame in bars if "gpu" in frame),
        "failedSubmissions": samples["failedSubmissions"],
        "restSubmissions": sum(frame["time"] > inactive - 1000 for frame in bars),
    }
    (folder / "summary.json").write_text(json.dumps(result, indent=2))
    if result["restSubmissions"]:
        raise RuntimeError("Toolbar kept rendering after the last scroll")

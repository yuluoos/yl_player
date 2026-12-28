"""Recompute iPhone VOD quality, switch positions and origin bytes from captured traces."""
import gzip
import hashlib
import json
from pathlib import Path
import re
from statistics import median

folder = Path(__file__).resolve().parent
windows = {
    "cycle": [11000, 19000, 43000, 51000],
    "offset": [9500, 17250, 41500, 49250],
    "steady": [11000, 19000],
    "back": [11000, 19000, 44350, 51350],
    "clock": [12350, 19350],
    "tail": [],
    "shift": [9500, 17250],
    "weak": [11000, 19000],
    "pulse": [29000, 37000],
    "skew": [27500, 35250],
}
long_runs = ("cycle", "offset", "steady", "back")
controls = ("pulse", "skew")


def duplicate_bytes(intervals):
    end = repeated = 0
    for start, stop in sorted(intervals):
        repeated += max(0, min(end, stop) - start)
        end = max(stop, end)
    return repeated


def measure(run):
    events, requests = run["events"], run["requests"]
    last = events[-1]
    mode = requests[0]["profile"]
    duration = 80000 if mode in long_runs + controls else 40000
    assert last["event"] == "end" and last["s"] == "completed" and abs(last["p"] - duration) < 200
    assert all(e["error"] is None for e in events)
    cuts = windows[mode]
    if mode == "tail":
        trigger = min(r["startMs"] for r in requests if r["asset"] == "network-period-7/chunk-2-00005.m4s")
        cuts = [trigger, trigger + 7000]
    switches = []
    high = high_wall = second = 0
    for a, b in zip(events, events[1:]):
        if not a["frame"] or a["w"] not in (320, 640):
            continue
        if not switches or switches[-1][1] != a["w"]:
            switches.append([a["p"], int(a["w"])])
        if a["w"] == 640:
            high += b["p"] - a["p"]
            if a["s"] == "playing":
                high_wall += b["t"] - a["t"]
            second += max(40000, b["p"]) - max(40000, a["p"])
    assert switches and switches[0][0] < 250
    assert all(a["t"] <= b["t"] for a, b in zip(events, events[1:]))
    slots = [set(), set()]
    segments = [{}, {}, {}]
    surplus = [0, 0]
    shown = [next(w for p, w in reversed(switches) if p <= t) for t in range(500, duration, 1000)]
    for r in requests:
        assert r["profile"] == mode and r["ifRange"] is None
        match = re.fullmatch(r"network-period-(\d+)/chunk-([012])-(\d+)\.m4s", r["asset"])
        if match and r["bodyBytesWritten"]:
            period, track, index = map(int, match.groups())
            start = r["rangeStart"]
            segments[track].setdefault(r["asset"], []).append((start, start + r["bodyBytesWritten"]))
            if track < 2:
                slot = 4 * period + index - 1
                slots[track].add(slot)
                if shown[slot] != (320, 640)[track]:
                    surplus[track] += r["bodyBytesWritten"]
    repeated = [sum(map(duplicate_bytes, group.values())) for group in segments]
    cross = sorted(slots[0] & slots[1])
    disconnected = [r for r in requests if r["outcome"] == "disconnected"]
    failures = [r["startMs"] for r in requests if r["outcome"] == "headerless"]
    assert bool(failures) == (mode in controls)
    masters = [r["startMs"] for r in requests if r["asset"] == "direct-master.m3u8"]
    return dict(masters=masters, pauses=[e["t"] for e in events if e["s"] == "paused"],
                lowSurplus=surplus[0], highSurplus=surplus[1], profile=mode, headerless=failures,
                total=sum(r["bodyBytesWritten"] for r in requests),
                videoRepeat=repeated[0] + repeated[1], audioRepeat=repeated[2],
                cross=len(cross), overlapSlots=cross, switches=switches,
                first=next(e["t"] for e in events if e["event"] == "first"),
                firstHighRequest=min(r["startMs"] for r in requests if "/chunk-1-" in r["asset"]),
                highMs=high, secondHighMs=second, highWallMs=high_wall,
                n=last["n"], ms=last["ms"], cuts=cuts,
                hits=[sum(t <= r["endMs"] < t + 1200 for r in disconnected) for t in cuts])


def summarize(rows):
    result = {key: sum(r[key] for r in rows) for key in
              ("total", "lowSurplus", "highSurplus", "videoRepeat", "audioRepeat", "cross", "highMs", "secondHighMs", "highWallMs", "n", "ms")}
    return dict(result, runs=len(rows), first=median(r["first"] for r in rows),
                firstHighRequest=median(r["firstHighRequest"] for r in rows))


def results(runs):
    rows = {name: measure(run) for name, run in runs.items()}
    groups = {}
    for version in ("base", "final"):
        items = [row for name, row in rows.items() if name.startswith(version + "-") and not name.endswith(("-341", "-342"))]
        assert [r["profile"] for r in items] == list(windows)
        for label, modes in (("long", long_runs), ("short", ("clock", "tail", "shift", "weak")), ("control", controls)):
            groups[version + "-" + label] = summarize([r for r in items if r["profile"] in modes])
        repeat = [row for name, row in rows.items() if name.startswith(version + "-") and name.endswith(("-341", "-342"))]
        assert [r["profile"] for r in repeat] == ["cycle", "offset"]
        groups[version + "-repeat"] = summarize(repeat)
    pairs = [(row, rows["final-" + name[5:]]) for name, row in rows.items() if name.startswith("base-")]
    assert len(rows) == 24 and len(pairs) == 12
    for a, b in pairs:
        assert a["profile"] == b["profile"]
        assert all(a["hits"]) and all(b["hits"])

    def sequence(r):
        return [(round(p / 1000), w) for p, w in r["switches"]]
    for label, selected in (
        ("all", pairs),
        ("singleMaster", [(a, b) for a, b in pairs if len(a["masters"]) == len(b["masters"]) == 1]),
        ("sameStart", [(a, b) for a, b in pairs if a["switches"][0][1] == b["switches"][0][1]]),
        ("sameQuality", [(a, b) for a, b in pairs if sequence(a) == sequence(b)]),
    ):
        for i, version in enumerate(("base", "final")):
            if selected:
                groups[version + "-" + label] = summarize([pair[i] for pair in selected])
    return dict(rows=rows, groups=groups)


if __name__ == "__main__":
    native = json.loads((folder / "native.json").read_text())
    assert native["base"] == "8c16d53f"
    assert native["probe"] == hashlib.sha256((folder / "probe.dart.template").read_bytes()).hexdigest()
    assert native["pulseProbe"] == hashlib.sha256((folder / "pulse.dart.template").read_bytes()).hexdigest()
    assert native["wallClock"]["passed"]
    assert native["wallClock"]["patch"] == hashlib.sha256((folder / "wall-clock.patch").read_bytes()).hexdigest()
    for build in native["builds"].values():
        assert build["video"] == build["audio"] == ["http://127.0.0.1:49381"]
    for platform in ("ios", "mac"):
        suite = native[platform]
        assert suite["succeeded"] and len(suite["cases"]) == {"ios": 224, "mac": 378}[platform]
        assert all(c[2] == "passed" for c in suite["cases"])
        print(platform, len(suite["cases"]))
    assert any("HighPacingResumes" in c[1] for c in native["ios"]["cases"])
    with gzip.open(folder / "observations.json.gz", "rt") as source:
        output = results(json.load(source))
    assert output == json.loads((folder / "results.json").read_text())
    for name, group in output["groups"].items():
        print(name, group)

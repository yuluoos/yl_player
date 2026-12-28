"""Recompute iPhone VOD quality, switch positions and origin bytes from captured traces."""
import gzip
import hashlib
import json
from pathlib import Path
import re
from statistics import median

folder = Path(__file__).resolve().parent
windows = {
    "early": [9500, 17250, 41500, 49250],
    "late": [11000, 19000, 43000, 51000],
    "pulse": [29000, 37000],
    "offset": [9500, 17250, 41500, 49250],
    "cycle": [11000, 19000, 43000, 51000],
    "tail": [],
    "weak": [11000, 19000],
    "skew": [27500, 35250],
    "burst": [],
    "long": [],
}
long_runs = ("early", "late", "offset", "cycle")
controls = ("pulse", "skew", "burst", "long")


def duplicate_bytes(intervals):
    end = repeated = 0
    for start, stop in sorted(intervals):
        repeated += max(0, min(end, stop) - start)
        end = max(stop, end)
    return repeated


def missing_bytes(intervals):
    """Holes preceding a recorded suffix. Report separately from measured bytes."""
    end = missing = 0
    for start, stop in sorted(intervals):
        missing += max(0, start - end)
        end = max(stop, end)
    return missing


def measure(run):
    events, requests = run["events"], run["requests"]
    last = events[-1]
    mode = requests[0]["profile"]
    duration = 80000 if mode in long_runs + controls else 40000
    assert last["event"] == "end" and last["s"] == "completed" and abs(last["p"] - duration) < 200
    assert all(e["error"] is None for e in events)
    if "written" in run:
        assert sum(r["bodyBytesWritten"] for r in requests) == run["written"]
    cuts = windows[mode]
    if mode == "tail":
        trigger = min(r["startMs"] for r in requests if r["asset"] == "network-period-7/chunk-2-00005.m4s")
        cuts = [trigger, trigger + 7000]
    if mode in ("burst", "long"):
        for target, size in (("network-period-11/chunk-0-00003.m4s", 10240), ("network-period-12/chunk-0-00001.m4s", 1024)):
            match = [r["endMs"] for r in requests if r["asset"] == target and r["outcome"] == "disconnected"
                     and r["bodyBytesWritten"] == size and r["rangeStart"] == 0]
            cuts = cuts + match[:1]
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
    init_segments = [{}, {}, {}]
    surplus = [0, 0]
    shown = [next(w for p, w in reversed(switches) if p <= t) for t in range(500, duration, 1000)]
    for r in requests:
        assert r["profile"] == mode and r["ifRange"] is None
        init = re.fullmatch(r"network-period-\d+/init-([012])\.m4s", r["asset"])
        if init and r["bodyBytesWritten"]:
            start = r["rangeStart"]
            init_segments[int(init[1])].setdefault(r["asset"], []).append((start, start + r["bodyBytesWritten"]))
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
    repeated_init = [sum(map(duplicate_bytes, group.values())) for group in init_segments]
    missing = {name: missing_bytes(intervals) for group in segments for name, intervals in group.items()
               if missing_bytes(intervals)}
    cross = sorted(slots[0] & slots[1])
    disconnected = [r for r in requests if r["outcome"] == "disconnected"]
    failures = [r["startMs"] for r in requests if r["outcome"] == "headerless"]
    assert bool(failures) == (mode in controls)
    masters = [r["startMs"] for r in requests if r["asset"] == "direct-master.m3u8"]
    suspension = [e["t"] for e in events if e["event"] in ("suspend", "resume")]
    assert len(suspension) == (2 if mode in ("early", "late") else 0)
    notifications = run["notifications"]
    if suspension:
        assert notifications[-2:] == ["UIApplicationDidEnterBackgroundNotification", "UIApplicationWillEnterForegroundNotification"]
    suffixes = [r["asset"] for r in requests if r["status"] == 206 and r["rangeStart"] > 0]
    fetched_after_resume = [
        r["asset"] for r in requests if r["asset"] in suffixes and r["bodyBytesWritten"]
        and r["rangeStart"] == 0 and any(s["asset"] == r["asset"] and s["status"] == 206
                                        and s["outcome"] == "complete" and s["endMs"] <= r["startMs"] for s in requests)
    ]
    return dict(suspension=suspension, notifications=notifications, masters=masters, suffixes=suffixes,
                reopened=fetched_after_resume, pauses=[e["t"] for e in events if e["s"] == "paused"],
                lowSurplus=surplus[0], highSurplus=surplus[1], profile=mode, headerless=failures,
                gaps=missing, gapBytes=sum(missing.values()),
                pendingBytes=sum(r["bodyBytesWritten"] for r in requests if r["outcome"] == "pending"),
                total=sum(r["bodyBytesWritten"] for r in requests),
                videoRepeat=repeated[0] + repeated[1], audioRepeat=repeated[2],
                videoInitRepeat=sum(repeated_init[:2]), audioInitRepeat=repeated_init[2],
                cross=len(cross), overlapSlots=cross, switches=switches,
                first=next(e["t"] for e in events if e["event"] == "first"),
                firstHighRequest=min(r["startMs"] for r in requests if "/chunk-1-" in r["asset"]),
                highMs=high, secondHighMs=second, highWallMs=high_wall,
                n=last["n"], ms=last["ms"], cuts=cuts,
                hits=[sum(t <= r["endMs"] < t + (1900 if mode == "long" else 1200) for r in disconnected) for t in cuts])


def summarize(rows):
    totals = ("total", "pendingBytes", "gapBytes", "audioInitRepeat", "videoInitRepeat", "lowSurplus", "highSurplus",
              "videoRepeat", "audioRepeat", "cross", "highMs", "secondHighMs", "highWallMs", "n", "ms")
    result = {key: sum(r[key] for r in rows) for key in totals}
    return dict(result, runs=len(rows), first=median(r["first"] for r in rows),
                firstHighRequest=median(r["firstHighRequest"] for r in rows))


def results(runs):
    rows = {name: measure(run) for name, run in runs.items()}
    groups = {}
    pairs = [(row, rows["final-" + name[5:]]) for name, row in rows.items() if name.startswith("base-")]
    assert [a["profile"] for a, _ in pairs] == list(windows)[:8] + ["burst", "burst", "long", "long"]
    for a, b in pairs:
        assert a["profile"] == b["profile"]
        assert len(a["cuts"]) == len(b["cuts"]) == (4 if a["profile"] in long_runs else 2)
        assert all(a["hits"]) and all(b["hits"])

    def sequence(r):
        return [(round(p / 1000), w) for p, w in r["switches"]]
    for label, selected in (
        ("all", pairs),
        ("interrupt", [(a, b) for a, b in pairs if a["suspension"]]),
        ("network", [(a, b) for a, b in pairs if not a["suspension"] and a["profile"] not in ("burst", "long")]),
        ("burst", [(a, b) for a, b in pairs if a["profile"] in ("burst", "long")]),
        ("sameQuality", [(a, b) for a, b in pairs if sequence(a) == sequence(b)]),
    ):
        for i, version in enumerate(("base", "final")):
            if selected:
                groups[version + "-" + label] = summarize([pair[i] for pair in selected])
    for tag in ("countedBase", "counted"):
        samples = [r for name, r in rows.items() if name.startswith(tag + "-")]
        assert [r["profile"] for r in samples] == ["burst", "long"]
        assert all(len(r["hits"]) == 2 and all(r["hits"]) for r in samples)
        groups[tag] = summarize(samples)
    # The final probe records writes before flush, including unfinished
    # sockets. Keep this cohort separate from terminal request logs.
    keys = [key[11:] for key in rows if key.startswith("ledgerBase-")]
    matched = [(rows["ledgerBase-" + k], rows["ledger-" + k]) for k in keys]
    assert [a["profile"] for a, b in matched] == ["burst", "early", "late", "long", "offset", "tail"]
    for key, (a, b) in zip(keys, matched):
        assert all("written" in runs[tag + key] for tag in ("ledgerBase-", "ledger-"))
        assert a["profile"] == b["profile"]
        assert len(a["hits"]) == len(b["hits"]) == (4 if a["profile"] in long_runs else 2)
        # Fixed windows can occur while AVPlayer has no outstanding request.
        # Preserve the planned schedule and the observed counts separately.
        if a["profile"] in ("burst", "long"):
            assert all(a["hits"]) and all(b["hits"])
        else:
            assert any(a["hits"]) and any(b["hits"])
    for label, selected in (
        ("all", matched),
        ("interrupt", [(a, b) for a, b in matched if a["suspension"]]),
        ("network", [(a, b) for a, b in matched if not a["suspension"]]),
        ("sameQuality", [(a, b) for a, b in matched if sequence(a) == sequence(b)]),
    ):
        if selected:
            for i, version in enumerate(("ledgerBase", "ledger")):
                groups[version + "-" + label] = summarize([pair[i] for pair in selected])
    # Compare each baseline once, using the first long run by test order.
    # The second long run is a repeat and remains visible separately.
    final = {}
    for name, row in rows.items():
        if not name.startswith("grace-"):
            continue
        assert "written" in runs[name]
        assert len(row["hits"]) == (4 if row["profile"] in long_runs else 2)
        assert any(row["hits"])
        if row["profile"] in ("burst", "long"):
            assert all(row["hits"])
        final.setdefault(row["profile"], row)
    updated = [(a, final[a["profile"]]) for a, _ in matched]
    for label, selected in (
        ("all", updated),
        ("interrupt", [(a, b) for a, b in updated if a["suspension"]]),
        ("network", [(a, b) for a, b in updated if not a["suspension"]]),
        ("sameQuality", [(a, b) for a, b in updated if sequence(a) == sequence(b)]),
    ):
        if selected:
            for i, version in enumerate(("original", "grace")):
                groups[version + "-" + label] = summarize([pair[i] for pair in selected])
    return dict(rows=rows, groups=groups)


if __name__ == "__main__":
    native = json.loads((folder / "native.json").read_text())
    assert native["base"] == "b84ee234"
    for path, digest in native["probe"].items():
        assert hashlib.sha256((folder / path).read_bytes()).hexdigest() == digest
    for build in native["builds"].values():
        assert build["video"] == build["audio"] == ["http://127.0.0.1:49381"]
    for platform in ("ios", "mac"):
        suite = native[platform]
        assert suite["succeeded"] and suite["cases"] and all(c[2] == "passed" for c in suite["cases"])
        print(platform, len(suite["cases"]))
    assert any("BriefBackground" in c[1] for c in native["ios"]["cases"])
    with gzip.open(folder / "observations.json.gz", "rt") as source:
        output = results(json.load(source))
    assert output == json.loads((folder / "results.json").read_text())
    assert len(output["rows"]) == 55
    diagnostics = json.loads((folder / "diagnostics.json").read_text())
    tail = [r for r in diagnostics["diag24-i-tailx46000-370"]
            if r["asset"] == "network-period-7/chunk-2-00005.m4s"]
    hold = next(r["ms"] for r in tail if r["action"] == "HOLD")
    join = next(r["ms"] for r in tail if r.get("wasWaiting"))
    assert join - hold == 863
    for name, group in output["groups"].items():
        print(name, group)

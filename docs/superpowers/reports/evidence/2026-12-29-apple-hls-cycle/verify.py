"""Recompute iPhone VOD quality, switch positions and origin bytes from captured traces."""
import gzip
import hashlib
import json
from pathlib import Path
import re
from statistics import median

folder = Path(__file__).resolve().parent
windows = {
    "pulse": [29000, 37000],
    "offset": [9500, 17250, 41500, 49250],
    "cycle": [11000, 19000, 43000, 51000],
    "skew": [27500, 35250],
}
windows.update(early=windows["offset"], late=windows["cycle"])
long_runs = ("offset", "cycle", "early", "late")
controls = ("pulse", "skew")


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
    duration = 80000
    assert last["event"] == "end" and last["s"] == "completed" and abs(last["p"] - duration) < 200
    assert all(e["error"] is None for e in events)
    assert sum(r["bodyBytesWritten"] for r in requests) == run["written"]
    cuts = windows[mode]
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
    traffic = {}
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
                traffic.setdefault(slot, [0, 0])[track] += r["bodyBytesWritten"]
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
    notifications = [e for e in events if e["event"] in ("suspend", "resume")]
    if mode in ("early", "late"):
        assert [e["event"] for e in notifications] == ["suspend", "resume"]
        assert run["lifecycle"][-2:] == ["UIApplicationDidEnterBackgroundNotification",
                                    "UIApplicationWillEnterForegroundNotification"]
    else:
        assert not notifications
    suffixes = [r["asset"] for r in requests if r["status"] == 206 and r["rangeStart"] > 0]
    fetched_after_resume = [
        r["asset"] for r in requests if r["asset"] in suffixes and r["bodyBytesWritten"]
        and r["rangeStart"] == 0 and any(s["asset"] == r["asset"] and s["status"] == 206
                                        and s["outcome"] == "complete" and s["endMs"] <= r["startMs"] for s in requests)
    ]
    overlap = [dict(asset=name, repeated=duplicate_bytes(intervals), intervals=[list(p) for p in sorted(intervals)])
               for group in segments for name, intervals in group.items() if duplicate_bytes(intervals)]
    recovery = [r["startMs"] for r in requests if r["startMs"] > 24000 and "/chunk-1-" in r["asset"]
                and r["bodyBytesWritten"] and mode in long_runs]
    # The player can refetch an entire previous segment, or reopen
    # after a partial send. Count intersections with earlier writes
    # to each identical video URI in request order, including pending.
    high_requests = {}
    for r in sorted(requests, key=lambda r: r["startMs"]):
        if "/chunk-1-" in r["asset"] and r["bodyBytesWritten"]:
            high_requests.setdefault(r["asset"], []).append(r)
    full_repeats = prefix_repeats = concurrent = refetches = refetched = 0
    tail_repeat = 0
    for group in high_requests.values():
        intervals = []
        full_end = None
        for r in group:
            start = r["rangeStart"]
            interval = (start, start + r["bodyBytesWritten"])
            overlap_bytes = duplicate_bytes(intervals + [interval]) - duplicate_bytes(intervals)
            full = r["outcome"] == "complete" and r["status"] == 200 and start == 0
            # Count only overlap with a previously written prefix.
            # A 206 completing a second full download is accounted
            # separately from overlap at the end of the original GET.
            if start > 0:
                if intervals:
                    tail_repeat += duplicate_bytes([intervals[-1], interval])
            if full_end is None:
                prefix_repeats += overlap_bytes
            elif full_end > r["startMs"]:
                # The first GET was still writing when the second started.
                concurrent += overlap_bytes
            else:
                full_repeats += overlap_bytes
                if full and overlap_bytes == r["bodyBytesWritten"]:
                    refetches += 1
                    refetched += overlap_bytes
            intervals.append(interval)
            if full:
                full_end = min(full_end, r["endMs"]) if full_end is not None else r["endMs"]
    assert tail_repeat <= repeated[1]
    assert full_repeats + prefix_repeats + concurrent == repeated[1]
    down = next((p for p, w in switches[1:] if w == 320), None)
    first_high = min(r["startMs"] for r in requests if "/chunk-1-" in r["asset"])
    next_low = min((r["startMs"] for r in requests if "/chunk-0-" in r["asset"]
                    and r["startMs"] > first_high), default=None)
    both = {str(i): traffic[i] for i in cross}
    unused = sum(traffic[i][int(shown[i] == 320)] for i in cross)
    after_cut = []
    for cut in cuts:
        candidates = [r for r in disconnected if cut <= r["endMs"] < cut + 1200
                      and "/chunk-1-" in r["asset"] and r["bodyBytesWritten"]]
        for r in candidates:
            following = [p for p in requests if p["asset"] == r["asset"] and p["bodyBytesWritten"]
                         and p["startMs"] >= r["endMs"] and p is not r]
            next_read = min(following, key=lambda p: p["startMs"], default=None)
            after_cut.append(dict(cut=cut, asset=r["asset"], end=r["endMs"],
                                  written=r["bodyBytesWritten"],
                                  offset=next_read["rangeStart"] if next_read else None,
                                  nextMs=next_read["startMs"] if next_read else None))
    return dict(firstHighMs=next((p for p, w in switches if w == 640), None),
                highInterruptions=after_cut, firstLowAfterHigh=next_low, firstDownMs=down, overlapBytes=both,
                unusedOverlapBytes=unused, notifications=[e["t"] for e in notifications],
                tailRepeat=tail_repeat, highRepeat=repeated[1], lowRepeat=repeated[0], afterFull=full_repeats, afterPartial=prefix_repeats,
                concurrentHigh=concurrent, fullHighCount=refetches, fullHighBytes=refetched,
                masters=masters, suffixes=suffixes, overlaps=overlap,
                highRequestAfterWeak=min(recovery, default=None),
                reopened=fetched_after_resume, pauses=[e["t"] for e in events if e["s"] == "paused"],
                lowSurplus=surplus[0], highSurplus=surplus[1], profile=mode, headerless=failures,
                gaps=missing, gapBytes=sum(missing.values()),
                pendingBytes=sum(r["bodyBytesWritten"] for r in requests if r["outcome"] == "pending"),
                total=sum(r["bodyBytesWritten"] for r in requests),
                videoRepeat=repeated[0] + repeated[1], audioRepeat=repeated[2],
                videoInitRepeat=sum(repeated_init[:2]), audioInitRepeat=repeated_init[2],
                cross=len(cross), overlapSlots=cross, switches=switches,
                first=next(e["t"] for e in events if e["event"] == "first"),
                firstHighRequest=first_high,
                highMs=high, secondHighMs=second, highWallMs=high_wall,
                n=last["n"], ms=last["ms"], cuts=cuts,
                hits=[sum(t <= r["endMs"] < t + 1200 for r in disconnected) for t in cuts])


def summarize(rows):
    totals = ("total", "unusedOverlapBytes", "pendingBytes", "gapBytes", "audioInitRepeat", "videoInitRepeat", "lowSurplus", "highSurplus",
              "videoRepeat", "tailRepeat", "highRepeat", "lowRepeat", "afterFull", "afterPartial", "concurrentHigh", "fullHighCount", "fullHighBytes", "audioRepeat", "cross", "highMs", "secondHighMs", "highWallMs", "n", "ms")
    result = {key: sum(r[key] for r in rows) for key in totals}
    return dict(result, runs=len(rows), first=median(r["first"] for r in rows),
                firstHighRequest=median(r["firstHighRequest"] for r in rows))


def sequence(row):
    return [(round(t / 1000), width) for t, width in row["switches"]]


def results(runs):
    rows = {name: measure(run) for name, run in runs.items()}
    pairs = {}
    for name, row in rows.items():
        version, key = name.split("-", 1)
        assert key.startswith(row["profile"] + "x")
        assert version in ("before", "reverse", "trial", "second", "after")
        pairs.setdefault(key, {})[version] = row
    primary = {
        f"{mode}x46000-{i}" for i, mode in enumerate(
            ("cycle", "cycle", "offset", "pulse", "cycle", "skew"), start=511)
    }
    lifecycle = {"earlyx46000-517", "latex46000-518"}
    assert set(pairs) == primary | lifecycle
    for key, pair in pairs.items():
        assert set(pair) == ({"before", "reverse", "trial", "second", "after"} if key in primary else {"before", "trial", "second", "after"})

    # Prefer the nearer (repeat) baseline if initial picture sizes agree.
    # Use the first only if it has the same initial picture as the new
    # build. No filtering on outcomes or later quality changes.
    matched = {}
    for key, pair in pairs.items():
        for version in ("reverse", "before"):
            if version in pair and pair[version]["switches"][0][1] == pair["after"]["switches"][0][1]:
                matched[key] = version
                break
    groups = {}

    def add(label, versions):
        if versions:
            groups[label] = dict(keys=list(versions), baselines=versions,
                                 before=summarize([pairs[k][v] for k, v in versions.items()]),
                                 after=summarize([pairs[k]["after"] for k in versions]))

    add("initial", {k: "before" for k in pairs})
    add("reverse", {k: "reverse" for k in pairs if k in primary})
    add("initialCycle", {k: "before" for k in pairs if k.startswith("cycle")})
    add("reverseCycle", {k: "reverse" for k in pairs if k.startswith("cycle")})
    add("trialCycle", {k: "trial" for k in pairs if k.startswith("cycle")})
    add("second", {k: "second" for k in pairs})
    add("trial", {k: "trial" for k in pairs})
    add("all", matched)
    add("primary", {k: v for k, v in matched.items() if k in primary})
    add("lifecycle", {k: v for k, v in matched.items() if k in lifecycle})
    for mode in ("cycle", "offset", "pulse", "skew"):
        add(mode, {k: v for k, v in matched.items() if k.startswith(mode)})
    add("sameQuality", {k: v for k, v in matched.items()
                        if all(pairs[k][v]["hits"]) and all(pairs[k]["after"]["hits"])
                        and sequence(pairs[k][v]) == sequence(pairs[k]["after"])})
    return dict(rows=rows, groups=groups)


if __name__ == "__main__":
    native = json.loads((folder / "native.json").read_text())
    assert native["base"] == "ce361cb2"
    assert set(native["builds"]) == {"before", "trial", "second", "after"}
    framework = "Frameworks/yl-player-apple.framework/yl-player-apple"
    assert len({b[framework] for b in native["builds"].values()}) == 4
    previous = folder.parent / "2026-12-29-apple-hls-tail" / "native.json"
    if previous.exists():
        baseline = json.loads(previous.read_text())
        assert baseline["builds"]["after"] == native["builds"]["before"]
        assert all(native["baselineSources"][k] == v for k, v in baseline["playbackSources"].items())
        assert baseline["probe"] == native["probe"]
    assert len(native["addedTests"]) == 5
    regression = native["regression"]
    assert regression["case"] in native["addedTests"] and regression["fixedPassed"]
    assert '("1.0") is not equal to ("0.0")' in regression["baselineFailures"][0]
    changed = [p for p, digest in native["playbackSources"].items() if native["baselineSources"][p] != digest]
    assert {Path(p).name for p in changed} == {"YlHlsMediaProxy.swift", "YlSampleBufferVideoRenderer.swift"}
    assert any(c[1] == "testAudioRouteLossPausesIntentWithoutNetworkTimeoutAndRequiresExplicitResume"
               for c in native["ios"]["cases"])
    for path, digest in native["probe"].items():
        assert hashlib.sha256((folder / path).read_bytes()).hexdigest() == digest
    for build in native["builds"].values():
        assert build["video"] == build["audio"] == ["http://127.0.0.1:49381"]
    for platform in ("ios", "mac"):
        suite = native[platform]
        assert suite["succeeded"] and suite["cases"] and all(c[2] == "passed" for c in suite["cases"])
        print(platform, len(suite["cases"]))
    for name in native["addedTests"]:
        assert any(case[1] == name for case in native["ios"]["cases"])
    assert len(native["ios"]["cases"]) == 256 + len(native["addedTests"])
    assert len(native["mac"]["cases"]) == 378
    with gzip.open(folder / "observations.json.gz", "rt") as source:
        output = results(json.load(source))
    assert len(output["rows"]) == 38
    assert output == json.loads((folder / "results.json").read_text())
    for label, group in output["groups"].items():
        print(label, group)

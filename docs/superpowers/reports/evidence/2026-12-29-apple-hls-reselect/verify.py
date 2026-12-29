"""Recompute the iPhone lifecycle comparison using relative clocks only."""
import gzip
import hashlib
import json
from pathlib import Path
import re

folder = Path(__file__).resolve().parent


def repeated(intervals):
    end = count = 0
    for start, stop in sorted(intervals):
        count += max(0, min(stop, end) - start)
        end = max(end, stop)
    return count


def pixels(run, first, return_at):
    # UIApplicationState.active == 0. Include missing layers after first presentation.
    samples = [s for s in run["pixels"] if first <= s[0] < run["events"][-1]["clock"] and s[1] == 0]
    if not samples:
        return None
    good = [v for _, _, code, v in samples if code == 1 and v >= 0]
    visible = [t for t, _, code, v in samples if code == 1 and v > 24]
    missing = [t for t, _, code, v in samples if code != 1 or v < 0]
    after = [t for t, _, _, _ in samples if t >= return_at]
    image = next((t for t in visible if t >= return_at), None)
    lost = [t for t in missing if visible and t >= visible[0]]
    return dict(active=len(samples), readable=len(good), dark=sum(v <= 24 for v in good) if good else None,
                firstValid=visible[0] if visible else None, unavailableAfterPicture=lost,
                minimum=min(good, default=None), maximum=max(good, default=None),
                firstActive=after[0] if after else None, firstPicture=image,
                noLayer=sum(code != 1 for _, _, code, _ in samples),
                unavailable=len(missing), missingAfter=sum(t >= return_at for t in missing),
                maxGapAfterMs=max((b-a for a, b in zip(after, after[1:])), default=None))


def measure(run, *, truncated=False):
    events, requests = run["events"], run["requests"]
    first = next(e for e in events if e["event"] == "first")
    end, mode = events[-1], requests[0]["profile"]
    duration = 40000 if mode == "clean" else 80000
    assert end["event"] == "end"
    if truncated:
        assert end["s"] == "playing" and end["p"] < duration and end["t"] - first["t"] >= 94900
    else:
        assert end["s"] == "completed" and abs(end["p"] - duration) < 200
    assert all(e["error"] is None for e in events)
    assert run["written"] == sum(r["bodyBytesWritten"] for r in requests)
    assert all(r["profile"] == mode and r["ifRange"] is None for r in requests)
    assert run["lifecycle"][-2:] == ["UIApplicationDidEnterBackgroundNotification",
                                    "UIApplicationWillEnterForegroundNotification"]
    changes = [e["event"] for e in events if e["event"] in ("suspend", "resume")]
    assert changes == [] and mode in ("clean", "offset")
    pause = next(e for e in events if e["s"] == "paused" and e["t"] >= first["t"])
    back = next(e for e in events if e["t"] > pause["t"] and e["s"] != "paused")
    playing = next(e for e in events if e["t"] >= back["t"] and e["s"] == "playing" and e["frame"])
    assert end["p"] > playing["p"] + 2000
    assert abs(playing["p"] - pause["p"]) < 1000, (playing["p"], pause["p"])
    high, wall, after_high, switches = 0, 0, 0, []
    for a, b in zip(events, events[1:]):
        assert a["t"] <= b["t"]
        if a["frame"] and a["w"] in (320, 640):
            if not switches or switches[-1][1] != a["w"]:
                switches.append([a["p"], int(a["w"])])
            if a["w"] == 640 and a["s"] == "playing":
                high += b["p"] - a["p"]
                wall += b["t"] - a["t"]
                if a["t"] >= back["t"]:
                    after_high += b["p"] - a["p"]
    masters = [r["startMs"] for r in requests if r["asset"] == "direct-master.m3u8"]
    groups, slots, tails, overlaps = {}, [set(), set()], [], []
    for r in sorted(requests, key=lambda x: x["startMs"]):
        if not r["bodyBytesWritten"]:
            continue
        name, start = r["asset"], r["rangeStart"]
        intervals = groups.setdefault(name, [])
        interval = [start, start + r["bodyBytesWritten"]]
        match = re.fullmatch(r"network-period-(\d+)/chunk-([012])-(\d+)\.m4s", name)
        if match:
            delta = repeated(intervals + [interval]) - repeated(intervals)
            if delta:
                # A complete replay requires an entire segment already covered
                # by the union, not just another request starting at zero.
                whole = (start == 0 and r["status"] == 200 and r["outcome"] == "complete"
                         and delta == r["bodyBytesWritten"])
                overlaps.append(dict(asset=name, bytes=delta, at=r["startMs"], track=int(match[2]),
                                     kind="suffix" if start else "full" if whole else "prefix"))
        if match and int(match[2]) < 2:
            slots[int(match[2])].add(4 * int(match[1]) + int(match[3]) - 1)
            if start > 0:
                tails.append(dict(asset=name, offset=start, previousEnd=max((i[1] for i in intervals), default=0),
                                  overlap=repeated(intervals + [interval]) - repeated(intervals)))
        intervals.append(interval)
    duplicates = {key: repeated(group) for key, group in groups.items() if repeated(group)}
    video = sum(n for key, n in duplicates.items() if "/chunk-0-" in key or "/chunk-1-" in key)
    audio = sum(n for key, n in duplicates.items() if "/chunk-2-" in key)
    init = sum(n for key, n in duplicates.items() if "/init-" in key)
    hits = [sum(r["outcome"] == "disconnected" and cut <= r["endMs"] < cut+1200 for r in requests)
            for cut in (9500, 17250, 41500, 49250)] if mode != "clean" else []
    body = {kind: sum(r["bodyBytesWritten"] for r in requests if f"/chunk-{track}-" in r["asset"])
            for track, kind in enumerate(("low", "high", "audio"))}
    assert sum(body.values()) <= run["written"]

    def amount(kind, audio=False):
        return sum(t["bytes"] for t in overlaps if t["kind"] == kind and (t["track"] == 2) == audio)

    assert amount("full") + amount("prefix") + amount("suffix") == video
    assert amount("full", True) + amount("prefix", True) + amount("suffix", True) == audio
    return dict(endPositionMs=end["p"], endState=end["s"], afterHighMs=after_high, remainingMs=end["p"] - playing["p"],
                fullAudioCount=sum(t["kind"] == "full" and t["track"] == 2 for t in overlaps),
                overlaps=overlaps, fullVideo=amount("full"), fullAudio=amount("full", True),
                fullCount=sum(t["kind"] == "full" and t["track"] != 2 for t in overlaps),
                prefixVideo=amount("prefix"), prefixAudio=amount("prefix", True),
                mediaBytes=body, timeouts=run["timeouts"], masters=masters, bytes=run["written"], duplicates=duplicates, mediaRepeat=video+audio,
                videoRepeat=video, audioRepeat=audio, initRepeat=init, allRepeat=sum(duplicates.values()),
                suffixes=tails, suffixOverlap=sum(t["overlap"] for t in tails), hits=hits,
                cross=len(slots[0] & slots[1]), switches=switches, highMs=high, highWallMs=wall,
                n=end["n"], ms=end["ms"], pauseMs=back["t"]-pause["t"], pausedAt=pause["p"],
                resumedAt=playing["p"], recoveryMs=playing["t"]-back["t"], first=first["t"],
                backgroundAt=pause["clock"], backAt=back["clock"], firstAfter=playing["clock"],
                stallEvents=[b["t"] for a, b in zip(events, events[1:]) if (b["n"] or 0) > (a["n"] or 0)],
                visual=pixels(run, first["clock"], back["clock"]))


def results(runs):
    phases = ("before", "first", "final", "steady", "seek", "timeout")
    clean, weak = ("cleanA", "cleanB"), ("offset", "late", "repeat")
    repeats = {"check-cleanB", "check-offset", "verify-offset"}
    extra = ("longA", "longB")
    repeats.update(f"{phase}-{test}" for phase in ("prior", "timeout") for test in extra)
    incomplete = {"truncated-late"}
    assert set(runs) == incomplete | repeats | {f"{phase}-{test}" for phase in phases for test in clean + weak}
    rows, partial = {}, {}
    for key, run in sorted(runs.items()):
        phase, test = key.split("-")
        if key in incomplete:
            assert run["build"] == "timeout" and run["requests"][0]["profile"] == "offset"
            partial[key] = measure(run, truncated=True)
            continue
        assert run["build"] == {"check": "before", "verify": "steady", "prior": "seek"}.get(phase, phase)
        assert run["requests"][0]["profile"] == ("clean" if test in clean else "offset")
        a = rows[key] = measure(run)
        assert a["pauseMs"] >= dict(cleanA=20000, cleanB=30000, longA=18000, longB=18000).get(test, 12000)
        assert bool(run["pixels"]) == (test != "cleanB")
        a["inactiveSamples"] = sum(state == 1 for _, state, _, _ in run["pixels"])
        if a["visual"] is None and test != "cleanB":
            assert a["inactiveSamples"] > 0
        assert 0 <= a["afterHighMs"] <= a["remainingMs"]
        assert a["highMs"] >= a["afterHighMs"]

    def totals(phase, tests):
        parts = [rows[f"{phase}-{test}"] for test in tests]
        fields = ("bytes", "mediaRepeat", "videoRepeat", "audioRepeat", "allRepeat", "fullCount",
                  "fullVideo", "prefixVideo", "suffixOverlap", "fullAudioCount", "fullAudio",
                  "prefixAudio", "cross", "highMs", "highWallMs", "n", "ms", "recoveryMs",
                  "afterHighMs", "remainingMs", "timeouts")
        out = {k: sum(a[k] for a in parts) for k in fields}
        out["masters"] = sum(len(a["masters"]) for a in parts)
        out["uniqueBytes"] = out["bytes"] - out["allRepeat"]
        for k in ("dark", "readable"):
            out[k] = sum(a["visual"][k] for a in parts if a["visual"])
        out["missing"] = sum(len(a["visual"]["unavailableAfterPicture"]) for a in parts if a["visual"])
        return out

    groups = {label: {phase: totals(phase, tests) for phase in phases}
              for label, tests in (("clean", clean), ("offset", ("offset", "repeat")),
                                   ("late", ("late",)), ("outages", weak), ("all", clean + weak))}
    groups["long"] = {phase: totals(phase, extra) for phase in ("prior", "timeout")}
    return dict(groups=groups, rows=rows, incomplete=partial)


if __name__ == "__main__":
    native = json.loads((folder / "native.json").read_text())
    previous = json.loads((folder.parent / "2026-12-29-apple-hls-retain/native.json").read_text())
    assert native["base"] == "54a65696"
    assert native["builds"]["before"] == previous["builds"]["preserve"]
    assert native["baselineSources"] == previous["playbackSources"]
    assert previous["probe"] == native["probe"]
    for name, digest in native["probe"].items():
        assert hashlib.sha256((folder / name).read_bytes()).hexdigest() == digest
    changed = {Path(k).name for k, v in native["baselineSources"].items() if native["playbackSources"][k] != v}
    assert changed == {"YlHlsMediaProxy.swift", "YlHlsResourceLoader.swift", "YlAvPlayerBackend.swift"}
    framework = "Frameworks/yl-player-apple.framework/yl-player-apple"
    assert len({build[framework] for build in native["builds"].values()}) == 6
    for build in native["builds"].values():
        assert build["video"] == build["audio"] == ["http://127.0.0.1:49381"]
    for name, count in (("ios", 268), ("mac", 378), ("first-ios", 267), ("final-ios", 268), ("final-mac", 378),
                        ("steady-ios", 268), ("steady-mac", 378), ("seek-ios", 268), ("seek-mac", 378)):
        suite = native[name]
        assert suite["succeeded"] and len(suite["cases"]) == count
        assert all(c[2] == "passed" for c in suite["cases"])
        print(name, count)
    names = {c[1] for c in native["ios"]["cases"]}
    assert {"testVodHighReopenKeepsTransportLossSeparateFromBitrateAdvice",
            "testVodResumeHighObservationExcludesOnlyTimePaused",
            "testVodTimelineRejectsRetiredReaderAndResumesOnlyMissingBytes",
            "testVodStartupReordersOnlySmallCompatiblePairs"} <= names
    with gzip.open(folder / "observations.json.gz", "rt") as f:
        out = results(json.load(f))
    assert out == json.loads((folder / "results.json").read_text())
    print(len(out["rows"]), "completed,", len(out["incomplete"]), "incomplete")
    for label, group in out["groups"].items():
        baseline = "prior" if label == "long" else "before"
        print(label, baseline, "-> timeout")
        for k in ("bytes", "mediaRepeat", "fullVideo", "prefixVideo", "suffixOverlap", "n", "ms", "highMs"):
            print(" ", k, group[baseline][k], group["timeout"][k])

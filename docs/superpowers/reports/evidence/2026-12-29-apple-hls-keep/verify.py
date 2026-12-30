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


def measure(run):
    events, requests = run["events"], run["requests"]
    first = next(e for e in events if e["event"] == "first")
    end, mode = events[-1], requests[0]["profile"]
    duration = 40000 if mode == "clean" else 80000
    assert end["event"] == "end"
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
    # A complete replay can also happen during uninterrupted playback.
    # Count the ones spanning a long idle gap separately, using only
    # origin timestamps on both sides of the gap.
    across = []
    for entry in overlaps:
        if entry["kind"] != "full" or entry["track"] == 2:
            continue
        earlier = [r["endMs"] for r in requests if r["asset"] == entry["asset"]
                   and r["startMs"] < entry["at"] and r["bodyBytesWritten"]]
        if earlier and entry["at"] - max(earlier) >= 10000:
            across.append(entry)
    # Count only unique bytes of the other rendition on dual-track
    # seconds. Midpoint geometry estimates the displayed track. Seeking
    # within that second can actually present parts of both renditions.
    other = 0
    for slot in slots[0] & slots[1]:
        shown = next((w for pos, w in reversed(switches) if pos <= slot * 1000 + 500), None)
        if shown is not None:
            key = f"network-period-{slot // 4}/chunk-{int(shown == 320)}-{slot % 4 + 1:05d}.m4s"
            other += sum(end-start for start, end in groups[key]) - duplicates.get(key, 0)
    # The player timer starts before load. The origin timer starts at the
    # first request. The first frame requires the master, giving an upper
    # bound on the offset. Exclude ambiguous transfers near suspension.
    master = next(r for r in requests if r["asset"] == "direct-master.m3u8")
    delta_max = first["t"] - master["endMs"] + 2
    assert master["startMs"] == 0 and delta_max > 0
    buffered = []
    for slot in sorted(slots[1]):
        if slot * 1000 < pause["p"] or (slot + 1) * 1000 > pause["b"]:
            continue
        key = f"network-period-{slot // 4}/chunk-1-{slot % 4 + 1:05d}.m4s"
        parts = [r for r in requests if r["asset"] == key and r["bodyBytesWritten"]]
        if not any(r["status"] == 200 and r["outcome"] == "complete" and r["rangeStart"] == 0
                   and r["endMs"] + delta_max < pause["t"] for r in parts):
            continue
        # A post-return high sample, with no second body for this URI,
        # is evidence of reuse without assuming the loaded ranges are high.
        shown = any(e["t"] >= playing["t"] and e["s"] == "playing" and e["frame"] and
                    e["w"] == 640 and slot * 1000 <= e["p"] < (slot + 1) * 1000 for e in events)
        buffered.append(dict(slot=slot, seenHigh=shown, bodies=len(parts)))
    reused = sum(a["seenHigh"] and a["bodies"] == 1 for a in buffered)
    first_high = min((r["startMs"] for r in requests if "/chunk-1-" in r["asset"]), default=None)
    # Player positions for what actually played. The origin stopwatch
    # below is independent; never subtract it from a player position.
    active = [e for e in events if e["frame"] and e["s"] == "playing"]
    first_high_play = next((e["p"] for e in active if e["w"] == 640), None)
    resumed_high = next((e["p"] for e in active if e["t"] >= playing["t"] and e["w"] == 640), None)
    stalls = [b["p"] for a, b in zip(events, events[1:]) if (b["n"] or 0) > (a["n"] or 0)]
    assert len(stalls) == end["n"]
    recovery = dict(firstHighPosition=first_high_play, highAfterResumePosition=resumed_high,
                    stallPositions=stalls, finalWidth=active[-1]["w"])
    if mode == "offset":
        # Compare the same media interval across differing startup and
        # suspension timings. No partial seconds before 40 s or after 80 s.
        tail = sum(max(0, min(b["p"], duration) - max(a["p"], 40000))
                   for a, b in zip(events, events[1:])
                   if a["frame"] and a["w"] == 640 and a["s"] == "playing")
        assert 0 <= tail <= 40000
        recovery["last40HighMs"] = tail
        for track, label in ((0, "low"), (1, "high")):
            reads = [r for r in requests if f"/chunk-{track}-" in r["asset"] and r["bodyBytesWritten"]]
            recovery[label + "ReadsAfter56s"] = sum(r["startMs"] >= 56000 for r in reads)
            recovery[label + "BytesAfter56s"] = sum(r["bodyBytesWritten"] for r in reads if r["startMs"] >= 56000)
            recovery[label + "NextReadAfter56s"] = min(
                (r["startMs"] for r in reads if r["startMs"] >= 56000), default=None)
    return dict(recovery=recovery, buffered=buffered, bufferedCount=len(buffered), reused=reused, otherVideo=other, firstHighRequest=first_high, beforeHighMs=high-after_high,
                longGapCount=len(across), longGapBytes=sum(e["bytes"] for e in across),
                pausedAheadMs=max(0, pause["b"] - pause["p"]), endPositionMs=end["p"], endState=end["s"], afterHighMs=after_high, remainingMs=end["p"] - playing["p"],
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


def check_timeout(run):
    """Preserve a failed first attempt separately from complete runs."""
    events = run["events"]
    end = events[-1]
    assert end["event"] == "end" and end["s"] == "failed"
    assert end["error"] == "avplayer.stall_timeout"
    assert run["written"] == sum(r["bodyBytesWritten"] for r in run["requests"])
    assert run["lifecycle"][-2:] == ["UIApplicationDidEnterBackgroundNotification",
                                   "UIApplicationWillEnterForegroundNotification"]
    stopped = next(e for e in events if e["s"] == "buffering" and e["n"] == 2)
    assert stopped["p"] == end["p"] and end["b"] > stopped["b"] > end["p"]
    assert all(e["p"] == stopped["p"] for e in events if e["t"] >= stopped["t"])
    assert len(run["diagnostics"]) == 2
    for kind, line in zip(("videoOutputGap", "stallTimeout"), run["diagnostics"]):
        assert line.startswith("event=" + kind + " ")
        assert "timeControl=0 itemStatus=1 rate=0.0 bufferEmpty=false likelyToKeepUp=true" in line
        assert f'positionMs={end["p"]} ' in line and f'loadedEndMs={end["b"]} ' in line
    high = sum(b["p"] - a["p"] for a, b in zip(events, events[1:])
               if a["frame"] and a["s"] == "playing" and a["w"] == 640)
    return dict(bytes=run["written"], n=end["n"], ms=end["ms"], highMs=high,
                position=end["p"], bufferedAtStop=stopped["b"], bufferedAtFailure=end["b"],
                error=end["error"])


def results(runs):
    phases = ("before", "renew", "tide", "safe")
    clean, weak, long = ("cleanA", "cleanB"), ("offset", "repeat", "late"), ("longA", "longB")
    expected = {f"{phase}-{test}" for phase in phases for test in clean + weak + long}
    trials = {"hold-cleanB", "hold-offset", "hold-longA", "anchor-cleanB", "anchor-longA"}
    private = {"freshBase": "before", "freshRenew": "renew", "freshTide": "tide", "freshSafe": "safe"}
    additional = {f"{phase}-{test}" for phase in private for test in ("cleanB", "longA")}
    controls = ("repeat", "longA", "late")
    assert set(runs) == expected | trials | additional | {"control-" + t for t in controls}
    rows = {}
    for key, run in sorted(runs.items()):
        phase, test = key.split("-")
        assert run["build"] == phase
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
        parts = [rows[f"{phase}-{test}"] if phase else rows[test] for test in tests]
        fields = ("bufferedCount", "reused", "bytes", "mediaRepeat", "videoRepeat", "audioRepeat", "allRepeat", "fullCount",
                  "fullVideo", "prefixVideo", "suffixOverlap", "fullAudioCount", "fullAudio",
                  "otherVideo", "longGapCount", "longGapBytes", "beforeHighMs", "prefixAudio", "cross", "highMs", "highWallMs", "n", "ms", "recoveryMs",
                  "afterHighMs", "remainingMs", "timeouts")
        out = {k: sum(a[k] for a in parts) for k in fields}
        if all("last40HighMs" in a["recovery"] for a in parts):
            out["last40HighMs"] = sum(a["recovery"]["last40HighMs"] for a in parts)
        out["tracks"] = {kind: sum(a["mediaBytes"][kind] for a in parts)
                         for kind in ("low", "high", "audio")}
        out["masters"] = sum(len(a["masters"]) for a in parts)
        out["uniqueBytes"] = out["bytes"] - out["allRepeat"]
        for k in ("dark", "readable"):
            out[k] = sum(a["visual"][k] or 0 for a in parts if a["visual"])
        out["missing"] = sum(len(a["visual"]["unavailableAfterPicture"]) for a in parts if a["visual"])
        return out

    groups = {label: {phase: totals(phase, tests) for phase in phases}
              for label, tests in (("clean", clean), ("short", weak), ("long", long),
                                   ("weak", weak + long), ("all", clean + weak + long))}
    groups["private"] = {label: totals(phase, ("cleanB", "longA")) for phase, label in private.items()}
    # Repeat selected baseline scenarios after testing the revision.
    # Keep these reverse-order trials separate from the original series.
    groups["sameDay"] = {"before": totals("control", controls), "safe": totals("safe", controls)}
    with gzip.open(folder / "failed-attempts.json.gz", "rt") as stream:
        failed = json.load(stream)
    assert set(failed) == {"safe-longB"}
    failures = {key: check_timeout(run) for key, run in failed.items()}
    # Fixed first-attempt set: the failed attempt is never counted as a
    # reduction in bytes, and a successful retry cannot erase its stalls.
    groups["weakFirstComplete"] = {tag: totals(tag, weak + ("longA",)) for tag in ("before", "safe")}
    groups["firstComplete"] = {tag: totals(tag, clean + weak + ("longA",)) for tag in ("before", "safe")}
    initial = [failures.get("safe-" + t, rows["safe-" + t]) for t in weak + long]
    attempt_totals = {field: sum(row[field] for row in initial) for field in ("n", "ms")}
    return dict(groups=groups, rows=rows, failures=failures, firstWeakStalls=attempt_totals)


if __name__ == "__main__":
    native = json.loads((folder / "native.json").read_text())
    previous = json.loads((folder.parent / "2026-12-29-apple-hls-replay/native.json").read_text())
    origin = folder.parent / "2026-12-29-apple-hls-retain/native.json"
    assert native["delegate"] == json.loads(origin.read_text())["delegate"]["preserve"]
    assert native["device"] == {"model": "iPhone 16", "os": "27.3"}
    assert native["base"] == "14b48944"
    assert native["builds"]["before"] == native["builds"]["control"]
    assert native["builds"]["before"] == previous["builds"]["coast"]
    assert native["baselineSources"] == previous["playbackSources"]
    assert previous["probe"] == native["probe"]
    for name, digest in native["probe"].items():
        assert hashlib.sha256((folder / name).read_bytes()).hexdigest() == digest
    changed = {Path(k).name for k, v in native["baselineSources"].items() if native["playbackSources"][k] != v}
    assert changed == {"YlAvPlayerBackend.swift", "YlAppleSessionCoordinator.swift",
                       "YlApplePlayerHost.swift", "YlHlsMediaProxy.swift"}
    framework = "Frameworks/yl-player-apple.framework/yl-player-apple"
    players = ("before", "hold", "anchor", "renew", "tide", "safe")
    assert len({native["builds"][tag][framework] for tag in players}) == len(players)
    # The supplementary builds change one origin header in the Dart
    # probe. They are compared only in the separate private group.
    probe = (folder / "probe.dart.template").read_text()
    cache = probe.replace("Cache-Control: no-store", """Cache-Control: ${name.contains('/chunk-1-') && name.endsWith('.m4s') && status == 200 ? 'private, max-age=120' : 'no-store'}""")
    assert probe != cache and hashlib.sha256(cache.encode()).hexdigest() == native["cacheProbe"]
    uuids = native["frameworkUUIDs"]
    assert len({uuids[tag] for tag in players}) == len(players)
    assert uuids["safe"] == uuids["freshSafe"]
    assert uuids["tide"] == uuids["freshTide"]
    assert uuids["before"] == uuids["freshBase"] and uuids["renew"] == uuids["freshRenew"]
    for build in native["builds"].values():
        assert build["video"] == build["audio"] == ["http://127.0.0.1:49381"]
    assert native["playbackSources"] == native[native["selected"] + "Sources"] == native["macSources"]
    for name, count in (("ios", 273), ("mac", 378)):
        suite = native[name]
        assert suite["succeeded"] and len(suite["cases"]) == count
        assert all(c[2] == "passed" for c in suite["cases"])
        print(name, count)
    names = {c[1] for c in native["ios"]["cases"]}
    assert {"testVodHighReplayOnlyOnceOnNextTimeline",
            "testVodHighReplayNeedsExplicitFreshness",
            "testVodHighResumeRequiresContiguousReserveAtCurrentRate",
            "testVodFastRefillRequiresCompletedHighAndExpiresOnRetirement",
            "testVodInactivityOnlyCoastsOnDepartureWithEnoughPlayableTime",
            "testVodHighVideoContinuesThroughLossAndSharesValidatedSuffix",
            "testVodHighReopenKeepsTransportLossSeparateFromBitrateAdvice",
            "testVodResumeHighObservationExcludesOnlyTimePaused",
            "testVodTimelineRejectsRetiredReaderAndResumesOnlyMissingBytes",
            "testVodStartupReordersOnlySmallCompatiblePairs"} <= names
    with gzip.open(folder / "observations.json.gz", "rt") as f:
        out = results(json.load(f))
    assert out == json.loads((folder / "results.json").read_text())
    # Same-start check against a historical run with the baseline binary. Never substitute it for this run's
    # baseline, which opened on high in the 30-second background case.
    replay = folder.parent / "2026-12-29-apple-hls-replay"
    with gzip.open(replay / "observations.json.gz", "rt") as f:
        historic = measure(json.load(f)["coast-cleanB"])
    recorded = json.loads((replay / "results.json").read_text())["rows"]["coast-cleanB"]
    current = out["rows"]["safe-cleanB"]
    assert historic["switches"][0] == current["switches"][0] == [0, 320]
    for field in ("switches", "bytes", "ms", "n", "highMs", "fullCount", "pausedAt", "pauseMs"):
        assert historic[field] == recorded[field]
        print("coast-cleanB -> safe-cleanB", field, historic[field], current[field])
    print(len(out["rows"]), "completed", out["failures"], out["firstWeakStalls"])
    for label, group in out["groups"].items():
        selected = native["selected"]
        print(label, "before ->", selected)
        for k in ("bytes", "mediaRepeat", "fullCount", "fullVideo", "prefixVideo", "suffixOverlap",
                  "n", "ms", "highMs", "bufferedCount", "reused"):
            print(" ", k, group["before"][k], group[selected][k])

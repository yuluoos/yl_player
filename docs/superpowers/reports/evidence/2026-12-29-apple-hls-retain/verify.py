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
    assert end["event"] == "end" and end["s"] == "completed" and abs(end["p"] - duration) < 200
    assert all(e["error"] is None for e in events)
    assert run["written"] == sum(r["bodyBytesWritten"] for r in requests)
    assert all(r["profile"] == mode and r["ifRange"] is None for r in requests)
    assert run["lifecycle"][-2:] == ["UIApplicationDidEnterBackgroundNotification",
                                    "UIApplicationWillEnterForegroundNotification"]
    changes = [e["event"] for e in events if e["event"] in ("suspend", "resume")]
    assert changes == (["suspend", "resume"] if mode == "early" else [])
    pause = next(e for e in events if e["s"] == "paused" and e["t"] >= first["t"])
    back = next(e for e in events if e["t"] > pause["t"] and e["s"] != "paused")
    playing = next(e for e in events if e["t"] >= back["t"] and e["s"] == "playing" and e["frame"])
    assert end["p"] > playing["p"] + 2000
    assert abs(playing["p"] - pause["p"]) < 1000, (playing["p"], pause["p"])
    high, wall, switches = 0, 0, []
    for a, b in zip(events, events[1:]):
        assert a["t"] <= b["t"]
        if a["frame"] and a["w"] in (320, 640):
            if not switches or switches[-1][1] != a["w"]:
                switches.append([a["p"], int(a["w"])])
            if a["w"] == 640 and a["s"] == "playing":
                high += b["p"] - a["p"]
                wall += b["t"] - a["t"]
    masters = [r["startMs"] for r in requests if r["asset"] == "direct-master.m3u8"]
    groups, slots, tails = {}, [set(), set()], []
    for r in sorted(requests, key=lambda x: x["startMs"]):
        if not r["bodyBytesWritten"]:
            continue
        name, start = r["asset"], r["rangeStart"]
        intervals = groups.setdefault(name, [])
        interval = [start, start + r["bodyBytesWritten"]]
        match = re.fullmatch(r"network-period-(\d+)/chunk-([012])-(\d+)\.m4s", name)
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
    return dict(mediaBytes=body, timeouts=run["timeouts"], masters=masters, bytes=run["written"], duplicates=duplicates, mediaRepeat=video+audio,
                videoRepeat=video, audioRepeat=audio, initRepeat=init, allRepeat=sum(duplicates.values()),
                suffixes=tails, suffixOverlap=sum(t["overlap"] for t in tails), hits=hits,
                cross=len(slots[0] & slots[1]), switches=switches, highMs=high, highWallMs=wall,
                n=end["n"], ms=end["ms"], pauseMs=back["t"]-pause["t"], pausedAt=pause["p"],
                resumedAt=playing["p"], recoveryMs=playing["t"]-back["t"], first=first["t"],
                backgroundAt=pause["clock"], backAt=back["clock"], firstAfter=playing["clock"],
                stallEvents=[b["t"] for a, b in zip(events, events[1:]) if (b["n"] or 0) > (a["n"] or 0)],
                visual=pixels(run, first["clock"], back["clock"]))


def results(runs):
    # A real foreground failure must stay in the evidence but cannot
    # be compared as a complete playback or counted as a traffic win.
    failed = runs["window-cleanB"]
    assert failed["build"] == "window"
    assert failed["written"] == sum(r["bodyBytesWritten"] for r in failed["requests"])
    last = failed["events"][-1]
    assert last["s"] == "failed" and last["error"] == "render.video_surface_failed"
    pause = next(e for e in failed["events"] if e["s"] == "paused")
    back = next(e for e in failed["events"] if e["t"] > pause["t"] and e["s"] != "paused")
    failure = next(e for e in failed["events"] if e["error"])
    failures = {"window-cleanB": dict(error=last["error"], bytes=failed["written"], pausedAt=pause["p"],
                                      pauseMs=back["t"] - pause["t"], afterMs=failure["t"] - back["t"])}
    rows = {key: measure(run) for key, run in runs.items() if key not in failures}
    scenarios = ["cleanA", "cleanB", "earlyA", "earlyB", "offset"]
    totals = ("bytes", "mediaRepeat", "videoRepeat", "audioRepeat", "initRepeat", "allRepeat",
              "suffixOverlap", "cross", "highMs", "highWallMs", "n", "ms", "recoveryMs")
    groups = {}
    for name, selected in [("clean", scenarios[:2]), ("early", scenarios[2:4]),
                           ("offset", scenarios[4:]), ("all", scenarios)]:
        group = groups[name] = {}
        for version in ("before", "trial", "limited", "guarded", "sameAsset", "retained", "after"):
            keys = []
            for mode in selected:
                key = version + "-" + mode
                expected = {"before": "before" if mode.endswith("B") else "pixel",
                            "trial": "after", "limited": "final", "guarded": "keep", "sameAsset": "renew",
                            "retained": "held", "after": "surface"}
                assert runs[key]["build"] == expected[version]
                keys.append(key)
                row = rows[key]
                assert (row["pauseMs"] >= 10000) == (not mode.startswith("early"))
                if mode in ("cleanA", "earlyA", "offset"):
                    assert row["visual"]["readable"] > 1000
                else:
                    assert row["visual"] is None
            group[version] = dict(keys=keys, masters=sum(len(rows[k]["masters"]) for k in keys),
                                  **{field: sum(rows[k][field] for k in keys) for field in totals})
    selected = {key for value in groups["all"].values() for key in value["keys"]}
    extras = {"initial-cleanA": "before", "initial-earlyA": "before", "initial-offset": "before",
              "timeline1-offset": "timeline", "timeline2-offset": "timeline", "confirm-offset": "held",
              "window-cleanA": "window", "boundary-offset": "window",
              "late-offset": "surface", "extra-cleanA": "surface",
              "preserve-cleanA": "preserve", "preserve-cleanB": "preserve",
              "preserve-offset": "preserve", "verify-cleanA": "preserve"}
    assert set(rows) - selected == extras.keys()
    assert all(runs[key]["requests"][0]["profile"] ==
               ("clean" if "clean" in key else "early" if "early" in key else "offset")
               for key in runs)
    for key, build in extras.items():
        assert runs[key]["build"] == build
        if not key.startswith("initial") and not key.endswith("B"):
            assert rows[key]["pauseMs"] >= 10000 and rows[key]["visual"]["readable"] > 1000
    for name in ("clean", "offset"):
        keys = [k.replace("before-", "preserve-") for k in groups[name]["before"]["keys"]]
        groups[name]["preserve"] = dict(keys=keys, masters=sum(len(rows[k]["masters"]) for k in keys),
                                        **{field: sum(rows[k][field] for k in keys) for field in totals})
    real = groups["actualBackground"] = {}
    for version in ("before", "preserve"):
        keys = groups["clean"][version]["keys"] + groups["offset"][version]["keys"]
        real[version] = dict(keys=keys, masters=sum(len(rows[k]["masters"]) for k in keys),
                             **{field: sum(rows[k][field] for k in keys) for field in totals})
    return dict(rows=rows, groups=groups, failures=failures)


if __name__ == "__main__":
    native = json.loads((folder / "native.json").read_text())
    assert native["base"] == "e56c800c"
    prior = folder.parent / "2026-12-29-apple-hls-resume/native.json"
    if prior.exists():
        previous = json.loads(prior.read_text())
        assert all(native["baselineSources"][k] == v for k, v in previous["playbackSources"].items())
        assert native["probe"]["probe.dart.template"] == previous["probe"]["probe.dart.template"]
    changed = {Path(k).name for k, v in native["baselineSources"].items() if native["playbackSources"][k] != v}
    assert changed == {"YlApplePlayerHost.swift", "YlAppleSessionCoordinator.swift",
                       "YlAvPlayerBackend.swift", "YlSampleBufferVideoRenderer.swift"}
    for name, digest in native["probe"].items():
        assert hashlib.sha256((folder / name).read_bytes()).hexdigest() == digest
    for name in ("after", "final", "keep", "renew", "timeline", "held", "window", "surface", "preserve"):
        assert native["delegate"]["pixel"] == native["delegate"][name]
    framework = "Frameworks/yl-player-apple.framework/yl-player-apple"
    assert native["builds"]["preserve"][framework] != native["builds"]["pixel"][framework]
    for name, key in (("YlApplePlayerHost", "P"), ("YlAppleSessionCoordinator", "K"), ("YlAvPlayerBackend", "Y")):
        digest, = (v for k, v in native["playbackSources"].items() if k.endswith("/" + name + ".swift"))
        assert native["surfaceSources"][key] != digest
    for build in native["builds"].values():
        assert build["video"] == build["audio"] == ["http://127.0.0.1:49381"]
    for kind, count in (("ios", 266), ("surface-ios", 266), ("held-ios", 266), ("window-ios", 266), ("mac", 378)):
        suite = native[kind]
        assert suite["succeeded"] and len(suite["cases"]) == count and all(c[2] == "passed" for c in suite["cases"])
        print(kind, count)
    cases = {c[1] for c in native["ios"]["cases"]}
    assert "testVodBackgroundWithoutReserveKeepsOnlyBriefGraceAndOriginalItem" in cases
    assert "testVodBriefBackgroundKeepsReadyItemAndHonorsPauseAndExpiry" in cases
    assert "testVodSurfaceRebuildsOnlyInvalidLayerAfterBackground" in cases
    assert all(native["regressions"].values())
    with gzip.open(folder / "observations.json.gz", "rt") as f:
        out = results(json.load(f))
    assert out == json.loads((folder / "results.json").read_text())
    print(len(out["rows"]), "completed", out["failures"])
    for label, group in out["groups"].items():
        version = "preserve" if "preserve" in group else "after"
        print(label, "before ->", version)
        for key in ("masters", "bytes", "videoRepeat", "audioRepeat", "suffixOverlap", "n", "ms", "highMs"):
            print(" ", key, group["before"][key], group[version][key])

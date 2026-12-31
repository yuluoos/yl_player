"""Measure the real device from player events and per-URI origin byte intervals."""
import hashlib
from pathlib import Path
import runpy
import re

folder = Path(__file__).resolve().parent
previous = folder.parent / "2026-12-31-apple-hls-handoff"
prior = runpy.run_path(str(previous / "verify.py"))
read, focus = prior["read"], prior["focus"]
continuity = runpy.run_path(str(folder.parent / "2026-12-30-apple-hls-continuity" / "verify.py"))
recovery = runpy.run_path(str(folder.parent / "2026-12-30-apple-hls-recover" / "verify.py"))
pixels = runpy.run_path(str(folder.parent / "2026-12-29-apple-hls-keep" / "verify.py"))["pixels"]
tail = "network-period-17/chunk-2-00003.m4s"
following = "network-period-17/chunk-2-00004.m4s"


def foreground(run, edge):
    requests = run["requests"]
    assert all(r["profile"] == ("edge" if edge else "offset") for r in requests)
    # Keep the original profile in the records. Timing the fourth
    # outage differently has no effect on the 80 s playback meter.
    row = prior["foreground"](dict(run, requests=[dict(r, profile="offset") for r in requests]))
    events = run["events"]
    first = next(e for e in events if e["event"] == "first")
    row["first"] = first["t"]
    row["firstHighRequest"] = min(r["startMs"] for r in requests if "/chunk-1-" in r["asset"])
    row["masters"] = [r["startMs"] for r in requests if r["asset"] == "direct-master.m3u8"]
    row["visual"] = pixels(run, first["clock"], first["clock"])
    row["lastHighMs"] = sum(max(0, b["p"] - max(56000, a["p"]))
                            for a, b in zip(events, events[1:])
                            if a["s"] == "playing" and a["frame"] and a["w"] == 640)
    # A late high request can start before the corresponding low frame
    # is played. Record both clocks and check the actual switch separately.
    row["fallAt56"] = next((p for p, w in row["played"] if 56000 <= p < 57000 and w == 320), None)
    row["highAfterFall"] = next((p for p, w in row["played"]
                                  if row["fallAt56"] is not None and p > row["fallAt56"] and w == 640), None)
    row["nextHighRequestAfter49"] = min((r["startMs"] for r in requests
                                         if r["startMs"] >= 49000 and "/chunk-1-" in r["asset"]), default=None)
    for field, uri in (("audioTail", tail), ("nextAudio", following)):
        row[field] = sorted([r["startMs"], r["endMs"], r["rangeStart"], r["bodyBytesWritten"], r["outcome"]]
                            for r in requests if r["asset"] == uri and r["bodyBytesWritten"])
    intervals = {}
    for request in requests:
        asset = request["asset"]
        if request["bodyBytesWritten"] and re.fullmatch(r"network-period-\d+/chunk-[012]-\d+\.m4s", asset):
            start = request["rangeStart"]
            end = start + request["bodyBytesWritten"]
            intervals.setdefault(asset, []).append((start, end))
    repeats = {asset: prior["repeated"](pieces) for asset, pieces in intervals.items()}
    row["repeatedBodies"] = {asset: size for asset, size in repeats.items() if size}
    row["audioRepeat"] = sum(size for asset, size in repeats.items() if "/chunk-2-" in asset)
    row["videoRepeat"] = sum(repeats.values()) - row["audioRepeat"]
    assert row["videoRepeat"] + row["audioRepeat"] == row["mediaRepeat"]
    if edge:
        assert row["audioTail"][0][2:] == [0, 8192, "disconnected"]
    return row


def aggregate(rows):
    total = continuity["totals"](rows)
    for field in ("acrossCount", "acrossBytes", "withinReturnVideo", "pausedAheadMs",
                  "atResumeStallMs", "laterStallMs", "reused", "bufferedCount"):
        total[field] = sum(r[field] for r in rows)
    total["unrecovered"] = sum(q is None for r in rows for p, q in r["renewedFalls"])
    total["refillAttempts"] = sum(len(r["restarts"]) for r in rows)
    return total


def results(runs, unfinished):
    rows, front, totals = {}, {}, {}
    for key, run in sorted(runs.items()):
        phase, scene = key.split("-")
        assert run["build"] == phase and not run["injections"]
        assert run["events"][-1]["s"] == "completed"
        assert all(r["ifRange"] is None for r in run["requests"])
        if scene in ("foreground", "repeatFront", "edge", "repeatEdge"):
            row = front[key] = foreground(run, scene in ("edge", "repeatEdge"))
        else:
            assert all(r["profile"] == "offset" for r in run["requests"])
            row = rows[key] = prior["summarize"](run)
            assert row["pauseMs"] >= prior["dwell"][scene] and row["activeAtReturn"]
        assert row["masters"] == [0]
    for phase in sorted({k.split("-")[0] for k in rows}):
        keys = [phase + "-" + scene for scene in focus]
        if all(k in rows for k in keys):
            totals[phase + "-focus"] = aggregate([rows[k] for k in keys])
    if all(k in rows for k in ("base-before", "stock-extended", "base-after")):
        totals["paired-focus"] = aggregate([rows[k] for k in ("base-before", "stock-extended", "base-after")])
    # Equal numbers of trials at each outage profile. The fixed-time
    # runs can miss the audio tail entirely. Keep them separate.
    comparisons = {"original-fixed": ("base-foreground", "stock-foreground"),
                   "original-trigger": ("stock-edge", "stock-repeatEdge"),
                   "rebound-fixed": ("rebound-foreground", "rebound-repeatFront"),
                   "rebound-trigger": ("rebound-edge", "rebound-repeatEdge")}
    for name, keys in comparisons.items():
        if all(k in front for k in keys):
            members = [front[k] for k in keys]
            total = totals[name] = {field: sum(row[field] for row in members)
                                    for field in ("bytes", "mediaRepeat", "fullCount", "audioRepeat",
                                                  "videoRepeat", "n", "ms", "highMs", "highWallMs", "lastHighMs")}
            total["highEnd"] = sum(row["played"][-1][1] == 640 for row in members)
            assert all(row["fallAt56"] is not None for row in members)
            total["recoveredAfter56"] = sum(row["highAfterFall"] is not None for row in members)
            total["count"] = len(members)
    incomplete = {}
    for key, run in unfinished.items():
        row = incomplete[key] = recovery["stops"](run)
        assert row["status"] != "completed"
    return dict(rows=rows, foreground=front, totals=totals, incomplete=incomplete)


def verify_native():
    native = read(folder / "native.json")
    old = read(previous / "native.json")
    assert native["device"] == old["device"] and native["base"] == "df216f93"
    assert native["builds"]["base"] == old["builds"]["refill"]
    assert native["frameworkUUIDs"]["base"] == old["frameworkUUIDs"]["refill"]
    for key in ("probe", "delegate", "spanProbe"):
        assert native[key] == old[key]
    chosen = native["selected"]
    assert native["playbackSources"] == native[chosen + "Sources"]
    changed = {Path(k).name for k, digest in native["baselineSources"].items()
               if native["playbackSources"][k] != digest}
    assert changed == {"YlAvPlayerBackend.swift", "YlAppleSessionCoordinator.swift", "YlHlsMediaProxy.swift"}
    for label, build in native["builds"].items():
        if label != "base":
            assert set(native[label + "Sources"]) == set(native["playbackSources"])
        for kind in ("audio", "video"):
            assert build[kind] == native["builds"]["base"][kind]
    assert native["frameworkUUIDs"][chosen] != native["frameworkUUIDs"]["base"]
    for path, digest in native["probe"].items():
        probe = folder.parent / "2026-12-29-apple-hls-keep" / path
        assert digest == hashlib.sha256(probe.read_bytes()).hexdigest()
    regular = (folder.parent / "2026-12-29-apple-hls-keep" / "probe.dart.template").read_bytes()
    longer = regular.replace(b"timer.elapsedMilliseconds + 95000;", b"timer.elapsedMilliseconds + 125000;")
    assert longer != regular and hashlib.sha256(longer).hexdigest() == native["spanProbe"]
    edge = (folder / "edge.dart.template").read_bytes()
    assert hashlib.sha256(edge).hexdigest() == native["edgeProbe"]
    assert b"Cache-Control: no-store" in edge and b"offset + sent == 8192" in edge
    assert native["stockSources"] == native["baselineSources"]
    for k, v in old["playbackSources"].items():
        assert native["baselineSources"][k] == v
    for platform, count in (("ios", 289), ("mac", 378)):
        tests = native[platform]
        assert tests["succeeded"]
        assert len({(c[0], c[1]) for c in tests["cases"]}) == count
        assert all(c[2] == "passed" for c in tests["cases"])
        if platform == "ios":
            covered = {c[1] for c in tests["cases"]}
            assert {"testVodImmutableAudioTailContinuesOnSameReaderDuringFallback",
                    "testVodDepartureCancelsQueuedHighOnRetirementAndReleasesOnReturn",
                    "testVodProgressingHighSuffixGetsPriorityUntilReserveFalls",
                    "testVodRetiredHighRetryLeavesRoomForLowSuffix",
                    "testVodRetiredLowSuffixLeavesRoomForHighReopen",
                    "testVodHighReplayNeedsExplicitFreshness",
                    "testVodFallbackRefillRequiresHighPlaybackAndContiguousHeadroom"} <= covered
    return native


if __name__ == "__main__":
    native = verify_native()
    finished = read(folder / "observations.json.gz")
    failed_path = folder / "failed-attempts.json.gz"
    failed = read(failed_path) if failed_path.exists() else {}
    red = native["baselineAudio"]
    assert red["missing"] and red["expectedRange"] == "bytes=8192-8386"
    assert red["case"] in {t[1] for t in native["ios"]["cases"]}
    chosen = native["selected"]
    tests = dict(base=focus + ("foreground",), stock=("edge", "extended", "foreground", "repeatEdge"), tail=("edge",),
                 ridge=("extended", "foreground"), crest=("foreground", "extended"),
                 bank=("edge", "extended", "foreground"),
                 flow=focus + ("foreground", "edge", "repeatEdge"),
                 rebound=focus + ("foreground", "edge", "repeatEdge", "repeatFront"), cover=focus)
    # The extra restart policy was tested separately and discarded.
    assert chosen == "rebound" and not failed
    assert {Path(k).name for k, h in native["reboundSources"].items()
            if h != native["coverSources"][k]} == {"YlHlsMediaProxy.swift"}
    assert set(tests) == set(native["builds"])
    assert set(finished) == {k + "-" + name for k, names in tests.items() for name in names}
    data = results(finished, failed)
    assert data == read(folder / "results.json")
    for tag in ("base", chosen, "cover"):
        for scene in focus:
            row = data["rows"][tag + "-" + scene]
            assert row["activeAtReturn"]
            assert row["masters"] == [0]
    assert data["rows"]["stock-extended"]["activeAtReturn"]
    for key, row in data["foreground"].items():
        if key.endswith(("-edge", "-repeatEdge")):
            assert any(entry[2:] == [8192, 195, "complete"] for entry in row["audioTail"])
    for name in ("rebound-edge", "rebound-repeatEdge"):
        row = data["foreground"][name]
        assert len(row["audioTail"]) == 2
        assert row["repeatedBodies"] == {following: 3072}
    assert data["totals"].keys().isdisjoint(data["foreground"])
    for name, row in {**data["totals"], **data["foreground"]}.items():
        print(name, *(row[k] for k in ("bytes", "mediaRepeat", "fullCount", "n", "ms", "highMs", "highWallMs")))

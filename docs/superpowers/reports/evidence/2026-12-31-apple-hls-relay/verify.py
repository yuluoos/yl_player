"""Reproduce traffic, post-return stalls and switches from relative iPhone measurements."""
from pathlib import Path
import hashlib
import runpy
import re

folder = Path(__file__).resolve().parent
previous = folder.parent / "2026-12-31-apple-hls-anchor"
prior = runpy.run_path(str(previous / "verify.py"))
read, focus = prior["read"], prior["focus"]
handoff = prior["prior"]
repeated = handoff["repeated"]
scenes = dict(fixed=("foreground", "repeatFront"), triggered=("edge", "repeatEdge"))


def background(run, lengths):
    row = handoff["prior"]["summarize"](run)
    # A newly admitted high request during the transition and an old
    # response ending in the background are distinct observations.
    leaving = next((t for t, state, _, _ in run["pixels"]
                    if row["backgroundAt"] - 2000 <= t < row["backgroundAt"] and state == 1), None)
    row["inactiveBeforePauseMs"] = leaving
    # Server times are relative to the first request. Use the middle
    # of the (12 s or longer) suspension to separate request batches.
    # Keep full 200 replays distinct from an entire segment downloaded
    # again via several overlapping GETs or 206 responses.
    boundary = (row["backgroundAt"] + row["backAt"]) // 2
    old, new = {}, {}
    row["departureVideo"] = sorted([r["startMs"], r["asset"], r["bodyBytesWritten"]]
        for r in run["requests"] if leaving is not None and leaving <= r["startMs"] < boundary
        and "/chunk-1-" in r["asset"] and r["rangeStart"] == 0)
    for r in run["requests"]:
        name = r["asset"]
        if not r["bodyBytesWritten"] or not re.fullmatch(r"network-period-\d+/chunk-[01]-\d+\.m4s", name):
            continue
        start = r["rangeStart"]
        if start == 0 and r["status"] == 200 and r["outcome"] == "complete":
            size = lengths.setdefault(name, r["bodyBytesWritten"])
            assert size == r["bodyBytesWritten"]
        assert abs(r["startMs"] - boundary) > 1000
        batch = old if r["startMs"] < boundary else new
        batch.setdefault(name, []).append((start, start + r["bodyBytesWritten"]))

    def covers(parts, size):
        assert all(0 <= start < end <= size for start, end in parts)
        return sum(end - start for start, end in parts) - repeated(parts) == size

    # When a single GET spans suspension, neither side needs to have
    # a complete 200. Use verified sizes from the same immutable fixture.
    both = old.keys() & new.keys()
    assert both <= lengths.keys()
    replayed = [name for name in both if covers(old[name], lengths[name]) and covers(new[name], lengths[name])]
    row.update(acrossCount=len(replayed), acrossBytes=sum(lengths[k] for k in replayed),
               acrossSegments=sorted(replayed),
               withinReturnVideo=sum(repeated(intervals) for intervals in new.values()),
               restarts=[d for d in run["diagnostics"] if d.startswith("event=bufferedVodRefill ")])
    # A foreground notification can precede applicationDidBecomeActive by
    # many seconds. Preserve trials without active samples as separate rows.
    row["activeAtReturn"] = any(row["backAt"] <= t < row["backAt"] + 2000 and state == 0
                                for t, state, _, _ in run["pixels"])
    # The rebuffer counter starts slightly before the app receives its
    # state event. Use differences of the counter for both components.
    resumed = next(e for e in run["events"] if e["s"] == "playing" and e["frame"]
                   and e["clock"] == row["firstAfter"])
    row["atResumeStallMs"] = resumed["ms"]
    row["laterStallMs"] = row["ms"] - resumed["ms"]
    assert resumed["n"] == 1 and row["laterStallMs"] >= 0
    assert len(row["restarts"]) <= 1
    return row


def playback(run, triggered):
    row = prior["foreground"](run, triggered)
    # A loss in the HTTP server clock is not a switch on the media
    # timeline. Some trials only fall at 58 s or stay on low throughout.
    switches = row["played"]
    fall = next((p for p, w in switches if w == 320 and p >= 48000), None)
    up = next((p for p, w in switches if w == 640 and fall is not None and p > fall), None)
    late = sorted([r["startMs"], r["asset"], r["rangeStart"], r["bodyBytesWritten"]]
                  for r in run["requests"] if r["startMs"] >= 49000 and "/chunk-1-" in r["asset"])
    assert row["nextHighRequestAfter49"] == (late[0][0] if late else None)
    new = [req for req in late if req[2] == 0 and req[3] > 0]
    # A range completion can cover the whole segment before the
    # second full GET. A missing suffix alone is not a full replay.
    parts, audio_replays = {}, []
    for req in sorted(run["requests"], key=lambda r: r["startMs"]):
        name, start, size = req["asset"], req["rangeStart"], req["bodyBytesWritten"]
        if "/chunk-2-" not in name or not size:
            continue
        intervals = parts.setdefault(name, [])
        if start == 0 and req["status"] == 200 and req["outcome"] == "complete":
            assert all(end <= size for _, end in intervals)
            if sum(b - a for a, b in intervals) - repeated(intervals) == size:
                audio_replays.append([name, req["startMs"], size])
        intervals.append((start, start + size))
    row.update(lateFall=fall, lateRise=up, highAfter49=late,
               audioReplays=audio_replays,
               firstNewHighAfter49=new[0][0] if new else None,
               highBytesAfter49=sum(req[3] for req in late),
               firstLowAfterHigh=next((p for p, w in switches[1:] if w == 320), None))
    return row


def aggregate(members):
    total = {field: sum(row[field] for row in members)
             for field in ("bytes", "mediaRepeat", "fullCount", "videoRepeat", "audioRepeat", "n", "ms",
                           "highMs", "highWallMs", "lastHighMs", "highBytesAfter49")}
    for src, dst in (("fallAt56", "drops56"), ("highAfterFall", "recoveries56"),
                     ("firstNewHighAfter49", "fullGetsAfter49"), ("lateFall", "lateDrops"), ("lateRise", "lateRecoveries"),
                     ("nextHighRequestAfter49", "requestsAfter49")):
        total[dst] = sum(row[src] is not None for row in members)
    total["highEnd"] = sum(row["played"][-1][1] == 640 for row in members)
    total["fullAudioReplays"] = sum(len(row["audioReplays"]) for row in members)
    total["count"] = len(members)
    return total


def playlists(run):
    # Each URLSession attempt can itself issue several wire requests
    # before reporting a single transport error.
    return sorted([r["startMs"], r["endMs"], r["asset"], r["status"], r["bodyBytesWritten"], r["outcome"]]
                  for r in run["requests"] if 35000 < r["startMs"] < 50000
                  and r["asset"] in ("direct-0.m3u8", "direct-1.m3u8", "direct-2.m3u8"))


def results(runs, unfinished):
    rows, front, totals, lengths = {}, {}, {}, {}
    for run in runs.values():
        for r in run["requests"]:
            if r["status"] == 200 and r["rangeStart"] == 0 and r["outcome"] == "complete" and "/chunk-" in r["asset"]:
                assert lengths.setdefault(r["asset"], r["bodyBytesWritten"]) == r["bodyBytesWritten"]
    for key, run in sorted(runs.items()):
        phase, scene = key.split("-")
        assert run["build"] == phase and not run["injections"]
        assert run["events"][-1]["s"] == "completed" and all(r["ifRange"] is None for r in run["requests"])
        if scene in focus + ("hit", "extendedAgain", "afterAgain"):
            assert all(r["profile"] == "offset" for r in run["requests"])
            row = rows[key] = background(run, lengths)
            row["returnPlaylists"] = playlists(run)
            assert row["pauseMs"] >= handoff["dwell"].get(scene.removesuffix("Again"), 15000)
        else:
            assert scene in scenes["fixed"] + scenes["triggered"]
            row = front[key] = playback(run, scene in scenes["triggered"])
    for phase in sorted({key.split("-")[0] for key in runs}):
        keys = [phase + "-" + name for name in focus]
        if all(k in rows for k in keys):
            members = [rows[k] for k in keys]
            totals[phase + "-focus"] = prior["aggregate"](members)
        # A slower switch of the system app moved two returns into
        # other network phases. Preserve the full original comparison.
        repeat = [phase + "-" + name for name in ("before", "extendedAgain", "afterAgain")]
        if all(k in rows for k in repeat):
            totals[phase + "-repeat"] = prior["aggregate"]([rows[k] for k in repeat])
        for label, names in {**scenes, "front": scenes["fixed"] + scenes["triggered"]}.items():
            keys = [phase + "-" + name for name in names]
            if all(k in front for k in keys):
                totals[phase + "-" + label] = aggregate([front[k] for k in keys])
    incomplete = {k: prior["recovery"]["stops"](run) for k, run in unfinished.items()}
    assert all(r["status"] != "completed" for r in incomplete.values())
    for key, row in incomplete.items():
        row["returnPlaylists"] = playlists(unfinished[key])
    return dict(rows=rows, foreground=front, totals=totals, incomplete=incomplete)


def verify_native():
    native = read(folder / "native.json")
    old = read(previous / "native.json")
    assert native["device"] == old["device"] and native["base"] == "48a05003"
    assert native["builds"]["base"] == old["builds"]["rebound"]
    assert native["frameworkUUIDs"]["base"] == old["frameworkUUIDs"]["rebound"]
    for key in ("probe", "delegate", "edgeProbe"):
        assert native[key] == old[key]
    chosen = native["selected"]
    assert native["playbackSources"] == native[chosen + "Sources"]
    changed = {Path(k).name for k, digest in native["baselineSources"].items()
               if native["playbackSources"][k] != digest}
    assert changed == {"YlAvPlayerBackend.swift", "YlHlsMediaProxy.swift", "YlHlsResourceLoader.swift"}
    for label, build in native["builds"].items():
        if label != "base":
            assert set(native[label + "Sources"]) == set(native["playbackSources"])
        for kind in ("audio", "video"):
            assert build[kind] == native["builds"]["base"][kind]
    assert native["frameworkUUIDs"][chosen] != native["frameworkUUIDs"]["base"]
    for path, digest in native["probe"].items():
        probe = folder.parent / "2026-12-29-apple-hls-keep" / path
        assert digest == hashlib.sha256(probe.read_bytes()).hexdigest()
    edge = (previous / "edge.dart.template").read_bytes()
    assert hashlib.sha256(edge).hexdigest() == native["edgeProbe"]
    assert b"Cache-Control: no-store" in edge and b"offset + sent == 8192" in edge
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
                    "testVodVideoPlaylistRetriesShareBudgetWithoutReplayingPartialData",
                    "testVodProgressingHighSuffixGetsPriorityUntilReserveFalls",
                    "testVodRetiredHighRetryLeavesRoomForLowSuffix",
                    "testVodRetiredLowSuffixLeavesRoomForHighReopen",
                    "testVodHighReplayNeedsExplicitFreshness",
                    "testVodHighContinuationAccountsForTransferAndTransportBackoff",
                    "testVodRefilledAudioProtectsOnlyHighReadsAtRiskOfTimeout",
                    "testVodRecoveryYieldPreservesTwoPlayableSeconds",
                    "testVodAudioRefillOnlyRelaxesTheRecoveryFloor",
                    "testVodInactivityOnlyCoastsOnDepartureWithEnoughPlayableTime",
                    "testVodFallbackRefillRequiresHighPlaybackAndContiguousHeadroom"} <= covered
    return native


if __name__ == "__main__":
    native = verify_native()
    finished = read(folder / "observations.json.gz")
    failed_path = folder / "failed-attempts.json.gz"
    failed = read(failed_path) if failed_path.exists() else {}
    chosen = native["selected"]
    assert chosen == "tide"
    labels = {key.split("-")[0] for key in finished}
    assert labels == set(native["builds"])
    for phase in ("base", chosen):
        for scene in focus + scenes["fixed"] + scenes["triggered"]:
            assert phase + "-" + scene in finished
    measured = results(finished, failed)
    assert measured == read(folder / "results.json")
    for trial in ("base-hit", chosen + "-hit"):
        row = (measured["rows"] if trial in finished else measured["incomplete"])[trial]
        for name in ("direct-0.m3u8", "direct-2.m3u8"):
            requests = [r for r in row["returnPlaylists"] if r[2] == name]
            assert requests and 41500 <= requests[0][0] <= 42700
            assert requests[0][4:] == [0, "disconnected"]
            if trial in finished:
                assert requests[-1][5] == "complete" and requests[-1][4] > 0
            else:
                assert all(r[4] == 0 for r in requests)
    assert "base-hit" in failed and chosen + "-hit" in finished
    for scene in ("extendedAgain", "afterAgain", "hit"):
        row = measured["rows"][chosen + "-" + scene]
        assert row["activeAtReturn"] and row["masters"] == [0]
    for phase in ("base", chosen):
        for scene in focus:
            row = measured["rows"][phase + "-" + scene]
            assert row["activeAtReturn"] and row["masters"] == [0]
        for scene in scenes["fixed"] + scenes["triggered"]:
            assert measured["foreground"][phase + "-" + scene]["masters"] == [0]
        groups = ("focus", "fixed", "triggered", "front")
        for group in groups + (("repeat",) if phase == chosen else ()):
            name = phase + "-" + group
            total = measured["totals"][name]
            print(name, *(total[k] for k in ("bytes", "mediaRepeat", "fullCount", "n", "ms", "highMs", "highWallMs")))
    print(len(finished), "completed,", len(failed), "incomplete")

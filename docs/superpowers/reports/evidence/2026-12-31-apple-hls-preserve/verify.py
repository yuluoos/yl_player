"""Verify the signed builds and paired iPhone runs with the same metrics as the baseline."""
import hashlib
import re
import runpy
from pathlib import Path

folder = Path(__file__).resolve().parent
previous = folder.parent / "2026-12-31-apple-hls-bridge"
bridge = runpy.run_path(str(previous / "verify.py"))
read, video = bridge["read"], bridge["video"]
background, front = bridge["background"], bridge["front"]


def results(runs, unfinished):
    # Additional attempts to land inside a playlist body use the same
    # "hit" measurement rules without replacing any earlier observation.
    # Repeated foreground checks use the same source profiles in the
    # opposite build order. Keep them out of the original paired totals.
    checks = {"fixedCheck": "foreground", "edgeCheck": "edge"}
    extra = {k for k in runs if "-partial" in k or k.split("-")[-1] in checks}
    data = bridge["results"]({k: r for k, r in runs.items() if k not in extra}, unfinished)
    for key in sorted(extra):
        scene = checks.get(key.split("-")[-1], "hit")
        trial = runs[key]["build"] + "-" + scene
        group = "rows" if scene == "hit" else "foreground"
        data[group][key] = bridge["results"]({trial: runs[key]}, {})[group][trial]
    for name, row in data["rows"].items():
        before = (row["backgroundAt"] + row["backAt"]) // 2
        run = runs[name]
        # Absence of another high GET can also mean AVPlayer played low.
        # Only credit the interior of a fully fetched one-second video
        # segment when both adjacent samples show high after the return.
        complete = {p for p, high, r in video(run) if high and r["endMs"] < before
                    and r["status"] == 200 and r["outcome"] == "complete" and r["bodyBytesWritten"]}
        reused = complete.intersection(row["aheadHighWithoutNewBody"])
        coverage = {}
        for a, b in zip(run["events"], run["events"][1:]):
            if a["clock"] < row["backAt"] or not 0 < b["p"] - a["p"] <= 500:
                continue
            if not all(e["frame"] and e["s"] == "playing" and e["w"] == 640 for e in (a, b)):
                continue
            for pos in reused:
                start = max(a["p"], pos * 1000)
                end = min(b["p"], (pos + 1) * 1000)
                if start < end:
                    coverage.setdefault(pos, []).append((start, end))
        repeat = bridge["pace"]["relay"]["repeated"]
        row["highPlayedWithoutRefetchMs"] = sum(sum(y - x for x, y in spans) - repeat(spans)
                                               for spans in coverage.values())
        row["confirmedHighPositions"] = sorted(coverage)
        assert 0 <= row["highPlayedWithoutRefetchMs"] <= len(reused) * 1000
    return data


def verify_native():
    old, current = (read(p / "native.json") for p in (previous, folder))
    assert current["base"] == "e7b9c6fc" and current["device"] == old["device"]
    assert all(current["builds"]["base"][k] == v for k, v in old["builds"][old["selected"]].items())
    assert current["frameworkUUIDs"]["base"] == old["frameworkUUIDs"][old["selected"]]
    assert current["baselineSources"] == old["playbackSources"]
    assert all(current[k] == old[k] for k in ("delegate", "probe", "edgeProbe"))
    edge = bridge["pace"]["relay"]["previous"] / "edge.dart.template"
    assert hashlib.sha256(edge.read_bytes()).hexdigest() == current["edgeProbe"]
    assert b"Cache-Control: no-store" in edge.read_bytes()
    chosen = current["selected"]
    assert current["builds"]["base"].get("playbackBuffer", []) == []
    for label in set(current["builds"]) - {"base"}:
        spec = current["builds"][label]
        assert spec["playbackBuffer"] == spec["video"] == spec["audio"]
    assert current["playbackSources"] == current[chosen + "Sources"]
    changed = {Path(k).name for k, v in current["playbackSources"].items()
               if current["baselineSources"].get(k) != v}
    assert changed == {"YlAvPlayerBackend.swift", "YlHlsMediaProxy.swift", "YlHlsResourceLoader.swift",
                       "YlHlsPlaybackBuffer.swift"}
    assert current["frameworkUUIDs"][chosen] != current["frameworkUUIDs"]["base"]
    for name, build in current["builds"].items():
        if name != "base":
            assert current[name + "Sources"].keys() == current["playbackSources"].keys()
        assert all(build[k] == current["builds"]["base"][k] for k in ("video", "audio"))
    for platform, count in (("ios", 291), ("mac", 378)):
        run = current[platform]
        assert run["succeeded"] and all(c[2] == "passed" for c in run["cases"])
        assert len({(c[0], c[1]) for c in run["cases"]}) == count
    cases = {c[1] for c in current["ios"]["cases"]}
    assert {"testVodFallbackRefillRequiresHighPlaybackAndContiguousHeadroom",
            "testVodFastRefillRequiresCompletedHighAndExpiresOnRetirement",
            "testVodHighReplayNeedsExplicitFreshness",
            "testVodHighReplayOnlyOnceOnNextTimeline",
            "testVodPlaybackBufferNeedsMatchingUnplayedMedia",
            "testVodPlaybackBufferRebuildSharesVideoAndAudioOnce",
            "testVodEarlyHighYieldNeedsSlowTransferAndFreshDeepReserve",
            "testVodSlowHighRefillPreservesMinimumAndRecoveryTargets",
            "testVodAudioRefillOnlyRelaxesTheRecoveryFloor",
            "testVodDepartureCancelsQueuedHighOnRetirementAndReleasesOnReturn",
            "testVodVideoPlaylistRetriesShareBudgetWithoutReplayingPartialData",
            "testVodInactivityOnlyCoastsOnDepartureWithEnoughPlayableTime",
            "testVodHighResumeRequiresContiguousReserveAtCurrentRate",
            "testVodImmutableAudioTailContinuesOnSameReaderDuringFallback"} <= cases
    return current


def verify_recovery(measured, selected):
    rows = measured["rows"]
    original = measured["incomplete"]["queue-after"]
    recovered = rows[selected + "-partial"]
    assert original["error"] == "network.connection_lost" and original["masters"] == 1
    assert recovered["masters"] == [0]
    # The two interrupted child playlists must actually have a body,
    # and exactly the same number of written bytes in both attempts.
    for asset, prefix, length in (("direct-0.m3u8", 3072, 5702), ("direct-2.m3u8", 4096, 6772)):
        def matching(record):
            return [r for r in record["returnPlaylists"] if r[2] == asset and r[4] > 0]
        first, second = matching(original), matching(recovered)
        assert len(first) == 1 and len(second) == 2
        assert first[0][3:] == second[0][3:] == [200, prefix, "disconnected"]
        assert abs(first[0][0] - second[0][0]) <= 10
        assert second[1][0] > second[0][1] and second[1][3:] == [200, length, "complete"]
    small = rows[selected + "-before"]
    previous = rows["resume-afterAgain"]
    assert 0 < small["pausedAheadMs"] < 7500 and 0 < previous["pausedAheadMs"] < 7500
    assert abs(small["pausedAt"] - previous["pausedAt"]) <= 50
    assert small["activeAtReturn"] and previous["activeAtReturn"]
    assert small["confirmedHighPositions"] and small["acrossCount"] < previous["acrossCount"]


if __name__ == "__main__":
    native = verify_native()
    finished = read(folder / "observations.json.gz")
    path = folder / "failed-attempts.json.gz"
    failed = read(path) if path.exists() else {}
    measured = results(finished, failed)
    assert measured == read(folder / "results.json")
    verify_recovery(measured, native["selected"])
    assert set(native["builds"]) == {run["build"] for run in list(finished.values()) + list(failed.values())}
    for phase in ("base", native["selected"]):
        for name in background + ("extendedAgain", "afterAgain") + front:
            key = phase + "-" + name
            assert key in finished
            row = measured["foreground" if name in front else "rows"][key]
            assert row["masters"] == [0] and row.get("activeAtReturn", True)
            assert row["visual"] and row["visual"]["active"] > 0
        for name in ("background", "again", "combined", "fixed", "triggered", "front"):
            key = phase + "-" + name
            total = measured["totals"][key]
            print(key, *(total[k] for k in ("bytes", "mediaRepeat", "fullCount", "n", "ms",
                                            "highMs", "highWallMs")))
    print(len(finished), "completed,", len(failed), "incomplete")

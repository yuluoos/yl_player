"""Verify the signed builds and paired iPhone runs with the same metrics as the baseline."""
import hashlib
import re
import runpy
from pathlib import Path

folder = Path(__file__).resolve().parent
previous = folder.parent / "2026-12-31-apple-hls-pace"
pace = runpy.run_path(str(previous / "verify.py"))
read = pace["read"]
background, front = pace["background"], pace["front"]


def video(run):
    for req in sorted(run["requests"], key=lambda r: r["startMs"]):
        match = re.fullmatch(r"network-period-(\d+)/chunk-([01])-(\d+)\.m4s", req["asset"])
        if match:
            yield int(match[1]) * 4 + int(match[3]) - 1, int(match[2]), req


def results(runs, unfinished):
    data = pace["results"](runs, unfinished)
    for key, row in data["rows"].items():
        reads = list(video(runs[key]))
        # Split during suspension, before either audio or video wakes up.
        cutoff = (row["backgroundAt"] + row["backAt"]) // 2
        before = [p for p, high, r in reads if high and r["startMs"] < cutoff and r["bodyBytesWritten"]]
        row["prePauseHighEnd"] = max(before, default=None)
        row["firstVideoOnReturn"] = next(([p, high, r["startMs"]] for p, high, r in reads
                                          if r["startMs"] >= cutoff and r["bodyBytesWritten"]), None)
        after = [p for p, high, r in reads if high and r["startMs"] >= cutoff and r["bodyBytesWritten"]]
        row["firstHighBodyAfter"] = next(iter(after), None)
        # This is absence of another network body, not proof of playback.
        # Check played widths separately: the item could stay on low.
        row["aheadHighWithoutNewBody"] = sorted(p for p in set(before) - set(after) if p * 1000 >= row["pausedAt"])
        row["highOverlapPositions"] = sorted({p for p, high, r in reads
                                               if high and r["asset"] in row["acrossSegments"]})
    for key, row in data["foreground"].items():
        reads = list(video(runs[key]))
        row["fallAt64"] = next((p for p, w in row["played"] if w == 320 and 64000 <= p < 65000), None)
        row["highAfter64"] = next((p for p, w in row["played"]
                                   if row["fallAt64"] is not None and w == 640 and p > row["fallAt64"]), None)
        row["high66"] = [[r["startMs"], r["endMs"], r["rangeStart"], r["bodyBytesWritten"], r["outcome"]]
                         for p, high, r in reads if high and p == 66]
        row["thirdLossVideo"] = [[p, high, r["startMs"], r["endMs"], r["rangeStart"],
                                  r["bodyBytesWritten"], r["outcome"]] for p, high, r in reads
                                 if r["endMs"] >= 39000 and r["startMs"] < 45000]
    return data


def verify_native():
    old, current = (read(p / "native.json") for p in (previous, folder))
    assert current["base"] == "e0215a03" and current["device"] == old["device"]
    assert current["builds"]["base"] == old["builds"][old["selected"]]
    assert current["frameworkUUIDs"]["base"] == old["frameworkUUIDs"][old["selected"]]
    assert current["baselineSources"] == old["playbackSources"]
    assert all(current[k] == old[k] for k in ("delegate", "probe", "edgeProbe"))
    edge = pace["relay"]["previous"] / "edge.dart.template"
    assert hashlib.sha256(edge.read_bytes()).hexdigest() == current["edgeProbe"]
    assert b"Cache-Control: no-store" in edge.read_bytes()
    chosen = current["selected"]
    # Supplemental pair only. Reproduce its sole HTTP response header change.
    marker = b"Cache-Control: no-store"
    allowed = b"Cache-Control: ${!ranged && name.contains('/chunk-1-') ? 'private, max-age=120' : 'no-store'}"
    assert edge.read_bytes().count(marker) == 1
    assert hashlib.sha256(edge.read_bytes().replace(marker, allowed)).hexdigest() == current["freshProbe"]
    assert current["freshBuilds"] == ["prior", "permit"]
    assert current["priorSources"] == current["baselineSources"]
    assert current["permitSources"] == current["playbackSources"]
    for trial, normal in zip(current["freshBuilds"], ("base", chosen)):
        assert current["frameworkUUIDs"][trial] == current["frameworkUUIDs"][normal]
        app = "Frameworks/App.framework/App"
        assert current["builds"][trial][app] != current["builds"][normal][app]
    assert current["playbackSources"] == current[chosen + "Sources"]
    changed = {Path(k).name for k, v in current["playbackSources"].items()
               if current["baselineSources"][k] != v}
    assert changed == {"YlHlsMediaProxy.swift", "YlAvPlayerBackend.swift"}
    assert current["frameworkUUIDs"][chosen] != current["frameworkUUIDs"]["base"]
    for name, build in current["builds"].items():
        if name != "base":
            assert current[name + "Sources"].keys() == current["baselineSources"].keys()
        assert all(build[k] == current["builds"]["base"][k] for k in ("video", "audio"))
    for platform, count in (("ios", 289), ("mac", 378)):
        run = current[platform]
        assert run["succeeded"] and all(c[2] == "passed" for c in run["cases"])
        assert len({(c[0], c[1]) for c in run["cases"]}) == count
    cases = {c[1] for c in current["ios"]["cases"]}
    assert {"testVodFallbackRefillRequiresHighPlaybackAndContiguousHeadroom",
            "testVodFastRefillRequiresCompletedHighAndExpiresOnRetirement",
            "testVodHighReplayNeedsExplicitFreshness",
            "testVodHighReplayOnlyOnceOnNextTimeline",
            "testVodEarlyHighYieldNeedsSlowTransferAndFreshDeepReserve",
            "testVodSlowHighRefillPreservesMinimumAndRecoveryTargets",
            "testVodAudioRefillOnlyRelaxesTheRecoveryFloor",
            "testVodDepartureCancelsQueuedHighOnRetirementAndReleasesOnReturn",
            "testVodVideoPlaylistRetriesShareBudgetWithoutReplayingPartialData",
            "testVodInactivityOnlyCoastsOnDepartureWithEnoughPlayableTime",
            "testVodHighResumeRequiresContiguousReserveAtCurrentRate",
            "testVodImmutableAudioTailContinuesOnSameReaderDuringFallback"} <= cases
    return current


if __name__ == "__main__":
    native = verify_native()
    finished = read(folder / "observations.json.gz")
    path = folder / "failed-attempts.json.gz"
    failed = read(path) if path.exists() else {}
    measured = results(finished, failed)
    assert measured == read(folder / "results.json")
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
    for label in native["freshBuilds"]:
        row = measured["rows"][label + "-after"]
        assert row["masters"] == [0] and row["activeAtReturn"]
        print(label, *(row[k] for k in ("bytes", "acrossCount", "n", "ms", "highMs", "highWallMs",
                                         "firstHighBodyAfter", "aheadHighWithoutNewBody")))
    print(len(finished), "completed,", len(failed), "incomplete")

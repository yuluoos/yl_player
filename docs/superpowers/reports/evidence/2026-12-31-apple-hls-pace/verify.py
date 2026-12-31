"""Rebuild the iPhone observations using the same counters as the previous run."""
from pathlib import Path
import hashlib
import re
import runpy

folder = Path(__file__).resolve().parent
previous = folder.parent / "2026-12-31-apple-hls-relay"
relay = runpy.run_path(str(previous / "verify.py"))
read = relay["read"]
background = ("extended", "after")
scenes = relay["scenes"]
front = scenes["fixed"] + scenes["triggered"]


def traffic(run, row):
    # Distinguish additional high video from duplicate traffic. Reading
    # both variants is overlap in media time, not repeated bytes of one URI.
    spans = {}
    for r in run["requests"]:
        length = r["bodyBytesWritten"]
        match = re.fullmatch(r"network-period-(\d+)/chunk-([012])-(\d+)\.m4s", r["asset"])
        if length and match:
            start = r["rangeStart"]
            key = tuple(map(int, match.groups()))
            spans.setdefault(key, []).append((start, start + length))
    unique, repeat = [0] * 3, [0] * 3
    for (_, track, _), parts in spans.items():
        duplicates = relay["repeated"](parts)
        repeat[track] += duplicates
        unique[track] += sum(b - a for a, b in parts) - duplicates
    assert repeat[0] + repeat[1] == row["videoRepeat"]
    assert repeat[2] == row["audioRepeat"]
    dual = sorted(period * 4 + seq - 1 for period, track, seq in spans
                  if track == 1 and (period, 0, seq) in spans)
    other = row["bytes"] - sum(unique) - sum(repeat)
    assert other >= 0
    row.update(uniqueLow=unique[0], uniqueHigh=unique[1], uniqueAudio=unique[2],
               otherBytes=other, dualPositions=dual)


def transfers(run, row):
    chunks = []
    for r in sorted(run["requests"], key=lambda r: r["startMs"]):
        token = re.fullmatch(r"network-period-(\d+)/chunk-([01])-(\d+)\.m4s", r["asset"])
        if not token or not r["bodyBytesWritten"]:
            continue
        pos = int(token[1]) * 4 + int(token[3]) - 1
        chunks.append([pos, int(token[2]), r["startMs"], r["endMs"], r["rangeStart"],
                       r["bodyBytesWritten"], r["outcome"]])
    # Compare admissions of the high rendition through the transition
    # from the fast link to the third outage. The displayed rendition
    # can lag these requests by many seconds.
    high = [c for c in chunks if c[1] == 1 and 28000 <= c[2] < 41500]
    gaps = [[b[2] - a[3], a[0], b[0]] for a, b in zip(high, high[1:])]
    row.update(upgradeReads=high, longestGap=max(gaps, default=None),
               lastFastHigh=max((c[0] for c in high if c[3] < 39000 and c[6] == "complete"), default=None),
               firstLowAfter39=next((c for c in chunks if not c[1] and c[2] >= 39000), None),
               lastHighBeforeLoss=high[-1] if high else None,
               highBefore56=row["highMs"] - row["lastHighMs"])
    row["lowAtEnd"] = row["played"][-1][1] == 320


def results(runs, unfinished):
    data = relay["results"](runs, unfinished)
    totals = data["totals"]
    for key, row in {**data["foreground"], **data["rows"]}.items():
        traffic(runs[key], row)
    for key, row in data["foreground"].items():
        transfers(runs[key], row)
    for label in sorted({run["build"] for run in runs.values()}):
        again = ("extendedAgain", "afterAgain")
        for group, names in (("background", background), ("again", again), ("combined", background + again)):
            members = [data["rows"].get(label + "-" + name) for name in names]
            if all(members):
                totals[label + "-" + group] = relay["prior"]["aggregate"](members)
    return data


def verify_native():
    old, current = (read(p / "native.json") for p in (previous, folder))
    assert current["base"] == "bcc5fb26" and current["device"] == old["device"]
    assert current["builds"]["base"] == old["builds"][old["selected"]]
    assert current["frameworkUUIDs"]["base"] == old["frameworkUUIDs"][old["selected"]]
    assert current["baselineSources"] == old["playbackSources"]
    assert all(current[k] == old[k] for k in ("delegate", "probe", "edgeProbe"))
    edge = relay["previous"] / "edge.dart.template"
    assert hashlib.sha256(edge.read_bytes()).hexdigest() == current["edgeProbe"]
    assert b"Cache-Control: no-store" in edge.read_bytes()
    chosen = current["selected"]
    assert current["playbackSources"] == current[chosen + "Sources"]
    changed = {Path(k).name for k, v in current["playbackSources"].items()
               if current["baselineSources"][k] != v}
    assert changed == {"YlAvPlayerBackend.swift", "YlHlsMediaProxy.swift", "YlHlsResourceLoader.swift"}
    for alias in ("align", "busy"):
        assert current["builds"][alias] == current["builds"]["pace"]
        assert current[alias + "Sources"] == current["paceSources"]
    assert current["builds"]["late"] == current["builds"][chosen]
    assert current["lateSources"] == current["playbackSources"]
    assert current["frameworkUUIDs"][chosen] != current["frameworkUUIDs"]["pace"]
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
    for name in background:
        assert not measured["rows"]["align-" + name]["activeAtReturn"]
    for label in ("busy", "late"):
        assert measured["rows"][label + "-extended"]["backAt"] >= 41500
    for phase in ("base", "pace", native["selected"]):
        for name in background + ("extendedAgain", "afterAgain") + front:
            key = phase + "-" + name
            assert key in finished
            row = measured["foreground" if name in front else "rows"][key]
            assert row["masters"] == [0] and row.get("activeAtReturn", True)
        for name in ("background", "again", "combined", "fixed", "triggered", "front"):
            key = phase + "-" + name
            total = measured["totals"][key]
            print(key, *(total[k] for k in ("bytes", "mediaRepeat", "fullCount", "n", "ms",
                                            "highMs", "highWallMs")))
    print(len(finished), "completed,", len(failed), "incomplete")

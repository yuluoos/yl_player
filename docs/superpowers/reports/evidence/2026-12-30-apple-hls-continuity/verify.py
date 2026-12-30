"""Reconstruct the device comparison with the same byte and playback clocks as recover."""
import gzip
import hashlib
import json
from pathlib import Path
import runpy

folder = Path(__file__).resolve().parent
previous = folder.parent / "2026-12-30-apple-hls-recover"
prior = runpy.run_path(str(previous / "verify.py"))
measure = prior["measure"]
recovery = prior["recovery"]
weak = ("late", "longA", "longB", "repeat", "offset")
clean = ("cleanB", "cleanA")
high47 = "network-period-11/chunk-1-00004.m4s"


def read(path):
    if path.suffix == ".gz":
        with gzip.open(path, "rt") as f:
            return json.load(f)
    return json.loads(path.read_text())


def summarize(run):
    row = measure(run)
    recovery(row)
    requests = sorted(run["requests"], key=lambda r: r["startMs"])
    bodies = [r for r in requests if r["bodyBytesWritten"]]
    h47 = [r for r in bodies if r["asset"] == high47]
    row["high47"] = [[r["startMs"], r["endMs"], r["rangeStart"], r["bodyBytesWritten"], r["outcome"]]
                     for r in h47]
    # A reopen from zero can be cancelled before the second response is complete.
    row["restarts47"] = sum(not r["rangeStart"] for r in h47[1:])
    # Offline requests may exit before the probe parses Range. The
    # default offset of zero does not establish a restart in that case.
    row["empty47"] = [[r["startMs"], r["outcome"]] for r in requests
                      if r["asset"] == high47 and not r["bodyBytesWritten"]]
    row["repeat47"] = sum(o["bytes"] for o in row["overlaps"] if o["asset"] == high47)
    row["quickReopens"] = []
    last_complete = {}
    for r in bodies:
        name = r["asset"]
        if "/chunk-1-" not in name:
            continue
        gap = r["startMs"] - last_complete.get(name, -1000)
        if not r["rangeStart"] and 0 <= gap <= 100:
            row["quickReopens"].append([name, gap, r["bodyBytesWritten"]])
        if r["outcome"] == "complete" and r["status"] == 200:
            last_complete[name] = r["endMs"]
    assert row["videoRepeat"] == row["prefixVideo"] + row["fullVideo"] + row["suffixOverlap"]
    assert row["mediaRepeat"] == row["videoRepeat"] + row["audioRepeat"]
    row["uniqueBody"] = row["bytes"] - row["allRepeat"]
    row["fullHigh"] = sum(o["bytes"] for o in row["overlaps"] if o["track"] == 1 and o["kind"] == "full")
    # Only count transitions seen in the playing state. A low picture
    # during a seek need not extend into actual playback.
    active = [e for e in run["events"] if e["frame"] and e["s"] == "playing" and e["w"] in (320, 640)]
    row["played"] = []
    for e in active:
        if not row["played"] or row["played"][-1][1] != e["w"]:
            row["played"].append([e["p"], int(e["w"])])
    row["high47PlayedMs"] = sum(
        max(0, min(b["p"], 48000) - max(a["p"], 47000))
        for a, b in zip(run["events"], run["events"][1:])
        if a["frame"] and a["s"] == "playing" and a["w"] == 640)
    # If the player never returns to high, count the full remaining interval.
    end = row["recovery"]["highAfterResumePosition"]
    row["untilHighMs"] = max(0, (row["endPositionMs"] if end is None else end) - row["resumedAt"])
    return row


def totals(rows):
    keys = ("bytes", "uniqueBody", "allRepeat", "mediaRepeat", "videoRepeat", "audioRepeat",
            "fullCount", "fullVideo", "fullHigh", "untilHighMs", "longGapCount", "longGapBytes", "prefixVideo", "highPrefix",
            "highSuffix", "suffixOverlap", "lateHighRepeat", "repeat47", "restarts47",
            "cross", "otherVideo", "n", "ms", "highMs", "highWallMs", "afterHighMs", "recoveryMs")
    result = {k: sum(r[k] for r in rows) for k in keys}
    result["count"] = len(rows)
    result["high47PlayedMs"] = sum(r["high47PlayedMs"] for r in rows)
    result["quickReopens"] = sum(len(r["quickReopens"]) for r in rows)
    result["quickReopenBytes"] = sum(b for r in rows for _, _, b in r["quickReopens"])
    result["highEnd"] = sum(r["recovery"]["finalWidth"] == 640 for r in rows)
    result["masters"] = sum(len(r["masters"]) for r in rows)
    result["emptyAttempts47"] = sum(len(r["empty47"]) for r in rows)
    result["high47Bodies"] = sum(bool(r["high47"]) for r in rows)
    result["mediaBytes"] = {k: sum(r["mediaBytes"][k] for r in rows) for k in ("low", "high", "audio")}
    if rows and all(r["hits"] for r in rows):
        for k in ("last40HighMs", "lowBytesAfter56s", "lowReadsAfter56s"):
            result[k] = sum(r["recovery"][k] for r in rows)
    visuals = [r["visual"] for r in rows if r["visual"]]
    result["readable"] = sum(v["readable"] for v in visuals)
    result["dark"] = sum(v["dark"] for v in visuals)
    result["unavailable"] = sum(len(v["unavailableAfterPicture"]) for v in visuals)
    return result


def results(runs):
    rows = {}
    for key, run in sorted(runs.items()):
        phase, scenario = key.split("-")
        assert run["build"] == phase and scenario in clean + weak
        assert run["requests"][0]["profile"] == ("clean" if scenario in clean else "offset")
        assert not run["injections"] and bool(run["pixels"]) == (scenario != "cleanB")
        row = rows[key] = summarize(run)
        assert row["pauseMs"] >= dict(cleanA=20000, cleanB=30000, longA=18000, longB=18000).get(scenario, 12000)
        assert row["visual"] or scenario == "cleanB"
        assert 0 <= row["afterHighMs"] <= row["highMs"]
    # Keep the historical cohort distinct. It is the same signed binary as base.
    historical = read(previous / "observations.json.gz")
    history = {k: summarize(historical[k]) for k in ("tail-" + s for s in weak + clean)}
    assert history["tail-longA"]["restarts47"] == 1
    assert history["tail-longA"]["repeat47"] == 39936
    summaries = {}
    for records in (history, rows):
        for phase in sorted({k.split("-")[0] for k in records}):
            for group, scenarios in (("weak", weak), ("clean", clean), ("long", ("longA", "longB"))):
                if all(phase + "-" + s in records for s in scenarios):
                    summaries[phase + "-" + group] = totals([records[phase + "-" + s] for s in scenarios])
    # Repeat both low-activity controls on the original build. Keep
    # the other three rows and the two original trials visible.
    if all("activeBase-" + s in rows for s in ("late", "longA")):
        def matched(s):
            return rows[("activeBase-" if s in ("late", "longA") else "base-") + s]
        summaries["matched-weak"] = totals([matched(s) for s in weak])
        summaries["matched-long"] = totals([matched("longA"), matched("longB")])
    return dict(rows=rows, historical=history, totals=summaries)


def verify_native():
    native = read(folder / "native.json")
    old = read(previous / "native.json")
    assert native["device"] == old["device"] and native["base"] == "7b2c84d9"
    assert native["builds"]["base"] == old["builds"]["tail"]
    assert native["frameworkUUIDs"]["base"] == old["frameworkUUIDs"]["tail"]
    assert native["probe"] == old["probe"] and native["delegate"] == old["delegate"]
    chosen = native["selected"]
    assert native["playbackSources"] == native[chosen + "Sources"]
    changed = {Path(k).name for k, digest in native["baselineSources"].items()
               if native["playbackSources"][k] != digest}
    assert changed == {"YlAvPlayerBackend.swift", "YlHlsManifestRewriter.swift",
                       "YlHlsResourceLoader.swift", "YlHlsMediaProxy.swift"}
    assert native["builds"]["activeBase"] == native["builds"]["base"]
    assert native["frameworkUUIDs"]["activeBase"] == native["frameworkUUIDs"]["base"]
    assert native["builds"]["checkPulse"] == native["builds"]["pulse"]
    assert native["frameworkUUIDs"]["checkPulse"] == native["frameworkUUIDs"]["pulse"]
    variants = set(native["builds"]) - {"checkPulse", "activeBase"}
    assert len({native["frameworkUUIDs"][k] for k in variants}) == len(variants)
    for label in variants - {"base"}:
        assert set(native[label + "Sources"]) == set(native["playbackSources"])
    for build in native["builds"].values():
        assert all(build[key] == native["builds"]["base"][key] for key in ("audio", "video"))
    for path, digest in native["probe"].items():
        probe = folder.parent / "2026-12-29-apple-hls-keep" / path
        assert digest == hashlib.sha256(probe.read_bytes()).hexdigest()
    for k, v in old["playbackSources"].items():
        assert native["baselineSources"][k] == v
    for platform, count in (("ios", 287), ("mac", 378)):
        tests = native[platform]
        assert tests["succeeded"]
        assert len({(c[0], c[1]) for c in tests["cases"]}) == count
        assert all(c[2] == "passed" for c in tests["cases"])
        assert any("testVodAlternateAudioMatchesOnlyDeclaredRendition" in c for c in tests["cases"])
        if platform == "ios":
            covered = {c[1] for c in tests["cases"]}
            assert {"testVodProgressingHighSuffixGetsPriorityUntilReserveFalls",
                    "testVodRefilledAudioJustBeforeNormalCheckRequiresFullYieldBudget",
                    "testVodFallbackRefillRequiresHighPlaybackAndContiguousHeadroom",
                    "testVodSlowHighTailYieldRequiresAnIncompleteBodyAndFreshReserve"} <= covered
    return native


if __name__ == "__main__":
    manifest = verify_native()
    observations = read(folder / "observations.json.gz")
    suites = {"base": weak + clean, "pulse": weak, "margin": weak + clean,
              "visible": weak + clean, "protect": ("longA", "repeat"),
              "bound": weak + clean, "checkPulse": ("repeat", "offset")}
    suites.update(activeBase=("late", "longA"), scaled=("longA", "repeat"), flow=weak + clean)
    suites["combined"] = weak + clean
    suites["carry"] = weak + clean
    assert suites[manifest["selected"]] == weak + clean
    assert set(manifest["builds"]) == set(suites)
    assert set(observations) == {f"{k}-{s}" for k, scenes in suites.items() for s in scenes}
    data = results(observations)
    assert data == read(folder / "results.json")
    for k, row in data["totals"].items():
        print(k, row["bytes"], row["fullCount"], row["mediaRepeat"], row["n"], row["ms"], row["highMs"])

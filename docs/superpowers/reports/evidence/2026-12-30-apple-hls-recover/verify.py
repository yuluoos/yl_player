"""Recompute the iPhone comparison, separating incomplete and injected runs."""
import gzip
import hashlib
import json
from pathlib import Path
import runpy

folder = Path(__file__).resolve().parent
previous = folder.parent / "2026-12-29-apple-hls-keep"
# Identical probe, byte interval accounting, clocks, display and stall definitions.
prior = runpy.run_path(str(previous / "verify.py"))
measure = prior["measure"]


def observations(name):
    with gzip.open(folder / (name + ".json.gz"), "rt") as stream:
        return json.load(stream)


def stops(run):
    """Keep every failed run. Bytes from a truncated title cannot be savings."""
    events, requests = run["events"], run["requests"]
    end = events[-1]
    assert end["event"] == "end"
    assert sum(r["bodyBytesWritten"] for r in requests) == run["written"]
    high = sum(b["p"] - a["p"] for a, b in zip(events, events[1:])
               if a["frame"] and a["s"] == "playing" and a["w"] == 640)
    return dict(bytes=run["written"], n=end["n"], ms=end["ms"], highMs=high,
                position=end["p"], buffered=end["b"], status=end["s"], error=end["error"],
                masters=sum(r["asset"] == "direct-master.m3u8" for r in requests))


def pause_probe(run):
    out = stops(run)
    assert len(run["injections"]) == 1
    pos, likely = run["injections"][0]
    assert float(pos) >= 26
    events = run["events"]
    start = next(e for e in events if e["s"] == "buffering" and abs(e["p"] - float(pos) * 1000) < 250)
    moved = next((e for e in events if e["t"] > start["t"] and e["s"] == "playing" and e["frame"]
                  and e["p"] > start["p"] + 50), None)
    out.update(injectedMs=round(float(pos) * 1000), likely=likely, pausedMs=start["p"],
               aheadMs=start["b"] - start["p"],
               activeSamples=sum(p[1] == 0 for p in run["pixels"]),
               progressMs=moved["t"] - start["t"] if moved else None,
               attempts=sum(l.startswith("event=bufferedVodPause ") for l in run["diagnostics"]))
    assert out["masters"] == 1
    for entry in run["diagnostics"]:
        if entry.startswith(("event=bufferedVodPause ", "event=stallTimeout ")):
            assert "timeControl=0 itemStatus=1 rate=0.0 bufferEmpty=false" in entry
    return out


def recovery(row):
    # Identify any renewed fall after first playing high following the return.
    info = row["recovery"]
    resumed = info["highAfterResumePosition"]
    played = row["switches"]
    drops = [p for p, w in played if w == 320 and resumed is not None and p > resumed]
    info["fallbacks"] = [[p, next((t for t, w in played if t > p and w == 640), None)] for p in drops]
    # Count high overlaps even when a full replay was split into multiple responses.
    high = [o for o in row["overlaps"] if o["track"] == 1]
    row["highRepeat"] = sum(o["bytes"] for o in high)
    row["highPrefix"] = sum(o["bytes"] for o in high if o["kind"] == "prefix")
    row["highSuffix"] = sum(o["bytes"] for o in high if o["kind"] == "suffix")
    late = [o for o in high if row["hits"] and o["at"] >= 41500]
    row["lateHighRepeat"] = sum(o["bytes"] for o in late)
    row["lateHighSuffix"] = sum(o["bytes"] for o in late if o["kind"] == "suffix")


def results(runs):
    phases = ("before", "after", "batch", "finish", "reserve", "return")
    clean, weak, long = ("cleanA", "cleanB"), ("offset", "repeat", "late"), ("longA", "longB")
    expected = {f"{p}-{test}" for p in phases for test in clean + weak + long}
    private = {"freshBase": "before", "freshAfter": "after", "freshBatch": "batch", "freshFinish": "finish",
               "freshReserve": "reserve", "freshReturn": "return"}
    additional = {f"{p}-{test}" for p in private for test in ("cleanB", "longA")}
    expected.update(f"{p}-{test}" for p in ("control", "awake", "bridge", "tail") for test in weak + long)
    expected.update(("freshAwake-longA", "freshControl-longA", "near-longB", "near-late",
                     "freshTail-longA", "tail-cleanA", "tail-cleanB"))
    assert set(runs) == expected | additional | {"pilot-longB"}
    rows = {}
    for key, run in sorted(runs.items()):
        phase, test = key.split("-")
        assert run["build"] == phase and not run["injections"]
        assert run["requests"][0]["profile"] == ("clean" if test in clean else "offset")
        a = rows[key] = measure(run)
        recovery(a)
        if test in weak + long:
            # Keep the origin clock separate from the playback position.
            def initial(slot):
                uri = f"network-period-{slot // 4}/chunk-1-{slot % 4 + 1:05d}.m4s"
                return min((r for r in run["requests"] if r["asset"] == uri and r["bodyBytesWritten"]),
                           key=lambda r: r["startMs"], default=None)
            left, right = initial(22), initial(23)
            a["nextHigh23Ms"] = right["startMs"] if right is not None else None
            a["gapTo23Ms"] = right["startMs"] - left["endMs"] if left and right else None
        a["activeSamples"] = sum(px[1] == 0 for px in run["pixels"])
        a["inactiveSamples"] = sum(px[1] == 1 for px in run["pixels"])
        if test in weak + long:
            if (phase in ("before", "awake", "freshAwake", "freshControl", "near", "bridge", "tail", "freshTail")
                    or (phase == "control" and test in ("offset", "repeat", "longA"))):
                assert a["visual"] and a["visual"]["active"] > 0
                assert a["visual"]["firstActive"] is not None
        assert a["pauseMs"] >= dict(cleanA=20000, cleanB=30000, longA=18000, longB=18000).get(test, 12000)
        assert bool(run["pixels"]) == (test != "cleanB")
        assert 0 <= a["afterHighMs"] <= a["remainingMs"] and a["highMs"] >= a["afterHighMs"]
        a["pauseRestarts"] = sum(l.startswith("event=bufferedVodPause ") for l in run["diagnostics"])

    def totals(phase, tests):
        parts = [rows[f"{phase}-{test}"] if phase else rows[test] for test in tests]
        fields = ("bufferedCount", "reused", "bytes", "mediaRepeat", "videoRepeat", "audioRepeat",
                  "allRepeat", "fullCount", "fullVideo", "prefixVideo", "suffixOverlap", "fullAudioCount",
                  "fullAudio", "highRepeat", "highPrefix", "highSuffix", "lateHighRepeat", "lateHighSuffix", "otherVideo",
                  "longGapCount", "longGapBytes", "beforeHighMs", "prefixAudio", "cross", "highMs",
                  "highWallMs", "n", "ms", "recoveryMs", "afterHighMs", "remainingMs", "timeouts",
                  "pauseRestarts", "activeSamples", "inactiveSamples")
        out = {k: sum(a[k] for a in parts) for k in fields}
        if all("last40HighMs" in a["recovery"] for a in parts):
            for k in ("last40HighMs", "lowBytesAfter56s", "highBytesAfter56s", "lowReadsAfter56s"):
                out[k] = sum(a["recovery"][k] for a in parts)
            out["endedLow"] = sum(a["recovery"]["finalWidth"] == 320 for a in parts)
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
    groups["control"] = {"before": totals("control", weak + long), "return": groups["weak"]["return"]}
    failed = observations("failed-attempts")
    failures = {key: stops(run) for key, run in failed.items()}
    for key, run in failed.items():
        assert "-".join(key.split("-")[:2]) in runs and not run["injections"]
        assert failures[key]["status"] != "completed"
    # Same baseline binary. Two of the first five control runs were
    # obscured, so repeat those two with normal foreground activation.
    controls = ("control-longA", "control-repeat", "control-offset", "near-longB", "near-late")
    second = totals(None, controls)
    first_pairs = {}
    for build, label in (("awake", "secondActive"), ("bridge", "nearBridge"), ("tail", "nearTail")):
        first_pairs[build] = [t for t in weak + long
                              if all(f"{p}-{t}" not in failed for p in ("before", build))]
        for suffix, tests in (("", weak + long), ("First", first_pairs[build]),
                              ("Short", weak), ("Long", long)):
            assert tests
            groups[build + suffix] = {"before": totals("before", tests), "return": totals(build, tests)}
        groups[label] = {"before": second, "return": groups[build]["return"]}
        fresh = "fresh" + build.capitalize()
        if fresh + "-longA" in runs:
            name = "freshActive" if build == "awake" else fresh
            groups[name] = {"before": totals("freshControl", ("longA",)), "return": totals(fresh, ("longA",))}
        if build + "-cleanB" in runs:
            groups[build + "Clean"] = {"before": totals("before", clean), "return": totals(build, clean)}
    groups["nearby"] = {key: totals(p, ("longA", "repeat", "offset"))
                        for key, p in (("before", "control"), ("return", "awake"))}
    for name, old, new in (("activeBridge", "awake", "bridge"), ("bridgeTail", "bridge", "tail")):
        groups[name] = {"before": groups[old]["return"], "return": groups[new]["return"]}
    first = {}
    paired = tuple(t for t in weak + long if all(p + "-" + t not in failed for p in phases))
    assert paired
    groups["weakFirstComplete"] = {p: totals(p, paired) for p in phases}
    for p in phases + ("control", "awake", "bridge", "tail"):
        initial = [failures.get(p + "-" + t, rows[p + "-" + t]) for t in weak + long]
        first[p] = dict(completed=sum(x.get("endState") == "completed" for x in initial),
                        n=sum(x["n"] for x in initial), ms=sum(x["ms"] for x in initial))
    missing = observations("untriggered")
    excluded = {}
    missed = set()
    for key, run in missing.items():
        assert not run["injections"]
        info = stops(run)
        info["active"] = sum(p[1] == 0 for p in run["pixels"])
        info["inactive"] = sum(p[1] == 1 for p in run["pixels"])
        info["pixels"] = len(run["pixels"])
        if run.get("checks"):
            info["checks"] = run["checks"]
        excluded[key] = info
        missed.add("-".join(key.split("-")[:2]))
    probes = observations("pause")
    variants = ("Base", "After", "Batch", "Finish", "Reserve", "Return", "Tail")
    expected_probes = {f"pause{build}-{scene}" for build in variants for scene in ("cleanB", "longA")}
    assert set(probes) <= expected_probes <= set(probes) | missed
    for key, run in probes.items():
        build, scene = key.split("-")
        assert run["build"] == build
        assert run["requests"][0]["profile"] == ("clean" if scene == "cleanB" else "offset")
        assert ("UIApplicationDidEnterBackgroundNotification" in run["lifecycle"]) == (scene == "longA")
    outcomes = {k: pause_probe(r) for k, r in probes.items()}
    for scene in ("cleanB", "longA"):
        baseline = outcomes[f"pauseBase-{scene}"]
        assert baseline["error"] == "avplayer.stall_timeout" and baseline["progressMs"] is None
        for build in ("Return", "Tail"):
            candidate = outcomes[f"pause{build}-{scene}"]
            assert candidate["status"] == "completed" and candidate["activeSamples"] > 0
            assert candidate["attempts"] == 1 and candidate["progressMs"] is not None
    extra = observations("trace")
    expected_trace = {"inspect-longA", "trace-longA", "typed-late", "typed-longA"}
    assert set(extra) | (missed & expected_trace) == expected_trace
    traced = {}
    for key, run in extra.items():
        assert run["build"] == ("trace" if key == "inspect-longA" else key.split("-")[0])
        assert run["requests"][0]["profile"] == "offset"
        assert "UIApplicationDidEnterBackgroundNotification" in run["lifecycle"]
        traced[key] = dict(pause_probe(run), checks=run["checks"])
    return dict(groups=groups, rows=rows, failures=failures, firstWeak=first,
                firstCompletePairs=list(paired), activeCompletePairs=first_pairs["awake"],
                bridgeCompletePairs=first_pairs["bridge"], tailCompletePairs=first_pairs["tail"],
                trace=traced, untriggered=excluded, probes=outcomes)


def verify_builds():
    native = json.loads((folder / "native.json").read_text())
    base = json.loads((previous / "native.json").read_text())
    assert native["device"] == {"model": "iPhone 16", "os": "27.3"}
    assert native["base"] == "49bd2e47"
    assert native["baselineSources"] == base["playbackSources"]
    assert native["builds"]["control"] == native["builds"]["before"]
    assert native["builds"]["near"] == native["builds"]["before"]
    assert native["builds"]["freshControl"] == native["builds"]["freshBase"]
    assert native["builds"]["awake"] == native["builds"]["return"]
    assert native["builds"]["freshAwake"] == native["builds"]["freshReturn"]
    assert native["builds"]["before"] == base["builds"]["safe"]
    assert native["builds"]["freshBase"] == base["builds"]["freshSafe"]
    for k in ("delegate", "probe", "cacheProbe"):
        assert native[k] == base[k]
    for name, digest in native["probe"].items():
        assert hashlib.sha256((previous / name).read_bytes()).hexdigest() == digest
    changed = {Path(k).name for k, v in native["baselineSources"].items() if native["playbackSources"][k] != v}
    assert changed == {"YlAvPlayerBackend.swift", "YlHlsResourceLoader.swift", "YlHlsMediaProxy.swift",
                       "YlAppleSessionCoordinator.swift"}
    assert native["inject"] == hashlib.sha256((folder / "inject_pause.py.template").read_bytes()).hexdigest()
    assert native["traceScript"] == hashlib.sha256((folder / "trace_pause.py.template").read_bytes()).hexdigest()
    assert native["typedScript"] == hashlib.sha256((folder / "trace_type.py.template").read_bytes()).hexdigest()
    ids = native["frameworkUUIDs"]
    assert ids["control"] == ids["before"] == ids["freshBase"] and ids["after"] == ids["freshAfter"]
    assert ids["batch"] == ids["freshBatch"] and ids["finish"] == ids["freshFinish"]
    assert ids["reserve"] == ids["freshReserve"]
    assert ids["return"] == ids["freshReturn"]
    builds = ("return", "trace", "typed", "before", "pilot", "after", "batch", "finish", "reserve", "pauseBase", "pauseAfter",
              "pauseBatch", "pauseFinish", "pauseReserve", "pauseReturn")
    assert len({ids[t] for t in builds}) == len(builds)
    chosen = native["selected"]
    assert chosen == "tail"
    assert native["playbackSources"] == native[chosen + "Sources"]
    assert native["nativeTests"] == native[chosen + "Tests"]
    assert ids["bridge"] not in {ids[t] for t in builds}
    assert [Path(f).name for f, h in native["bridgeSources"].items()
            if native["readySources"][f] != h] == ["YlAvPlayerBackend.swift"]
    assert ids["tail"] not in {ids[t] for t in builds + ("bridge",)}
    assert ids["tail"] == ids["freshTail"]
    assert ids["pauseTail"] not in {ids[t] for t in builds + ("bridge", "tail")}
    assert [Path(f).name for f, h in native["tailSources"].items()
            if native["bridgeSources"][f] != h] == ["YlHlsMediaProxy.swift"]
    for build in native["builds"].values():
        assert build["video"] == build["audio"] == ["http://127.0.0.1:49381"]
    for name, count in (("ios", 277), ("mac", 378)):
        for run in ("readyNative", "bridgeNative", "tailNative"):
            pack = native[run][name]
            assert pack["succeeded"] and len(pack["cases"]) == count
            assert all(t[2] == "passed" for t in pack["cases"])
            assert {(t[0], t[1]) for t in pack["cases"]} == {(t[0], t[1]) for t in native[name]["cases"]}
        suite = native[name]
        assert suite["succeeded"] and len(suite["cases"]) == count
        assert all(c[2] == "passed" for c in suite["cases"])
        assert len({(c[0], c[1]) for c in suite["cases"]}) == count
        print(name, count)
    names = {c[1] for c in native["ios"]["cases"]}
    assert {"testVodDepartureCancelsQueuedHighOnRetirementAndReleasesOnReturn",
            "testVodBufferedInternalPauseRestartsSameItemOnceAndHonorsExplicitPause",
            "testVodSlowHighTailYieldRequiresAnIncompleteBodyAndFreshReserve",
            "testVodFallbackRefillRequiresHighPlaybackAndContiguousHeadroom",
            "testVodHighReplayOnlyOnceOnNextTimeline",
            "testVodBriefBackgroundKeepsReadyItemAndHonorsPauseAndExpiry"} <= names


if __name__ == "__main__":
    verify_builds()
    out = results(observations("observations"))
    assert out == json.loads((folder / "results.json").read_text())
    print(len(out["rows"]), "complete,", len(out["failures"]), "incomplete,",
          len(out["probes"]), "injected,", len(out["trace"]), "traced,", len(out["untriggered"]), "untriggered")
    versions = dict(out["groups"]["weak"], control=out["groups"]["control"]["before"],
                    secondActive=out["groups"]["secondActive"]["before"],
                    awake=out["groups"]["awake"]["return"], bridge=out["groups"]["bridge"]["return"],
                    tail=out["groups"]["tail"]["return"])
    for version, total in versions.items():
        print(version, {k: total[k] for k in ("bytes", "mediaRepeat", "highSuffix", "n", "ms",
                                             "highMs", "highWallMs", "last40HighMs")})

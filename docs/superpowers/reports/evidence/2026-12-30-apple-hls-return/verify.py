"""Replay the iPhone comparison from relative clocks and source byte intervals."""
import hashlib
import re
import runpy
from pathlib import Path

folder = Path(__file__).resolve().parent
previous = folder.parent / "2026-12-30-apple-hls-continuity"
prior = runpy.run_path(str(previous / "verify.py"))
read = prior["read"]
weak, clean = prior["weak"], prior["clean"]
paired = ("short", "extended")


def as_offset(run):
    # The earlier meter has only two duration profiles. Reuse the 80 s
    # accounting on a copy. Never count a fixed 41.5 s hit in the target test.
    if run["requests"][0]["profile"] != "target":
        return run
    assert all(r["profile"] == "target" for r in run["requests"])
    return dict(run, requests=[dict(r, profile="offset") for r in run["requests"]])


def summarize(run):
    row = prior["summarize"](as_offset(run))
    if run["requests"][0]["profile"] == "target":
        trigger = next((r["endMs"] for r in run["requests"] if r["asset"] == prior["high47"]
                        and r["rangeStart"] == 0 and r["outcome"] == "disconnected"
                        and r["bodyBytesWritten"] == 6144), None)
        row["targetMs"] = trigger
        row["hits"][2] = 0 if trigger is None else sum(
            r["outcome"] == "disconnected" and trigger <= r["endMs"] < trigger + 1200
            for r in run["requests"])
    # The source and the displayed picture have different clocks. Keep
    # request order separate from media positions at actual transitions.
    video = []
    for r in sorted(run["requests"], key=lambda r: r["startMs"]):
        chunk = re.fullmatch(r"network-period-(\d+)/chunk-([01])-(\d+)\.m4s", r["asset"])
        if not chunk or not r["bodyBytesWritten"]:
            continue
        p = int(chunk[1]) * 4 + int(chunk[3]) - 1
        video.append([p, int(chunk[2]), r["startMs"], r["endMs"], r["rangeStart"], r["bodyBytesWritten"]])
    row["secondSwitchReads"] = []
    for a, b in zip(video, video[1:]):
        if b[2] >= 39000 and a[1] != b[1]:
            row["secondSwitchReads"].append([a, b])
    row["fullVideoReads"] = [
        [o["asset"], o["at"], o["bytes"]] for o in row["overlaps"]
        if o["track"] != 2 and o["kind"] == "full"]
    assert len(row["fullVideoReads"]) == row["fullCount"]
    # Recovery and renewed fallback during playback, after the first
    # post-background high frame. Exclude paused and preroll pictures.
    high = row["recovery"]["highAfterResumePosition"]
    row["renewedFalls"] = [[p, next((q for q, w in row["played"] if q > p and w == 640), None)]
                           for p, width in row["played"] if width == 320 and high is not None and p > high]
    return row


def foreground(run):
    events, requests = run["events"], run["requests"]
    end = events[-1]
    assert end["event"] == "end" and end["s"] == "completed" and abs(end["p"] - 80000) < 200
    assert not run["injections"] and all(e["s"] != "paused" and e["error"] is None for e in events)
    assert "UIApplicationDidEnterBackgroundNotification" not in run["lifecycle"]
    assert sum(r["bodyBytesWritten"] for r in requests) == run["written"]
    assert all(r["profile"] == "offset" and r["ifRange"] is None for r in requests)
    active = [(a, b) for a, b in zip(events, events[1:]) if a["s"] == "playing" and a["frame"]]
    high = [(a, b) for a, b in active if a["w"] == 640]
    switch = []
    for a, _ in active:
        if not switch or a["w"] != switch[-1][1]:
            switch.append([a["p"], int(a["w"])])
    repeated = runpy.run_path(str(folder.parent / "2026-12-29-apple-hls-keep" / "verify.py"))["repeated"]
    groups = {}
    full = 0
    for r in sorted(requests, key=lambda r: r["startMs"]):
        name, length, start = r["asset"], r["bodyBytesWritten"], r["rangeStart"]
        if not length or not re.fullmatch(r"network-period-\d+/chunk-[012]-\d+\.m4s", name):
            continue
        ranges = groups.setdefault(name, [])
        previous_bytes = repeated(ranges)
        ranges.append((start, start + length))
        if ("/chunk-2-" not in name and not start and r["status"] == 200 and r["outcome"] == "complete"
                and repeated(ranges) - previous_bytes == length):
            full += 1
    return dict(bytes=run["written"], fullCount=full, mediaRepeat=sum(map(repeated, groups.values())),
                played=switch, n=end["n"], ms=end["ms"],
                highMs=sum(b["p"] - a["p"] for a, b in high),
                highWallMs=sum(b["t"] - a["t"] for a, b in high))


def results(runs, unfinished):
    rows, controls = {}, {}
    for key, run in sorted(runs.items()):
        phase, scenario = key.split("-")
        if scenario == "foreground":
            assert phase == run["build"]
            controls[key] = foreground(run)
            continue
        assert run["build"] == phase and scenario in clean + weak + paired
        target = phase.startswith("hit")
        assert run["requests"][0]["profile"] == ("target" if target else "clean" if scenario in clean else "offset")
        assert not run["injections"] and bool(run["pixels"]) == (scenario != "cleanB")
        row = rows[key] = summarize(run)
        if target:
            assert row["targetMs"] is not None and row["hits"][2] > 0
            assert row["high47"][0][2:] == [0, 6144, "disconnected"]
        minimum = dict(cleanA=20000, cleanB=30000, longA=18000, longB=18000, short=18000, extended=24750)
        assert row["pauseMs"] >= minimum.get(scenario, 12000)
        assert row["visual"] or scenario == "cleanB"
        assert 0 <= row["afterHighMs"] <= row["highMs"]
    historical = read(previous / "observations.json.gz")
    history = {k: summarize(historical[k]) for k in ("bound-" + s for s in weak + clean)}
    assert history["bound-repeat"]["renewedFalls"] == [[46019, None]]
    summaries = {}
    for records in (history, rows):
        for phase in sorted({k.split("-")[0] for k in records}):
            groups = (("weak", weak), ("clean", clean), ("long", ("longA", "longB")))
            if phase.startswith("hit"):
                groups = (("target", ("repeat", "offset")),)
            if phase.startswith("span"):
                groups = (("paired", paired),)
            for group, scenes in groups:
                keys = [phase + "-" + s for s in scenes]
                if all(k in records for k in keys):
                    group_rows = [records[k] for k in keys]
                    total = summaries[phase + "-" + group] = prior["totals"](group_rows)
                    total["unrecovered"] = sum(q is None for r in group_rows for p, q in r["renewedFalls"])
    # The first longA attempt was still playing when the 95 s observation
    # limit was reached. Retain the measured cost but keep the partial
    # title out of complete-playback byte and quality totals.
    incomplete = {}
    for key, run in unfinished.items():
        row = incomplete[key] = prior["prior"]["stops"](run)
        assert row["status"] != "completed" and key in rows
        events = run["events"]
        pause = next(e for e in events if e["s"] == "paused")
        resume = next(e for e in events if e["t"] > pause["t"] and e["s"] != "paused")
        row.update(pauseMs=resume["t"] - pause["t"], elapsedMs=events[-1]["t"],
                   pausedAt=pause["p"], actualEnd=events[-1]["event"])
    return dict(rows=rows, historical=history, totals=summaries, foreground=controls, incomplete=incomplete)


def verify_native():
    native = read(folder / "native.json")
    old = read(previous / "native.json")
    assert native["device"] == old["device"] and native["base"] == "3af68681"
    assert native["builds"]["base"] == old["builds"]["bound"]
    assert native["frameworkUUIDs"]["base"] == old["frameworkUUIDs"]["bound"]
    assert native["probe"] == old["probe"] and native["delegate"] == old["delegate"]
    chosen = native["selected"]
    assert native["playbackSources"] == native[chosen + "Sources"]
    changed = {Path(k).name for k, digest in native["baselineSources"].items()
               if native["playbackSources"][k] != digest}
    assert changed == {"YlAvPlayerBackend.swift", "YlHlsMediaProxy.swift"}
    assert hashlib.sha256((folder / "target.dart.template").read_bytes()).hexdigest() == native["targetProbe"]
    variants = {key for key in native["builds"] if not key.startswith(("hit", "span"))}
    for tag in set(native["builds"]) - variants:
        source = tag[4:] if tag.startswith("span") else tag[3:]
        assert source in variants
        assert native[tag + "Sources"] == (native["baselineSources"] if source == "base" else native[source + "Sources"])
    assert len({native["frameworkUUIDs"][k] for k in variants}) == len(variants)
    for label in variants - {"base"}:
        assert set(native[label + "Sources"]) == set(native["playbackSources"])
    for build in native["builds"].values():
        assert all(build[key] == native["builds"]["base"][key] for key in ("audio", "video"))
    for path, digest in native["probe"].items():
        probe = folder.parent / "2026-12-29-apple-hls-keep" / path
        assert digest == hashlib.sha256(probe.read_bytes()).hexdigest()
    regular = (folder.parent / "2026-12-29-apple-hls-keep" / "probe.dart.template").read_bytes()
    longer = regular.replace(b"timer.elapsedMilliseconds + 95000;", b"timer.elapsedMilliseconds + 125000;")
    assert longer != regular and hashlib.sha256(longer).hexdigest() == native["spanProbe"]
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
    native = verify_native()
    observations = read(folder / "observations.json.gz")
    pilot = ("repeat", "longA", "late")
    control = ("foreground", "repeat", "longA")
    full = weak + clean + ("foreground",)
    targeted = ("repeat", "offset")
    suites = dict(base=full, stream=weak + clean, crest=pilot, window=pilot,
                  rebuild=pilot + ("foreground",), hitbase=targeted, hitrebuild=targeted,
                  margin=control, lead=control, settle=full, hitsettle=targeted,
                  relay=full, hitrelay=targeted, spanbase=paired, spanrelay=paired)
    assert suites[native["selected"]] == full
    assert set(native["builds"]) == set(suites)
    assert set(observations) == {f"{label}-{s}" for label, scenes in suites.items() for s in scenes}
    unfinished = read(folder / "failed-attempts.json.gz")
    assert set(unfinished) == {"relay-longA"}
    data = results(observations, unfinished)
    assert data["rows"]["base-repeat"]["renewedFalls"] == [[45010, None]]
    assert data == read(folder / "results.json")
    for k, row in {**data["totals"], **data["foreground"]}.items():
        print(k, row["bytes"], row["fullCount"], row["mediaRepeat"], row["n"], row["ms"], row["highMs"])

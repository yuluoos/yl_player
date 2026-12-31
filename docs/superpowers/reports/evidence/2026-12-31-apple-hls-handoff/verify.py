"""Recompute iPhone traffic from origin intervals and quality from played media."""
import hashlib
from pathlib import Path
import runpy
import re

folder = Path(__file__).resolve().parent
previous = folder.parent / "2026-12-30-apple-hls-return"
prior = runpy.run_path(str(previous / "verify.py"))
read = prior["read"]
repeated = runpy.run_path(str(folder.parent / "2026-12-29-apple-hls-keep" / "verify.py"))["repeated"]
focus = ("before", "extended", "after")
controls = ("short", "repeat", "cleanB")
full = focus + controls + ("foreground",)
dwell = dict(before=24250, extended=24750, after=25250, short=18000, repeat=12000, cleanB=30000)


def summarize(run):
    row = prior["summarize"](run)
    # Server times are relative to the first request. Use the middle
    # of the (12 s or longer) suspension to separate request batches.
    # Keep full 200 replays distinct from an entire segment downloaded
    # again via several overlapping GETs or 206 responses.
    boundary = (row["backgroundAt"] + row["backAt"]) // 2
    old, new, lengths = {}, {}, {}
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

    # At least one complete 200 on either side establishes the size.
    # The other side can consist of multiple interrupted transfers.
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


def foreground(run):
    row = prior["foreground"](run)
    bodies = sorted((r for r in run["requests"] if r["bodyBytesWritten"]),
                    key=lambda r: r["startMs"])
    row["lastLoss"] = [
        [r["asset"], r["startMs"], r["endMs"], r["rangeStart"], r["bodyBytesWritten"], r["outcome"]]
        for r in bodies if r["endMs"] >= 48500 and r["startMs"] < 53000
    ]
    row["lowSuffixes"] = sum("/chunk-0-" in r["asset"] and r["rangeStart"] > 0 for r in bodies)
    return row


def results(runs, unfinished):
    rows, controls_only, summaries = {}, {}, {}
    for key, run in sorted(runs.items()):
        phase, scene = key.split("-")
        assert run["build"] == phase and scene in full
        assert not run["injections"] and bool(run["pixels"]) == (scene != "cleanB")
        if scene == "foreground":
            controls_only[key] = foreground(run)
            continue
        assert run["requests"][0]["profile"] == ("clean" if scene == "cleanB" else "offset")
        row = rows[key] = summarize(run)
        assert row["pauseMs"] >= dwell[scene]
        assert row["visual"] or scene == "cleanB" or key == "refill-before"

    def aggregate(keys):
        members = [rows[k] for k in keys]
        total = prior["prior"]["totals"](members)
        for field in ("acrossCount", "acrossBytes", "withinReturnVideo", "pausedAheadMs",
                      "atResumeStallMs", "laterStallMs"):
            total[field] = sum(r[field] for r in members)
        total["unrecovered"] = sum(q is None for r in members for p, q in r["renewedFalls"])
        total["refillAttempts"] = sum(len(r["restarts"]) for r in members)
        return total

    for phase in sorted({k.split("-")[0] for k in rows}):
        keys = [phase + "-" + scene for scene in focus]
        if all(k in rows for k in keys):
            summaries[phase + "-focus"] = aggregate(keys)
    if "same-after" in rows:
        summaries["matched-focus"] = aggregate(["control-before", "control-extended", "same-after"])
    if "active-after" in rows:
        summaries["active-focus"] = aggregate(["active-before", "refill-extended", "active-after"])
    incomplete = {}
    for key, run in unfinished.items():
        row = incomplete[key] = prior["prior"]["prior"]["stops"](run)
        row["routeLoss"] = sum(s.startswith("event=audioRouteLoss ") for s in run["diagnostics"])
        assert row["status"] != "completed"
    return dict(rows=rows, foreground=controls_only, totals=summaries, incomplete=incomplete)


def verify_native():
    native = read(folder / "native.json")
    old = read(previous / "native.json")
    assert native["device"] == old["device"] and native["base"] == "ccec82f2"
    assert native["builds"]["base"] == old["builds"]["spanrelay"]
    assert native["frameworkUUIDs"]["base"] == old["frameworkUUIDs"]["spanrelay"]
    for key in ("probe", "delegate", "spanProbe"):
        assert native[key] == old[key]
    chosen = native["selected"]
    assert native["playbackSources"] == native[chosen + "Sources"]
    changed = {Path(k).name for k, digest in native["baselineSources"].items()
               if native["playbackSources"][k] != digest}
    assert changed == {"YlAvPlayerBackend.swift", "YlHlsResourceLoader.swift", "YlHlsMediaProxy.swift"}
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
    for k, v in old["playbackSources"].items():
        assert native["baselineSources"][k] == v
    for platform, count in (("ios", 288), ("mac", 378)):
        tests = native[platform]
        assert tests["succeeded"]
        assert len({(c[0], c[1]) for c in tests["cases"]}) == count
        assert all(c[2] == "passed" for c in tests["cases"])
        if platform == "ios":
            covered = {c[1] for c in tests["cases"]}
            assert {"testVodProgressingHighSuffixGetsPriorityUntilReserveFalls",
                    "testVodRetiredHighRetryLeavesRoomForLowSuffix",
                    "testVodRetiredLowSuffixLeavesRoomForHighReopen",
                    "testVodHighReplayNeedsExplicitFreshness",
                    "testVodFallbackRefillRequiresHighPlaybackAndContiguousHeadroom"} <= covered
    return native


if __name__ == "__main__":
    native = verify_native()
    finished = read(folder / "observations.json.gz")
    failed = read(folder / "failed-attempts.json.gz")
    partial = read(folder / "partial.json.gz")
    assert set(partial) == {"persist-extended", "bridge-extended"}
    for run in partial.values():
        assert run["lifecycle"][-1] == "UIApplicationDidEnterBackgroundNotification"
        assert run["events"][-1]["event"] != "end"
        assert not any(e["s"] == "completed" for e in run["events"])
    reopen = native["baselineReopen"]
    assert reopen["missing"] and reopen["expectedRange"] == "bytes=4096-65535"
    assert reopen["receivedBytes"] - reopen["expectedBytes"] == 4096
    for name in ("same", "control", "day"):
        assert native["builds"][name] == native["builds"]["base"]
        assert native[name + "Sources"] == native["baselineSources"]
    assert native["builds"]["active"] == native["builds"]["refill"]
    assert native["activeSources"] == native["refillSources"]
    pilot = ("extended",)
    tests = dict(base=full, control=focus, same=("after",), day=("foreground",), sustain=pilot, pivot=pilot,
                 balance=pilot, hint=pilot, bridge=("foreground", "extended", "before"),
                 steady=("extended", "before"), refill=focus + ("foreground",), active=("before", "after"))
    assert set(tests) | {"persist"} == set(native["builds"])
    assert set(finished) == {k + "-" + name for k, names in tests.items() for name in names}
    assert set(failed) == {"steady-extended", "steady-before"}
    data = results(finished, failed)
    for name in ("base-before", "base-extended", "base-after",
                 "control-before", "control-extended", "same-after",
                 "active-before", "refill-extended", "active-after"):
        assert data["rows"][name]["activeAtReturn"], name
    for name in ("refill-before", "refill-after"):
        assert not data["rows"][name]["activeAtReturn"]
    assert all(r["masters"] == [0] for r in data["rows"].values())
    for name in ("base-foreground", "day-foreground", "refill-foreground"):
        assert data["foreground"][name]["lowSuffixes"] == 0
    assert data["rows"]["base-extended"]["acrossSegments"] == data["rows"]["refill-extended"]["acrossSegments"]
    assert data["incomplete"]["steady-extended"]["routeLoss"] == 1
    assert data["incomplete"]["steady-before"]["error"] == "avplayer.stall_timeout"
    assert data == read(folder / "results.json")
    for name, row in {**data["totals"], **data["foreground"]}.items():
        print(name, *(row[k] for k in ("bytes", "mediaRepeat", "fullCount", "n", "ms", "highMs", "highWallMs")))

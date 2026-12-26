"""Recompute iOS HLS request order, repeated payloads and displayed quality."""
import gzip
import hashlib
import importlib.util
import json
from pathlib import Path
from statistics import median

folder = Path(__file__).resolve().parent
previous = folder.with_name("2026-12-26-apple-hls-tail")
spec = importlib.util.spec_from_file_location("tail", previous / "verify.py")
tail = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tail)
read_run = tail.read_run
order = ("tail-181 weak-181 clock-181 tail-182 weak-182 shift-181 clock-182 "
         "tail-183 weak-183 clean-181 clock-183 tail-184 weak-184 shift-182 shift-183").split()


def measure(run):
    row = tail.measure(run)
    # A prefix and a complete 206 suffix can together cover a whole
    # audio fragment before a subsequent full GET starts.
    ends = {}
    repeats = []
    for q in sorted(run["requests"], key=lambda x: x["startMs"]):
        asset, size = q["asset"], q["bodyBytesWritten"]
        if "/chunk-2-" not in asset or not size:
            continue
        intervals = ends.setdefault(asset, [])
        stop = 0
        for begin, end, done in sorted(intervals):
            if done <= q["startMs"] and begin <= stop:
                stop = max(stop, end)
        if q["status"] == 200 and q["outcome"] == "complete" and stop >= size:
            repeats.append([asset, q["startMs"], size])
        intervals.append((q["rangeStart"], q["rangeStart"] + size, q["endMs"]))
    row["audioFullReopens"] = repeats
    row["audioFullReplayBytes"] = sum(q[2] for q in repeats)
    return row


def aggregate(rows):
    groups = {}
    for name in order:
        base, final = (rows[f"{v}-i-{name}"] for v in ("base", "final"))
        mode = name.split("-")[0]
        tags = ["all", mode]
        if mode != "clean":
            tags.append("double")
            if mode in ("tail", "weak", "clock"):
                tags.append("focus")
            if base["hits"] == final["hits"] == [True, True]:
                tags.append("bothHit")
            if mode != "tail":
                tags.append("timed")
            if tail.handoff.switches(base) == tail.handoff.switches(final):
                assert base["displayedBytes"] == final["displayedBytes"]
                tags.append("same")
            if (round(final["firstHigh"] / 1000) <= round(base["firstHigh"] / 1000)
                    and round(final["fall"] / 1000) >= round(base["fall"] / 1000)):
                tags.append("noLoss")
        for version, row in (("base", base), ("final", final)):
            for tag in tags:
                groups.setdefault(version + "-" + tag, []).append(row)
    result = {}
    for label, items in groups.items():
        stats = tail.handoff.reserve.offset.summary(items)
        for field in ("highWallMs", "downBytes", "earlyLow", "beforeBreak", "audioFullReplayBytes"):
            stats[field] = sum(r[field] for r in items)
        stats["both"] = sum(r["hits"] == [True, True] for r in items)
        for field in ("lowAfterHigh", "breakTime"):
            points = [r[field] for r in items if r[field] is not None]
            stats[field] = median(points) if points else None
        result[label] = stats
    return result


def verify_trials():
    trials = json.loads(gzip.decompress((folder / "trials.json.gz").read_bytes()))
    assert [int(k.split("-")[-1]) for k in trials] == list(range(191, 205))
    for key, run in trials.items():
        row = measure(run)
        assert row["state"] == "completed" and row["hits"] == [True, True]
        events = run["admissions"]
        if key.endswith("-191"):
            waits = [t for e, t, v in events if e == "WAIT18" and v.endswith("true")]
            joins = [t for e, t, v in events if e == "JOIN18"]
            assert len(waits) == len(joins) == 1 and joins[0] - waits[0] == 2621
            assert row["audio"] == 0
            audio = [q for q in run["requests"] if q["asset"] == "network-period-7/chunk-2-00001.m4s"
                     and q["bodyBytesWritten"]]
            assert [(q["rangeStart"], q["bodyBytesWritten"]) for q in audio] == [(0, 4096), (4096, 4498)]
        if "tailx" in key:
            # One audio tail per period. The eighth is the first cut.
            high = next(t for e, t, v in events if v.startswith("chunk-1-"))
            low = next(t for e, t, v in events if t > high and v.startswith("chunk-0-"))
            audio = [t for e, t, v in events if v.startswith("chunk-2-00005")][7]
            assert (low < audio) == bool(row["beforeBreak"])
            assert abs((low - audio) - (row["lowAfterHigh"] - row["breakTime"])) <= 5


def verify():
    verify_trials()
    info = json.loads((folder / "native.json").read_text())
    old = json.loads((previous / "native.json").read_text())
    assert info["base"] == "9a0db93e"
    assert info["builds"]["base"] == old["builds"]["final"]
    assert info["baselineSources"] == old["playbackSources"]
    probe = (previous / "phone_probe.dart.template").read_bytes()
    assert info["phoneProbe"] == old["phoneProbe"] == hashlib.sha256(probe).hexdigest()
    for build in info["builds"].values():
        assert build["audio"] == build["video"] == ["http://127.0.0.1:49381"]
    for platform in ("ios", "mac"):
        result = info[platform]
        assert result["succeeded"] and all(case[2] == "passed" for case in result["cases"])
        previous_tests = {tuple(r[:2]) for r in old[platform]["cases"]}
        current = {tuple(r[:2]) for r in result["cases"]}
        assert previous_tests <= current and len(current) == len(result["cases"])
        if platform == "ios":
            assert ("YlDashResourceLoaderTests", "testVodLateAudioReaderSharesPendingImmutableSuffix") in current

    raw = json.loads(gzip.decompress((folder / "observations.json.gz").read_bytes()))
    assert list(raw) == [f"{v}-i-{name}" for v in ("base", "final") for name in order]
    rows = {k: measure(run) for k, run in raw.items()}
    assert json.loads(json.dumps(rows)) == json.loads((folder / "results.json").read_text())
    for key, row in rows.items():
        version, _, mode, _ = key.split("-")
        assert row["event"] == "end" and row["state"] == "completed" and row["position"] >= 39900
        assert row["error"] is None and row["displayedBytes"] is not None
        assert row["lowStart"] and round(row["firstHigh"] / 1000) == 8
        assert row["firstCross"] == 0
        reqs = raw[key]["requests"]
        assert all(q["profile"] == mode and q["ifRange"] is None for q in reqs)
        if mode == "tail":
            assert row["tail"][0][-1] == 0
        for loss in row["interruptions"]:
            if loss["nextStart"]:
                assert loss["nextStart"] == loss["stop"] and loss["nextStatus"] == 206
    groups = aggregate(rows)
    for version in ("base", "final"):
        assert groups[version + "-focus"]["both"] == 11
        assert groups[version + "-focus"]["ms"] == 0
        for name in order:
            if name.startswith(("tail-", "clock-", "weak-")):
                assert tail.handoff.switches(rows[f"{version}-i-{name}"]) == [(320, 0), (640, 8), (320, 24)]
    assert [groups[v + "-tail"]["beforeBreak"] for v in ("base", "final")] == [4, 0]
    assert [groups[v + "-weak"]["audioFullReplayBytes"] for v in ("base", "final")] == [25782, 0]
    assert [groups[v + "-clock"]["total"] for v in ("base", "final")] == [5687551, 5630207]
    assert groups["base-focus"]["total"] - groups["final-focus"]["total"] == 61214
    assert groups["final-noLoss"]["runs"] == 14
    assert groups["final-bothHit"]["runs"] == 13
    assert groups["base-bothHit"]["total"] - groups["final-bothHit"]["total"] == 76574
    assert rows["final-i-shift-181"]["hits"] == [False, True]
    assert groups["base-all"]["n"] == groups["final-all"]["n"] == 0
    return groups


if __name__ == "__main__":
    fields = "runs total video audio audioFullReplayBytes n ms highMs highWallMs first firstHighRequest firstHigh fall cross downBytes beforeBreak both"
    print("version-profile", fields)
    for key, result in sorted(verify().items()):
        print(key, *(result[k] for k in fields.split()))

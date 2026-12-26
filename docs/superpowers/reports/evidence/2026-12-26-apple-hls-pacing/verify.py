"""Recompute iOS HLS request order, repeated payloads and displayed quality."""
import gzip
import hashlib
import importlib.util
import json
from pathlib import Path
from statistics import median

folder = Path(__file__).resolve().parent
previous = folder.with_name("2026-12-26-apple-hls-refill")
spec = importlib.util.spec_from_file_location("refill", previous / "verify.py")
refill = importlib.util.module_from_spec(spec)
spec.loader.exec_module(refill)
read_run = refill.read_run
order = ("tail-211 weak-211 tail-212 clock-211 tail-213 shift-211 "
         "tail-214 clean-211 weak-212 tail-215 clock-212 tail-216 clock-213 clock-214").split()


def measure(run):
    row = refill.measure(run)
    # Split surplus high video at the first outage. For in-flight
    # transfers use the actual prefix written at disconnection.
    high = {}
    row["slot25Start"] = next((q["startMs"] for q in sorted(run["requests"], key=lambda q: q["startMs"])
                               if q["asset"] == "network-period-6/chunk-1-00002.m4s"), None)
    row["slot26"] = 0
    for q in run["requests"]:
        if "/chunk-1-" not in q["asset"] or not q["bodyBytesWritten"]:
            continue
        path, asset = q["asset"].split("/")
        slot = 4 * int(path.split("-")[-1]) + int(asset.split("-")[-1].split(".")[0]) - 1
        cut = row["breakTime"]
        if cut is None or q["startMs"] >= cut:
            continue
        if q["endMs"] > cut and not (q["outcome"] == "disconnected" and q["endMs"] <= cut + 1200):
            continue
        # Also compare the same one-second fragment irrespective of displayed quality.
        if slot == 26:
            row["slot26"] += q["bodyBytesWritten"]
        if row["fall"] is not None and slot >= round(row["fall"] / 1000):
            high[slot] = high.get(slot, 0) + q["bodyBytesWritten"]
    row["beforeCutHigh"] = sum(high.values())
    row["prefetched"] = sorted(high.items())
    return row


def aggregate(rows):
    groups = {}
    for name in order:
        base, final = (rows[f"{v}-i-{name}"] for v in ("base", "final"))
        mode, number = name.split("-")
        tags = ["all", mode]
        if mode == "clock":
            tags.append("initialClock" if int(number) <= 212 else "extraClock")
        if mode != "clean":
            tags.append("double")
            if base["hits"] == final["hits"] == [True, True]:
                tags.append("bothHit")
            if mode != "tail":
                tags.append("timed")
            if refill.tail.handoff.switches(base) == refill.tail.handoff.switches(final):
                assert base["displayedBytes"] == final["displayedBytes"]
                tags.append("same")
                if mode == "tail":
                    tags.append("tailSame")
            if (round(final["firstHigh"] / 1000) <= round(base["firstHigh"] / 1000)
                    and round(final["fall"] / 1000) >= round(base["fall"] / 1000)):
                tags.append("noLoss")
                if mode == "tail":
                    tags.append("tailNoLoss")
        for version, row in (("base", base), ("final", final)):
            for tag in tags:
                groups.setdefault(version + "-" + tag, []).append(row)
    result = {}
    for label, items in groups.items():
        stats = refill.tail.handoff.reserve.offset.summary(items)
        for field in ("beforeCutHigh", "slot26", "highWallMs", "downBytes", "earlyLow", "beforeBreak", "audioFullReplayBytes"):
            stats[field] = sum(r[field] for r in items)
        stats["both"] = sum(r["hits"] == [True, True] for r in items)
        for field in ("lowAfterHigh", "breakTime"):
            points = [r[field] for r in items if r[field] is not None]
            stats[field] = median(points) if points else None
        result[label] = stats
    return result


def verify_trials():
    trials = json.loads(gzip.decompress((folder / "trials.json.gz").read_bytes()))
    assert [int(k.split("-")[-1]) for k in trials] == list(range(221, 226))
    for key, run in trials.items():
        row = measure(run)
        assert row["state"] == "completed" and row["hits"] == [True, True] and row["n"] == 0
        assert row["beforeBreak"] == 0 and round(row["firstHigh"] / 1000) == 8
        wait, go = [event for event in run["admissions"] if event[0] != "GET19"]
        assert wait[0] == "WAIT19" and float(wait[2]) >= 6
        assert go[0] == "GO19" and go[2] == "1"
        cap = int(key.split("x")[1])
        assert cap <= go[1] - wait[1] < cap + 60
        assert row["slot26"] == (13312 if cap == 500 else 0)


def verify():
    verify_trials()
    info = json.loads((folder / "native.json").read_text())
    old = json.loads((previous / "native.json").read_text())
    assert info["base"] == "97a55d0a"
    assert info["builds"]["base"] == old["builds"]["final"]
    assert info["baselineSources"] == old["playbackSources"]
    probe = (refill.previous / "phone_probe.dart.template").read_bytes()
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
            assert current - previous_tests == {
                ("YlDashResourceLoaderTests", "testVodHighPrefetchNeedsFreshPlaybackHeadroom"),
                ("YlDashResourceLoaderTests", "testVodSlowHighPrefetchYieldsToAudioAndReleasesOnBufferLoss"),
            }

    raw = json.loads(gzip.decompress((folder / "observations.json.gz").read_bytes()))
    assert list(raw) == [f"{v}-i-{name}" for v in ("base", "final") for name in order]
    rows = {k: measure(run) for k, run in raw.items()}
    assert json.loads(json.dumps(rows)) == json.loads((folder / "results.json").read_text())
    for key, row in rows.items():
        mode = key.split("-")[2]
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
    for label, expected in {
        "tail": (6, 180780, 16, 9, 2061),
        "tailNoLoss": (5, 157550, 15, 7, 4061),
        "clock": (4, -34564, 12, 9, 1968),
        "double": (13, 146216, 33, 23, 4043),
        "same": (6, 32768, 14, 12, 28),
    }.items():
        a, b = groups["base-" + label], groups["final-" + label]
        assert a["both"] == b["both"] == a["runs"] == b["runs"]
        assert (a["runs"], a["total"] - b["total"], a["cross"], b["cross"],
                b["highMs"] - a["highMs"]) == expected
    for row in rows.values():
        assert row["n"] == row["ms"] == row["video"] == row["audio"] == 0
        assert row["beforeCutHigh"] == row["downBytes"]
    assert groups["base-tail"]["beforeCutHigh"] == 579115
    assert groups["final-tail"]["beforeCutHigh"] == 384448
    assert [k for k, row in rows.items() if row["beforeBreak"]] == ["final-i-tail-213"]
    return groups


if __name__ == "__main__":
    fields = "runs total video audio audioFullReplayBytes n ms highMs highWallMs first firstHighRequest firstHigh fall cross downBytes beforeCutHigh slot26 beforeBreak both"
    print("version-profile", fields)
    for key, result in sorted(verify().items()):
        print(key, *(result[k] for k in fields.split()))

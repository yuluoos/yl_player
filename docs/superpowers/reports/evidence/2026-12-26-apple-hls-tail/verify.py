"""Recompute iPhone HLS transfer, switch position and stall metrics."""
import gzip
import hashlib
import importlib.util
import json
from pathlib import Path
from statistics import median

folder = Path(__file__).resolve().parent
previous = folder.with_name("2026-12-26-apple-hls-handoff")
spec = importlib.util.spec_from_file_location("handoff", previous / "verify.py")
handoff = importlib.util.module_from_spec(spec)
spec.loader.exec_module(handoff)
read_run = handoff.read_run
order = ("tail-151 weak-151 tail-152 shift-151 tail-153 audio-151 weak-152 tail-154 "
         "clean-151 tail-155 shift-152 weak-153 tail-156 clock-151 clock-152").split()


def measure(run):
    reqs = run["requests"]
    clock = reqs[0]["profile"] == "clock"
    if clock:
        # Use the same accounting as the preceding study with explicit
        # absolute cutoffs for the extra wall-clock controls.
        masked = dict(run, requests=[dict(q, profile="weak") for q in reqs])
        row = handoff.measure(masked)
        row["windows"] = [12350, 19350]
        row["hits"] = [any(q["outcome"] == "disconnected" and t <= q["endMs"] <= t + 1200
                           for q in reqs) for t in row["windows"]]
        row["beforeBreak"] = int((row["lowAfterHigh"] or float("inf")) < 12350)
    else:
        row = handoff.measure(run)
    start = row["windows"][0] if row["windows"] else None
    row["highAtBreak"] = sum("/chunk-1-" in q["asset"] and q["outcome"] == "complete"
                             and q["status"] == 200 and start is not None and q["endMs"] <= start
                             for q in reqs)
    events = run["events"]
    row["highWallMs"] = sum(b["t"] - a["t"] for a, b in zip(events, events[1:])
                            if a["w"] == 640 and a["frame"])
    row["breakTime"] = start
    return row


def aggregate(rows):
    groups = {}
    for name in order:
        base, final = (rows[f"{v}-i-{name}"] for v in ("base", "final"))
        mode = name.split("-")[0]
        tags = ["all", mode]
        if mode != "clean":
            tags.append("double")
            if mode != "clock":
                tags.append("original")
            if mode in ("weak", "shift"):
                tags.append("timed")
            if handoff.switches(base) == handoff.switches(final):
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
        stats = handoff.reserve.offset.summary(items)
        for field in ("highWallMs", "downBytes", "earlyLow", "beforeBreak", "highAtBreak"):
            stats[field] = sum(r[field] for r in items)
        stats["both"] = sum(r["hits"] == [True, True] for r in items)
        for field in ("lowAfterHigh", "breakTime"):
            points = [r[field] for r in items if r[field] is not None]
            stats[field] = median(points) if points else None
        result[label] = stats
    return result


def verify_trials():
    raw = json.loads(gzip.decompress((folder / "trials.json.gz").read_bytes()))
    assert [int(k.split("-")[-1]) for k in raw] == list(range(161, 177))
    for key, run in raw.items():
        row = measure(run)
        assert row["state"] == "completed" and row["hits"] == [True, True]
        if "tailx" in key:
            assert row["tail"][0][-1] == 0 and row["n"] == 0
        if key.endswith("-171"):
            assert round(row["fall"] / 1000) == 25 and row["cross"] == 1
            assert row["breakTime"] - row["lowAfterHigh"] == 281


def verify():
    verify_trials()
    first = json.loads(gzip.decompress((folder / "first.json.gz").read_bytes()))
    assert list(first) == [f"first-i-{name}" for name in order]
    failed = {key: measure(run) for key, run in first.items()}
    assert all(row["state"] == "completed" for row in failed.values())
    assert sum(row["ms"] for row in failed.values()) == 2556
    assert failed["first-i-clock-151"]["ms"] == 2556
    assert failed["first-i-clock-151"]["video"] == 14719 + 31162
    info = json.loads((folder / "native.json").read_text())
    old = json.loads((previous / "native.json").read_text())
    assert info["base"] == "a7dde6c0"
    assert info["builds"]["base"] == old["builds"]["final"]
    assert info["baselineSources"] == old["playbackSources"]
    probe = (folder / "phone_probe.dart.template").read_bytes()
    assert info["phoneProbe"] == hashlib.sha256(probe).hexdigest()
    original = (previous / "phone_probe.dart.template").read_text()
    assert probe.decode() == original.replace("final weak = tail", "final weak = mode == 'clock' || tail").replace(
        "fixed ? [11000] :", "mode == 'clock' ? [12350, 19350] : fixed ? [11000] :")
    for build in info["builds"].values():
        assert build["audio"] == build["video"] == ["http://127.0.0.1:49381"]
    for platform in ("ios", "mac"):
        result = info[platform]
        assert result["succeeded"] and all(case[2] == "passed" for case in result["cases"])
        previous_tests = {tuple(r[:2]) for r in old[platform]["cases"]}
        current = {tuple(r[:2]) for r in result["cases"]}
        assert previous_tests <= current and len(current) == len(result["cases"])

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
        if mode == "audio":
            audio = [b for b in row["interruptions"] if b["track"] == "audio"]
            assert [(b["asset"], b["stop"]) for b in audio] == [
                ("network-period-7/chunk-2-00003.m4s", 7168), ("network-period-8/chunk-2-00001.m4s", 8192)]
        for loss in row["interruptions"]:
            if loss["nextStart"]:
                assert loss["nextStart"] == loss["stop"] and loss["nextStatus"] == 206
    groups = aggregate(rows)
    assert groups["final-noLoss"]["runs"] == 14
    for version in ("base", "final"):
        assert groups[version + "-double"]["both"] == 14
        assert groups[version + "-all"]["ms"] == groups[version + "-all"]["n"] == 0
    for name in order:
        if name.startswith("tail"):
            base, final = (rows[f"{v}-i-{name}"] for v in ("base", "final"))
            assert final["cross"] < base["cross"] and final["total"] < base["total"]
    return groups


if __name__ == "__main__":
    fields = "runs total video audio n ms highMs highWallMs first firstHighRequest firstHigh fall cross downBytes beforeBreak both"
    print("version-profile", fields)
    for key, result in sorted(verify().items()):
        print(key, *(result[k] for k in fields.split()))

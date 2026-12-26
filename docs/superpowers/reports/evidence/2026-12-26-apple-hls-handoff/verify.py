"""Replay iPhone HLS requests and displayed rendition changes for the refill comparison."""
import gzip
import hashlib
import importlib.util
import json
from pathlib import Path
import re
from statistics import median

folder = Path(__file__).resolve().parent
previous = folder.with_name("2026-12-26-apple-hls-reserve")
spec = importlib.util.spec_from_file_location("reserve", previous / "verify.py")
reserve = importlib.util.module_from_spec(spec)
spec.loader.exec_module(reserve)
read_run = reserve.read_run
order = reserve.order
switches = reserve.offset.second.quality.switches


def measure(run):
    r = reserve.measure(run)
    reqs = run["requests"]
    mode = reqs[0]["profile"]
    windows = []
    if mode.startswith("weak"):
        windows = [11000, 19000]
    elif mode == "shift":
        windows = [9500, 17250]
    elif mode == "tail":
        start = r["tail"][0][0]
        windows = [start, start + 7000]
    elif mode == "audio":
        windows = [e["lostAt"] for e in r["interruptions"] if e["track"] == "audio"]
    else:
        assert mode == "clean"
    r["windows"] = windows
    r["hits"] = [any(q["outcome"] == "disconnected" and start <= q["endMs"] <= start + 1200
                     for q in reqs) for start in windows]
    # A GET can precede the first failed callback even when already offline.
    low = r["lowAfterHigh"]
    r["beforeBreak"] = int(bool(windows) and low is not None and low < windows[0])

    # Count actual overlapping payloads, including interrupted prefixes.
    video = {}
    for q in reqs:
        match = re.fullmatch(r"network-period-(\d+)/chunk-([01])-(\d+)\.m4s", q["asset"])
        if not match or not q["bodyBytesWritten"]:
            continue
        period, track, index = map(int, match.groups())
        slot = period * 4 + index - 1
        video.setdefault(slot, [0, 0])[track] += q["bodyBytesWritten"]
    r["overlap"] = sorted([slot, lo, hi] for slot, (lo, hi) in video.items() if lo and hi)
    assert r["cross"] == len(r["overlap"])
    r["downBytes"] = sum(hi for slot, _, hi in r["overlap"]
                         if r["fall"] is not None and slot >= round(r["fall"] / 1000))
    return r


def aggregate(rows):
    groups = reserve.offset.groups(rows)
    for name in order:
        if name.startswith("clean"):
            continue
        base, final = (rows[f"{v}-i-{name}"] for v in ("base", "final"))
        for version, item in (("base", base), ("final", final)):
            groups.setdefault((version, "double"), []).append(item)
            if (round(final["firstHigh"] / 1000) <= round(base["firstHigh"] / 1000)
                    and round(final["fall"] / 1000) >= round(base["fall"] / 1000)):
                groups.setdefault((version, "doubleNoLoss"), []).append(item)
            if switches(base) == switches(final):
                assert base["displayedBytes"] == final["displayedBytes"]
                groups.setdefault((version, "doubleSame"), []).append(item)
            if name.startswith(("weak", "shift")) and all(base["hits"] + final["hits"]):
                groups.setdefault((version, "bothHit"), []).append(item)
    result = {}
    for (version, group), items in groups.items():
        stats = reserve.offset.summary(items)
        for field in ("downBytes", "earlyLow", "beforeBreak", "highBefore7"):
            stats[field] = sum(r[field] for r in items)
        stats["both"] = sum(r["hits"] == [True, True] for r in items)
        starts = [r["lowAfterHigh"] for r in items if r["lowAfterHigh"] is not None]
        stats["lowAfterHigh"] = median(starts) if starts else None
        result[f"{version}-{group}"] = stats
    return result


def verify_trials():
    raw = json.loads(gzip.decompress((folder / "trials.json.gz").read_bytes()))
    probes = {key: measure(data) for key, data in raw.items()}
    assert len(probes) == 24
    assert sum(k.startswith("grid16-") for k in probes) == 4
    for name, row in probes.items():
        if name.startswith("grid16-"):
            assert row["state"] == "playing" and 17500 <= row["position"] <= 19500
        else:
            assert row["state"] == "completed" and row["error"] is None
    assert probes["trial16-i-weak-141"]["ms"] == 1636
    assert probes["upper16-i-shift-142"]["ms"] == 251
    assert probes["trial16-i-shift-141"]["hits"] == [False, True]
    assert probes["pulse16-i-weak-143"]["audio"] == 8387
    assert probes["pulse16-i-weak-143"]["overlappingAudio"] > 0
    for variant, index, fall in (("finish", 145, 24), ("finish", 146, 24),
                                 ("suffix", 147, 24), ("suffix", 148, 25)):
        row = probes[f"{variant}16-i-tail-{index}"]
        assert round(row["fall"] / 1000) == fall
        loss, = [b for b in row["interruptions"] if b["track"] == "video" and b["outage"] == 1]
        assert loss["nextStart"] is None


def verify():
    verify_trials()
    info = json.loads((folder / "native.json").read_text())
    old = json.loads((previous / "native.json").read_text())
    assert info["base"] == "cb89d07b"
    assert info["builds"]["base"] == old["builds"]["final"]
    assert info["baselineSources"] == old["playbackSources"]
    probe = (folder / "phone_probe.dart.template").read_bytes()
    assert info["phoneProbe"] == old["phoneProbe"] == hashlib.sha256(probe).hexdigest()
    for version in ("base", "final"):
        build = info["builds"][version]
        assert build["audio"] == build["video"] == ["http://127.0.0.1:49381"]
    for platform, count in (("ios", 215), ("mac", 378)):
        result = info[platform]
        assert result["succeeded"] and len(result["cases"]) == count
        assert all(case[2] == "passed" for case in result["cases"])
    for platform in ("ios", "mac"):
        previous_tests = {tuple(r[:2]) for r in old[platform]["cases"]}
        current = {tuple(r[:2]) for r in info[platform]["cases"]}
        assert previous_tests <= current and len(current) == len(info[platform]["cases"])
    names = {case[1] for case in info["ios"]["cases"]}
    assert {"testVodHighVideoWithAudioCoastsOnlyWithEnoughReserve",
            "testVodSecondAudioReaderGetsStreamingPrefixAndRemainingBodyOnce"} <= names

    raw = json.loads(gzip.decompress((folder / "observations.json.gz").read_bytes()))
    assert list(raw) == [f"{v}-i-{name}" for v in ("base", "final") for name in order]
    rows = {k: measure(run) for k, run in raw.items()}
    assert json.loads(json.dumps(rows)) == json.loads((folder / "results.json").read_text())
    for key, r in rows.items():
        version, _, mode, _ = key.split("-")
        assert r["event"] == "end" and r["state"] == "completed" and r["position"] >= 39900
        assert r["error"] is None and r["displayedBytes"] is not None
        assert r["lowStart"] and round(r["firstHigh"] / 1000) == 8
        assert r["firstCross"] == 0
        assert r["n"] == r["ms"] == r["audio"] == r["video"] == 0
        assert r["hits"] == ([] if mode == "clean" else [True, True])
        if version == "final" and mode in ("weak", "shift"):
            old_row = rows[key.replace("final-", "base-")]
            assert round(r["fall"] / 1000) >= round(old_row["fall"] / 1000)
            assert not r["beforeBreak"] and not r["earlyLow"]
        reqs = raw[key]["requests"]
        assert all(q["profile"] == mode and q["ifRange"] is None for q in reqs)
        if mode == "tail":
            assert r["tail"][0][-1] == 0
        if mode == "audio":
            audio = [b for b in r["interruptions"] if b["track"] == "audio"]
            assert [(b["asset"], b["stop"]) for b in audio] == [
                ("network-period-7/chunk-2-00003.m4s", 7168), ("network-period-8/chunk-2-00001.m4s", 8192)]
        for loss in r["interruptions"]:
            if loss["nextStart"]:
                assert loss["nextStart"] == loss["stop"] and loss["nextStatus"] == 206
    groups = aggregate(rows)
    assert groups["base-outages"]["beforeBreak"] == 2
    assert groups["final-outages"]["cross"] < groups["base-outages"]["cross"]
    assert groups["final-outages"]["highMs"] > groups["base-outages"]["highMs"]
    assert groups["base-same"]["runs"] == 6
    assert groups["final-same"]["total"] < groups["base-same"]["total"]
    return groups


if __name__ == "__main__":
    fields = "runs total video audio n ms highMs first firstHighRequest firstHigh fall cross downBytes beforeBreak earlyLow both"
    print("version-profile", fields)
    for key, result in sorted(verify().items()):
        print(key, *(result[k] for k in fields.split()))

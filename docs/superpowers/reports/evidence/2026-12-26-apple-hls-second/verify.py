"""Replay measurements from iPhone HLS events, origin GETs and probe-only reader traces."""
import gzip
import hashlib
import importlib.util
import json
from pathlib import Path
from statistics import median

folder = Path(__file__).resolve().parent
previous = folder.with_name("2026-12-26-apple-hls-quality")
spec = importlib.util.spec_from_file_location("quality", previous / "verify.py")
quality = importlib.util.module_from_spec(spec)
spec.loader.exec_module(quality)
read_run = quality.read_run


def measure(run):
    r = quality.measure(run)
    breaks = []
    # For each lost response with a non-empty body, classify the next actual
    # delivery. Do not treat a retry with zero bytes as a repeated transfer.
    reqs = sorted((x for x in run["requests"] if "/chunk-" in x["asset"]
                   and x["bodyBytesWritten"]), key=lambda x: x["startMs"])
    for i, req in enumerate(reqs):
        if req["outcome"] != "disconnected":
            continue
        asset = req["asset"]
        subsequent = next((x for x in reqs[i + 1:] if x["asset"] == asset), None)
        start = req["rangeStart"]
        end = start + req["bodyBytesWritten"]
        offset = subsequent["rangeStart"] if subsequent else None
        wall = req["endMs"]
        track = "audio" if "/chunk-2-" in asset else "video"
        breaks.append(dict(asset=asset, track=track, outage=1 if wall < 15000 else 2,
                           start=start, stop=end, lostAt=wall, nextStart=offset,
                           nextStatus=subsequent["status"] if subsequent else None,
                           nextTime=subsequent["startMs"] if subsequent else None))
    r["interruptions"] = breaks
    for track in ("video", "audio"):
        for outage in (1, 2):
            items = [b for b in breaks if b["track"] == track and b["outage"] == outage]
            tag = track + str(outage)
            r[tag + "Lost"] = len(items)
            r[tag + "Restart"] = sum(b["nextStart"] == 0 for b in items)
            r[tag + "Resume"] = sum(b["nextStart"] == b["stop"] for b in items)
    return r


def groups(rows):
    grouped = {}
    for key, row in rows.items():
        version, device, profile, index = key.split("-")
        buckets = [profile, "all"]
        if profile != "clean":
            buckets.append("outages")
            if version in ("base", "final"):
                pair = [rows.get(f"{v}-{device}-{profile}-{index}") for v in ("base", "final")]
                if all(pair):
                    base, candidate = pair
                    if quality.switches(base) == quality.switches(candidate):
                        assert base["displayedBytes"] == candidate["displayedBytes"]
                        buckets.extend(["same", profile + "Same"])
                    if all(p["lowStart"] and p["firstHigh"] and p["fall"] for p in pair):
                        if (round(candidate["firstHigh"] / 1000) <= round(base["firstHigh"] / 1000)
                                and round(candidate["fall"] / 1000) >= round(base["fall"] / 1000)):
                            buckets.extend(["noLoss", profile + "NoLoss"])
        for bucket in buckets:
            grouped.setdefault((version, bucket), []).append(row)
    return grouped


def summary(group):
    fields = ("total video audio before15 after15 fullAudioBytes otherAudioBytes n ms highMs "
              "displayedBytes extraBytes video1Lost video1Restart video1Resume video2Lost "
              "video2Restart video2Resume audio2Lost audio2Restart multipleAudio cross firstCross "
              "lowStart overlappingAudio overlappingVideo").split()
    result = {field: sum(item[field] for item in group) for field in fields}
    result["runs"] = len(group)
    for field in ("first", "firstHighRequest", "firstHigh", "fall"):
        values = [item[field] for item in group if item[field] is not None]
        result[field] = median(values) if values else None
    return result


def replay():
    data = json.loads(gzip.decompress((folder / "observations.json.gz").read_bytes()))
    rows = {k: measure(v) for k, v in data.items()}
    assert json.loads(json.dumps(rows)) == json.loads((folder / "results.json").read_text())
    profiles = {"clean": [], "weak": [11000, 19000], "shift": [9500, 17250]}
    expected = {"clean": 1, "weak": 7, "shift": 2}
    for version in ("base", "hold", "wide", "final"):
        assert {k for k in data if k.startswith(version + "-")} == {
            f"{version}-i-{mode}-{101 + i}" for mode, count in expected.items() for i in range(count)}
    assert len(rows) == 46
    for key, run in data.items():
        version, device, mode, index = key.split("-")
        r = rows[key]
        assert device == "i" and r["event"] == "end" and r["state"] == "completed"
        assert r["error"] is None and r["position"] >= 39900
        assert all(q["profile"] == mode and q["ifRange"] is None for q in run["requests"])
        for loss in r["interruptions"]:
            start = profiles[mode][loss["outage"] - 1]
            assert start <= loss["lostAt"] < start + 1200
        for outage, field in ((1, "before15"), (2, "after15")):
            # Confirm the time buckets really correspond to the two losses.
            assert r[field] == sum(b["stop"] - b["start"] for b in r["interruptions"]
                                   if b["track"] == "video" and b["outage"] == outage and b["nextStart"] == 0)
        if version == "observe":
            assert r["video2Restart"] == r["audio2Restart"] == 1
            for loss in r["interruptions"]:
                assert [x["requested"] for x in run["localReads"] if x["asset"] == loss["asset"]] == ["-", "-"]
    return {f"{v}-{k}": summary(g) for (v, k), g in groups(rows).items()}


def verify_transport(name):
    records = json.loads((folder / name).read_text())
    assert [r["label"] for r in records] == ["base", "new", "new", "base", "base", "new"]
    for row in records:
        copies = 2 if row["label"] == "base" else 1
        assert row["gets"] == {"/first.m4s": 1, "/video.m4s": 1 + copies, "/audio.m4s": 1 + copies}
        assert row["cut"] == 2 * 16384 + 4096 and row["mid"] == row["cut"] + 2 * 4096
        assert row["ok"] and row["bytes"] == row["cut"] + copies * (32768 + 8192)


def verify_native():
    native = json.loads((folder / "native.json").read_text())
    assert native["base"] == "dc571086"
    assert native["pairProbe"] == hashlib.sha256((folder / "RepeatProbe.swift.template").read_bytes()).hexdigest()
    dart = (previous.with_name("2026-12-26-apple-hls-resume") / "phone_probe.dart.template").read_text()
    dart = dart.replace("slow() ? 120 : 40", "name == 'direct-master.m3u8' ? 300 : (slow() ? 120 : 40)")
    assert native["phoneProbe"] == hashlib.sha256(dart.encode()).hexdigest()
    for platform, count in [("ios", 203), ("mac", 353)]:
        suite = native[platform + "-keep12"]
        cases = suite["cases"]
        assert suite["succeeded"] and len(cases) == count
        assert all(case[2] == "passed" for case in cases)
        names = {case[1] for case in cases}
        assert "testVodTwoInterruptionsRespectTheReadersNextRange" in names
        assert "testVodInterruptedAudioJoinsDuringBodyAndDiscardsTruncation" in names
        if platform == "ios":
            assert "testVodVideoReopenJoinsOnlyAfterSecondInterruption" in names
            assert "testVodUnansweredAudioRetryStreamsBeforeCompletion" in names


if __name__ == "__main__":
    verify_transport("transport.json")
    verify_transport("wide-transport.json")
    verify_native()
    for key, values in sorted(replay().items()):
        print(key, *(values[f] for f in "runs total video after15 audio n ms highMs".split()))

"""Replay HLS origin ranges, stalls and displayed quality from the paired iOS runs."""
import gzip
import hashlib
import importlib.util
import json
from pathlib import Path

folder = Path(__file__).resolve().parent
previous = folder.with_name("2026-12-26-apple-hls-offset")
spec = importlib.util.spec_from_file_location("offset", previous / "verify.py")
offset = importlib.util.module_from_spec(spec)
spec.loader.exec_module(offset)
read_run = offset.read_run
order = ("audio-121 video-121 weak-121 shift-121 weak-122 clean-121 weak-123 "
         "audio-122 weak-124 shift-122 video-122 weak-125 weak-126").split()


def measure(run):
    row = offset.measure(run)
    for loss in row["interruptions"]:
        later = [q for q in run["requests"] if q["asset"] == loss["asset"]
                 and q["startMs"] >= loss["lostAt"] and q["bodyBytesWritten"]]
        loss["fullAfterLoss"] = any(q["rangeStart"] == 0 for q in later)
        if later:
            loss["finish"] = later[-1]["endMs"]
            loss["nextBytes"] = later[0]["bodyBytesWritten"]
    return row


def aggregate(rows):
    groups = offset.groups(rows)
    for name in order:
        if name.startswith("clean"):
            continue
        pair = {v: rows[f"{v}-i-{name}"] for v in ("base", "final")}
        first, last = pair.values()
        same = offset.second.quality.switches(first) == offset.second.quality.switches(last)
        for version, row in pair.items():
            groups.setdefault((version, "double"), []).append(row)
            if same:
                assert first["displayedBytes"] == last["displayedBytes"]
                groups.setdefault((version, "doubleSame"), []).append(row)
    return {f"{v}-{group}": offset.summary(items) for (v, group), items in groups.items()}


def verify():
    info = json.loads((folder / "native.json").read_text())
    assert info["base"] == "af11d64c"
    assert info["phoneProbe"] == hashlib.sha256((folder / "phone_probe.dart.template").read_bytes()).hexdigest()
    for version in ("base", "final"):
        build = info["builds"][version]
        assert build["audio"] == build["video"] == ["http://127.0.0.1:49381"]
    for platform, count in [("ios", 209), ("mac", 354)]:
        result = info[platform]
        assert result["succeeded"] and len(result["cases"]) == count
        assert all(case[2] == "passed" for case in result["cases"])
    names = {case[1] for case in info["ios"]["cases"]}
    assert {"testVodImmutableFirstVideoAndTwoAudioLossesUseSeparatePrefixes",
            "testVodImmutableVideoPermissionDoesNotAuthorizeAudio"} <= names
    raw = json.loads(gzip.decompress((folder / "observations.json.gz").read_bytes()))
    assert list(raw) == [f"{version}-i-{name}" for version in ("base", "final") for name in order]
    rows = {k: measure(v) for k, v in raw.items()}
    assert json.loads(json.dumps(rows)) == json.loads((folder / "results.json").read_text())
    for key, r in rows.items():
        version, _, mode, _ = key.split("-")
        assert r["event"] == "end" and r["state"] == "completed" and r["position"] >= 39900
        assert r["error"] is None and r["displayedBytes"] is not None
        assert all(q["profile"] == mode and q["ifRange"] is None for q in raw[key]["requests"])
        for b in r["interruptions"]:
            if b["nextStart"]:
                assert b["nextStart"] == b["stop"] and b["nextStatus"] == 206
            if mode in ("weak", "shift"):
                start = ([11000, 19000] if mode == "weak" else [9500, 17250])[b["outage"] - 1]
                assert start <= b["lostAt"] < start + 1200
        if mode == "audio":
            audio = [b for b in r["interruptions"] if b["track"] == "audio"]
            assert [(b["asset"], b["stop"]) for b in audio] == [
                ("network-period-7/chunk-2-00003.m4s", 7168), ("network-period-8/chunk-2-00001.m4s", 8192)]
            assert [b["nextStart"] + b["nextBytes"] for b in audio] == [8387, 8591]
        if mode == "video":
            video = [b for b in r["interruptions"] if b["track"] == "video" and b["outage"] == 1]
            assert len(video) == 1 and video[0]["asset"] == "network-period-5/chunk-0-00003.m4s"
            assert video[0]["stop"] == 6144 and video[0]["nextStart"] + video[0]["nextBytes"] == 31162
    groups = aggregate(rows)
    for mode in ("outages", "double"):
        group = groups["final-" + mode]
        assert group["before15"] == group["after15"] == 0
        assert group["secondOnlySuffix"] == group["video2Lost"]
    assert groups["final-outages"]["audio"] == 0
    assert groups["final-double"]["audio"] == groups["final-double"]["fullAudioBytes"] == 371
    assert rows["final-i-video-122"]["fullAudioBytes"] == 371
    for key, row in rows.items():
        assert row["lowStart"] and round(row["firstHigh"] / 1000) == 8
        assert row["n"] == row["ms"] == 0
        for b in row["interruptions"]:
            if key.startswith("final-") and b["nextStart"] is not None:
                assert not b["fullAfterLoss"] and b["nextStart"] == b["stop"]
    return groups


if __name__ == "__main__":
    fields = "runs total before15 after15 audio n ms highMs first firstHighRequest firstHigh fall cross"
    print("version-profile", fields)
    for key, result in sorted(verify().items()):
        print(key, *(result[k] for k in fields.split()))

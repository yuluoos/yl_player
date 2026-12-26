"""Recalculate iOS HLS cutoff, duplicate delivery and rendition timing."""
import gzip
import hashlib
import importlib.util
import json
from pathlib import Path

folder = Path(__file__).resolve().parent
previous = folder.with_name("2026-12-26-apple-hls-tracks")
spec = importlib.util.spec_from_file_location("tracks", previous / "verify.py")
tracks = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tracks)
offset = tracks.offset
read_run = tracks.read_run
order = ("tail-131 weak-131 shift-131 weak-132 audio-131 weak-133 clean-131 "
         "tail-132 weak-134 shift-132 weak-135 weak-136").split()
tail = "network-period-7/chunk-2-00005.m4s"


def measure(run):
    row = tracks.measure(run)
    requests = run["requests"]
    row["tail"] = [[q["startMs"], q["endMs"], q["bodyBytesWritten"]]
                   for q in requests if q["asset"] == tail]
    row["highBytesAt7"] = sum(q["bodyBytesWritten"] for q in requests
                              if "/chunk-1-" in q["asset"] and q["endMs"] <= 7000)
    row["firstLoss"] = min((q["endMs"] for q in requests if q["outcome"] == "disconnected"),
                           default=None)
    row["lowAfterHigh"] = min((q["startMs"] for q in requests if "/chunk-0-" in q["asset"]
                               and q["startMs"] > row["firstHighRequest"]), default=None)
    row["earlyLow"] = int(row["firstLoss"] is not None and row["lowAfterHigh"] is not None
                          and row["lowAfterHigh"] < row["firstLoss"])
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
    result = {}
    for (version, group), items in groups.items():
        stats = offset.summary(items)
        for k in ("highBytesAt7", "highBefore7", "earlyLow", "audio1Lost", "audio1Resume",
                  "audio2Resume", "repeated"):
            stats[k] = sum(r[k] for r in items)
        result[f"{version}-{group}"] = stats
    return result


def verify_trials():
    trials = json.loads(gzip.decompress((folder / "trials.json.gz").read_bytes()))
    assert len(trials) == 26
    for key, run in trials.items():
        row = measure(run)
        if key.startswith("select-"):
            assert row["state"] == "completed"
        elif key.startswith("weakx"):
            assert row["event"] == "end" and row["state"] == "playing"
            assert 12000 <= row["position"] < 15000
            if key == "weakx3.375x3.625x4x4x3-141":
                assert row["firstCross"] == 0 and row["highBefore7"] == 16
        else:
            assert row["state"] == "completed"
            assert row["firstCross"] == (1 if key.startswith("half-") else 4)


def verify():
    verify_trials()
    info = json.loads((folder / "native.json").read_text())
    assert info["base"] == "944e6751"
    assert info["phoneProbe"] == hashlib.sha256((folder / "phone_probe.dart.template").read_bytes()).hexdigest()
    for version in ("base", "final"):
        build = info["builds"][version]
        assert build["audio"] == build["video"] == ["http://127.0.0.1:49381"]
    for platform, count in [("ios", 213), ("mac", 354)]:
        result = info[platform]
        assert result["succeeded"] and len(result["cases"]) == count
        assert all(case[2] == "passed" for case in result["cases"])
    names = {case[1] for case in info["ios"]["cases"]}
    assert {"testVodAlternateAudioOpensReserveAfterVariantSelection",
            "testVodLateAudioReaderJoinsRetryWithoutReplayingCompletedBody",
            "testVodAudioRetryDoesNotWaitOutDepletedReserve",
            "testVodAudioJoinNeedsRecentContiguousPlaybackReserve"} <= names
    raw = json.loads(gzip.decompress((folder / "observations.json.gz").read_bytes()))
    assert list(raw) == [f"{version}-i-{name}" for version in ("base", "final") for name in order]
    rows = {k: measure(v) for k, v in raw.items()}
    assert json.loads(json.dumps(rows)) == json.loads((folder / "results.json").read_text())
    for key, r in rows.items():
        version, _, mode, _ = key.split("-")
        assert r["event"] == "end" and r["state"] == "completed" and r["position"] >= 39900
        assert r["error"] is None and r["displayedBytes"] is not None
        assert r["n"] == r["ms"] == r["firstCross"] == r["video"] == 0
        assert r["lowStart"] and round(r["firstHigh"] / 1000) == 8
        assert r["highBefore7"] == (14 if version == "base" else 16)
        expected = 371 if mode == "tail" and version == "base" else 0
        assert r["audio"] == r["fullAudioBytes"] == expected
        if mode != "clean" and version == "final":
            baseline = rows[key.replace("final-", "base-")]
            assert round(r["fall"] / 1000) >= round(baseline["fall"] / 1000)
            assert r["highMs"] > baseline["highMs"]
        reqs = raw[key]["requests"]
        assert all(q["profile"] == mode and q["ifRange"] is None for q in reqs)
        breaks = []
        if mode == "weak":
            breaks = [11000, 19000]
        if mode == "shift":
            breaks = [9500, 17250]
        if mode == "tail":
            first = r["tail"][0][0]
            assert r["tail"][0][-1] == 0
            assert [size for _, _, size in r["tail"] if size] == [371] * (2 if version == "base" else 1)
            breaks = [first, first + 7000]
        if mode == "audio":
            audio = [b for b in r["interruptions"] if b["track"] == "audio"]
            assert [(b["asset"], b["stop"]) for b in audio] == [
                ("network-period-7/chunk-2-00003.m4s", 7168), ("network-period-8/chunk-2-00001.m4s", 8192)]
            breaks = [b["lostAt"] for b in audio]
        for start in breaks:
            assert any(q["outcome"] == "disconnected" and start <= q["endMs"] <= start + 1200 for q in reqs)
        for b in r["interruptions"]:
            if b["nextStart"]:
                assert b["nextStart"] == b["stop"] and b["nextStatus"] == 206
    return aggregate(rows)


if __name__ == "__main__":
    fields = "runs total video audio fullAudioBytes n ms highMs first firstHighRequest firstHigh fall cross highBefore7 earlyLow"
    print("version-profile", fields)
    for key, result in sorted(verify().items()):
        print(key, *(result[k] for k in fields.split()))

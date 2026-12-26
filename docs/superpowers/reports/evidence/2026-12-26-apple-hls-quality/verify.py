"""Recompute HLS traffic, stalls and displayed quality for each complete playback."""
import gzip
import hashlib
import importlib.util
import json
from pathlib import Path
from statistics import median

folder = Path(__file__).resolve().parent
previous = folder.with_name("2026-12-26-apple-hls-repeat")
spec = importlib.util.spec_from_file_location("repeat", previous / "verify.py")
prior = importlib.util.module_from_spec(spec)
spec.loader.exec_module(prior)
read_run = prior.read_run


def measure(run):
    r = prior.measure(run)
    fall = next((p for w, p in r["widths"] if w == 320 and r["firstHigh"] is not None
                 and p > r["firstHigh"]), None)
    # Do not mix the interruption that prompted a re-read with a later
    # replacement. The origin log's interval is half-open.
    first, later = 0, 0
    by_asset = {}
    for req in sorted(run["requests"], key=lambda x: x["startMs"]):
        if not req["bodyBytesWritten"] or "/chunk-" not in req["asset"] or "/chunk-2-" in req["asset"]:
            continue
        rows = by_asset.setdefault(req["asset"], [])
        start = req["rangeStart"]
        stop = start + req["bodyBytesWritten"]
        end = rows[-1][1] if rows else 0
        assert start <= end
        for a, b, t in rows:
            size = max(0, min(stop, b) - max(start, a))
            if t < 15000:
                first += size
            else:
                later += size
        if stop > end:
            rows.append((end, stop, req["endMs"]))
    assert first + later == r["video"]

    def high_before(ms):
        return sum("/chunk-1-" in req["asset"] and req["status"] == 200 and
                   req["outcome"] == "complete" and req["endMs"] <= ms for req in run["requests"])

    # A response starting inside the interrupted low segment indicates
    # that a positive Range offset made it to the controlled origin.
    offsets = [req["rangeStart"] for req in run["requests"]
               if "/chunk-0-" in req["asset"] and req["status"] == 206 and req.get("rangeStart")
               and req["bodyBytesWritten"] and 11000 <= req["startMs"] < 15000]
    audio34 = next((req["startMs"] for req in run["requests"]
                    if req["asset"] == "network-period-8/chunk-2-00002.m4s"
                    and req["bodyBytesWritten"]), None)
    # Count extra full bodies separately from an interrupted prefix.
    # Counting by the first response alone would assign a prefix twice
    # when it was followed by two full responses for the same audio.
    completed_audio = {}
    for req in run["requests"]:
        if ("/chunk-2-" in req["asset"] and req["status"] == 200
                and req["outcome"] == "complete"):
            completed_audio.setdefault(req["asset"], []).append(req["bodyBytesWritten"])
    repeated = sum(sum(sizes[1:]) for sizes in completed_audio.values())
    assert 0 <= repeated <= r["audio"]
    return dict(r, fullAudioBytes=repeated, otherAudioBytes=r["audio"] - repeated, fall=fall, before15=first, after15=later, highBefore7=high_before(7000),
                lowOffsets=offsets, audio34=audio34,
                highBeforeShift=high_before(9500))


def switches(row):
    return [(w, round(p / 1000)) for w, p in row["widths"]]


def groups(rows):
    out = {}
    for k, row in rows.items():
        version, device, mode, index = k.split("-")
        buckets = [mode, "all"]
        if mode != "clean":
            buckets.append("outages")
        if device == "i" and mode == "weak":
            buckets.append("scheduled" if int(index) <= 86 else "additional")
            if row["fall"] is not None:
                buckets.append(f"fall{round(row['fall'] / 1000)}")
            if row["lowOffsets"]:
                buckets.append("lowRange")
        if version in ("base", "final"):
            peer = "final" if version == "base" else "base"
            other = rows.get(f"{peer}-{device}-{mode}-{index}")
            if other:
                if row["lowStart"] and other["lowStart"]:
                    buckets.append("lowStart")
                    if mode != "clean":
                        buckets.append(mode + "Low")
                if mode != "clean" and switches(row) == switches(other):
                    assert row["displayedBytes"] == other["displayedBytes"]
                    buckets.extend(["sameQuality", mode + "Same"])
                if mode != "clean" and row["lowStart"] and other["lowStart"] and row["fall"] and other["fall"]:
                    base, final = (row, other) if version == "base" else (other, row)
                    if round(final["fall"] / 1000) >= round(base["fall"] / 1000):
                        buckets.append(mode + "NoEarlier")
        for bucket in buckets:
            out.setdefault((device, bucket, version), []).append(row)
    return out


def interrupted_low_reads(raw, version):
    """For each interrupted iPhone transfer find the next nonempty GET of the same segment."""
    counts = {}
    for key, run in raw.items():
        if not key.startswith(f"{version}-i-weak-"):
            continue
        reqs = sorted((r for r in run["requests"]
                       if "/chunk-0-" in r["asset"] and r["bodyBytesWritten"]),
                      key=lambda r: r["startMs"])
        for index, req in enumerate(reqs):
            if req["outcome"] != "disconnected":
                continue
            nxt = next(r for r in reqs[index + 1:] if r["asset"] == req["asset"])
            if nxt["status"] == 206:
                assert nxt["rangeStart"] == req["rangeStart"] + req["bodyBytesWritten"]
            else:
                assert nxt["status"] == 200 and nxt["rangeStart"] == 0
            outage = 1 if req["endMs"] < 15000 else 2
            counts.setdefault((outage, nxt["status"]), []).append(nxt["startMs"])
    return counts


def verify():
    raw = json.loads(gzip.decompress((folder / "observations.json.gz").read_bytes()))
    expected = json.loads((folder / "results.json").read_text())
    assert set(raw) == set(expected)
    expected_keys = set()
    for version in ("base", "final"):
        for mode, count in [("weak", 2), ("shift", 6), ("clean", 1)]:
            expected_keys.update(f"{version}-h-{mode}-{i}" for i in range(81, 81 + count))
    sizes = {"base": 10, "final": 10, "short": 10, "step": 10, "yield": 10, "ramp": 2, "grow": 2}
    for version, weak in sizes.items():
        cases = [("weak", weak), ("shift", 1 if weak == 2 else 2), ("clean", 0 if weak == 2 else 1)]
        for mode, count in cases:
            expected_keys.update(f"{version}-i-{mode}-{i}" for i in range(81, 81 + count))
    expected_keys.update({"control-h-shift-91", "recheck-h-shift-91"})
    expected_keys.update({"reference-h-shift-92", "retained-h-shift-92"})
    assert set(raw) == expected_keys
    for key, run in raw.items():
        _, device, mode, _ = key.split("-")
        metrics = measure(run)
        assert json.loads(json.dumps(metrics)) == expected[key], key
        assert metrics["event"] == "end" and metrics["state"] == "completed", key
        assert metrics["position"] >= 39900 and metrics["first"] is not None, key
        assert not any(r.get("ifRange") or r.get("strongETag") for r in run["requests"]), key
        if device == "i":
            assert all(r["profile"] == mode for r in run["requests"]), key
            master = next(r for r in run["requests"] if r["asset"] == "direct-master.m3u8")
            assert master["endMs"] - master["startMs"] >= 299, key
        if mode != "clean":
            for t in ([11000, 19000] if mode == "weak" else [9500, 17250]):
                assert any(r["outcome"] == "disconnected" and t - 25 <= r["endMs"] <= t + 1250
                           for r in run["requests"]), key
    native = json.loads((folder / "native.json").read_text())
    prev = json.loads((previous / "native.json").read_text())
    for platform in ("h", "i"):
        builds = "builds-" + platform
        assert prev[builds]["final"] == native[builds]["base"]
        assert {"base", "final"} <= native[builds].keys()
    assert {"recheck", "retained"} <= native["builds-h"].keys()
    patch = gzip.decompress((folder / "iphone.patch.gz").read_bytes())
    assert hashlib.sha256(patch).hexdigest() == native["patchDigest"]
    assert {Path(k).name for k, v in native["baselineSources"].items()
            if native["retainedSources"][k] != v} == {"YlAvPlayerBackend.swift"}
    test = native["mac-kept11"]
    assert test["succeeded"] and len(test["cases"]) == 3
    assert all(t[1:3] == ["testFastVodOpeningTargetExpiresBeforeFillingReserve", "passed"]
               for t in test["cases"])
    assert prev["macPlaybackSources"] == native["baselineSources"]
    assert prev["phoneProbe"] == native["phoneProbe"]
    for suite, size in [("mac-step11", 352), ("ios-step11", 199), ("ios-short11", 199), ("mac-yield11", 352),
                        ("mac-lock11", 352), ("ios-lock11", 200), ("mac-join11", 352), ("ios-join11", 201)]:
        assert native[suite]["succeeded"]
        tests = native[suite]["cases"]
        assert len(tests) == size and all(t[2] == "passed" for t in tests)
    # Preserve the failed intermediate simulator run as well as the reruns.
    failed = native["ios-yield11"]
    assert not failed["succeeded"] and len(failed["cases"]) == 200
    assert [t[1] for t in failed["cases"] if t[2] != "passed"] == [
        "testAvPlayerErrorLogCollectorBoundsBlockedLogReads"]
    assert native["macPlaybackSources"] == native["iosCandidateSources"]["step"]
    assert native["phonePlaybackSources"] == native["iosCandidateSources"]["final"]
    assert native["phonePlaybackSources"] == native["playbackSources"]
    assert {Path(k).name for k, v in native["macPlaybackSources"].items()
            if v != native["phonePlaybackSources"][k]} == {"YlHlsMediaProxy.swift"}
    assert {Path(k).name for k, v in native["lockedSources"].items()
            if v != native["phonePlaybackSources"][k]} == {"YlHlsMediaProxy.swift"}
    for key, value in native["phonePlaybackSources"].items():
        assert value == native["nativeTests"][key]
    print(len(raw), "verified")
    for version in ("base", "final"):
        for (outage, status), values in sorted(interrupted_low_reads(raw, version).items()):
            print("i weak", version, "outage", outage, "HTTP", status,
                  "count", len(values), "start ms", min(values), max(values))
    fields = ("total", "audio", "video", "before15", "after15", "highMs", "n", "ms", "firstCross", "cross", "highBefore7", "highBeforeShift",
              "multipleAudio", "fullAudioBytes", "otherAudioBytes")
    print("device group version count", *fields, "medianFirst medianHighRequest medianHighPosition medianFall medianAudio34")
    for k, rows in sorted(groups(expected).items()):
        def mid(field):
            values = [r[field] for r in rows if r[field] is not None]
            return median(values) if values else None
        print(*k, len(rows), *(sum(r[f] for r in rows) for f in fields),
              *(mid(f) for f in ("first", "firstHighRequest", "firstHigh", "fall", "audio34")))


if __name__ == "__main__":
    verify()

"""Recompute the Apple low-start and repeat-outage comparisons from local logs."""
import gzip
import importlib.util
import json
from pathlib import Path
import re
from statistics import median

folder = Path(__file__).resolve().parent
previous = folder.with_name("2026-12-26-apple-hls-overlap")
spec = importlib.util.spec_from_file_location("overlap", previous / "verify.py")
prior = importlib.util.module_from_spec(spec)
spec.loader.exec_module(prior)
read_run = prior.read_run


def displayed_bytes(metrics, deliveries):
    """Estimate the selected encoding at the midpoint of each 1 s slot.

    Count coverage only within this run of the fixed fixture. A disconnected
    prefix and a later 206 can cover a slot without any full 200 in the log.
    This is byte accounting, independent of how the player handles a retry.
    """
    if metrics["state"] != "completed":
        return None
    selected = 0
    for slot in range(40):
        width = next((w for w, pos in reversed(metrics["widths"]) if pos <= 1000 * slot + 500), None)
        if width not in (320, 640):
            return None
        asset = f"network-period-{slot // 4}/chunk-{int(width == 640)}-{slot % 4 + 1:05}.m4s"
        group = deliveries.get(asset, [])
        end = 0
        for row in sorted(group, key=lambda r: r["rangeStart"]):
            if row["rangeStart"] > end:
                return None
            end = max(end, row["rangeStart"] + row["bodyBytesWritten"])
        if not any(r["outcome"] == "complete" and r["rangeStart"] + r["bodyBytesWritten"] == end
                   for r in group):
            return None
        selected += end
    assert metrics["selected"] in (None, selected)
    return selected


def measure(run):
    metrics = prior.measure(run)
    first_request = None
    deliveries = {}
    initial_low = {}
    overlap_bytes = 0
    left_high = False
    for row in sorted(run["requests"], key=lambda r: r["startMs"]):
        name = row["asset"]
        if not re.fullmatch(r"network-period-\d+/chunk-[01]-\d+\.m4s", name) or not row["bodyBytesWritten"]:
            continue
        deliveries.setdefault(name, []).append(row)
        if "/chunk-1-" in name:
            if first_request is None:
                first_request = row["startMs"]
            if not left_high:
                overlap_bytes += initial_low.pop(name.replace("/chunk-1-", "/chunk-0-"), 0)
        elif first_request is None:
            initial_low[name] = initial_low.get(name, 0) + row["bodyBytesWritten"]
        else:
            left_high = True
    # Distinguish the first re-read of an interrupted response from later
    # reopens. Do not count bytes first reached by the last request.
    third_bytes = 0
    for group in deliveries.values():
        end = 0
        for i, row in enumerate(group):
            start = row["rangeStart"]
            stop = start + row["bodyBytesWritten"]
            assert start <= end, row["asset"]
            if i >= 2:
                third_bytes += max(0, min(stop, end) - start)
            end = max(end, stop)
    shown = displayed_bytes(metrics, deliveries)
    # Two transfers can be unavoidable after a lost response with no validator.
    # Record extra whole or partial GETs beyond the original and first restart.
    return dict(metrics, thirdReadBytes=third_bytes, displayedBytes=shown,
                extraBytes=None if shown is None else metrics["videoBytes"] - shown,
                firstHighRequest=first_request, firstOverlapLowBytes=overlap_bytes,
                triple=sum(len(group) >= 3 for group in deliveries.values()),
                multipleComplete=sum(sum(x["outcome"] == "complete" and x["status"] == 200
                                         for x in group) > 1 for group in deliveries.values()),
                firstHighPlaylistRequest=next((r["startMs"] for r in run["requests"]
                                      if r["asset"] == "direct-1.m3u8"), None))


def groups(outputs):
    result = {}
    for key, row in outputs.items():
        version, device, mode, index = key.split("-")
        if version in ("matrix", "pulse"):
            continue
        categories = [mode, "all"]
        if mode != "clean":
            categories.append("outages")
        if version in ("base", "final"):
            peer = "base" if version == "final" else "final"
            if row["lowStart"] and outputs[f"{peer}-{device}-{mode}-{index}"]["lowStart"]:
                categories.append("bothLow")
        for group in categories:
            result.setdefault((device, group, version), []).append(row)
    return result


def verify():
    raw = json.loads(gzip.decompress((folder / "observations.json.gz").read_bytes()))
    expected = json.loads((folder / "results.json").read_text())
    assert len(raw) == 117 and raw.keys() == expected.keys()
    for key, run in raw.items():
        version, device, mode, index = key.split("-")
        row = measure(run)
        assert json.loads(json.dumps(row)) == expected[key], key
        assert not any(r.get("ifRange") or r.get("strongETag") for r in run["requests"]), key
        if mode == "target" and version in ("base", "final"):
            assert any(x["asset"] == "network-period-6/chunk-0-00004.m4s"
                       and x["bodyBytesWritten"] == 26624 and x["outcome"] == "disconnected"
                       for x in run["requests"]), key
        if version in ("base", "final"):
            assert row["extraBytes"] is not None and row["extraBytes"] >= row["video"], key
        if device == "i":
            assert all(x["profile"] == mode for x in run["requests"]), key
            master = next(x for x in run["requests"] if x["asset"] == "direct-master.m3u8")
            assert master["endMs"] - master["startMs"] >= 299, key
        assert row["event"] == "end" and row["first"] is not None, key
        if version in ("matrix", "pulse"):
            assert row["position"] >= 9000 and row["state"] == "playing", key
            continue
        assert row["state"] == "completed" and row["position"] >= 39900, key
    for v in ("base", "final"):
        for d in ("i", "h"):
            for scenario, count in [("weak", 3), ("shift", 3), ("clean", 2 if d == "i" else 1),
                                    ("target", 2 if d == "h" else 0)]:
                for i in range(51, 51 + count):
                    assert f"{v}-{d}-{scenario}-{i}" in raw
    native = json.loads((folder / "native.json").read_text())
    for suite, size in [("ios-nine", 199), ("mac-nine", 351), ("mac-join9", 351), ("ios-join9", 199)]:
        assert native[suite]["succeeded"]
        tests = native[suite]["cases"]
        assert len(tests) == size and all(t[2] == "passed" for t in tests)
    for path, digest in native["macPlaybackSources"].items():
        assert native["nativeTests"][path] == digest
    for group in ("base", "final"):
        phone = groups(expected)["i", "bothLow", group]
        assert len(phone) == 7
        assert all(r["widths"][0][0] == 320 and r["upgraded"] for r in phone)
    print(len(raw), "verified")
    print("device group version count total video audio lowStart firstCross firstOverlapLowBytes cross highMs n ms triple multipleComplete first medianHighRequest medianHighPosition firstHigh")
    for key, rows in sorted(groups(expected).items()):
        fields = ("total", "video", "audio", "lowStart", "firstCross", "firstOverlapLowBytes", "cross",
                  "highMs", "n", "ms", "triple", "multipleComplete")
        print(*key, len(rows), *(sum(r[k] for r in rows) for k in fields),
              median(r["first"] for r in rows), median(r["firstHighRequest"] for r in rows),
              median(r["firstHigh"] for r in rows), [r["firstHigh"] for r in rows])


if __name__ == "__main__":
    verify()

"""Recalculate per-run and grouped HLS counters from anonymized origin and player logs."""
import gzip
import importlib.util
import json
from pathlib import Path
import re
from statistics import median

folder = Path(__file__).resolve().parent
previous = folder.with_name("2026-12-26-apple-hls-resume")
spec = importlib.util.spec_from_file_location("resume", previous / "verify.py")
prior = importlib.util.module_from_spec(spec)
spec.loader.exec_module(prior)
read_run = prior.read_run


def measure(run):
    result = prior.measure(run)
    first_high = next((p for w, p in result["widths"] if w == 640), None)
    # Select the displayed encoding at the midpoint of each 1 s video slot.
    # Derive its size only from that run's complete, full GETs.
    sizes = {}
    video = 0
    by_origin = {}
    earlier = {}
    full_requests_only = True
    for req in sorted(run["requests"], key=lambda row: row["startMs"]):
        name = req["asset"]
        if not re.fullmatch(r"network-period-\d+/chunk-[01]-\d+\.m4s", name):
            continue
        video += req["bodyBytesWritten"]
        if req["bodyBytesWritten"]:
            if req["rangeStart"] != 0:
                full_requests_only = False
            if name in earlier:
                old = earlier[name]
                key = old["outcome"] + ("-low" if "/chunk-0-" in name else "-high")
                by_origin[key] = by_origin.get(key, 0) + min(old["bodyBytesWritten"], req["bodyBytesWritten"])
            if name not in earlier or earlier[name]["bodyBytesWritten"] <= req["bodyBytesWritten"]:
                earlier[name] = req
        if req["outcome"] == "complete" and req["status"] == 200 and req["bodyBytesWritten"]:
            sizes[name] = req["bodyBytesWritten"]
    selected = 0
    for slot in range(40):
        width = next((w for w, p in reversed(result["widths"]) if p <= slot * 1000 + 500), None)
        name = f"network-period-{slot // 4}/chunk-{int(width == 640)}-{slot % 4 + 1:05}.m4s"
        if width is None or name not in sizes:
            selected = None
            break
        selected += sizes[name]
    # Attribute a repeated prefix to the longest preceding transfer.
    # Range reads are counted by the shared interval counter only.
    if full_requests_only:
        assert sum(by_origin.values()) == result["video"]
    return dict(result, priorVideoOutcome=by_origin if full_requests_only else None,
                firstHigh=first_high, videoBytes=video, selected=selected,
                excess=None if selected is None else video - selected)


def verify():
    runs = json.loads(gzip.decompress((folder / "observations.json.gz").read_bytes()))
    expected = json.loads((folder / "results.json").read_text())
    assert len(runs) == 81 and runs.keys() == expected.keys()
    for platform, indices in [("i", (41, 42, 43, 44)), ("h", (431,))]:
        for idx in indices:
            for mode in (["weak", "shift"] if idx in (43, 44) else ["weak", "shift", "clean"]):
                for version in ("base", "final"):
                    assert f"{version}-{platform}-{mode}-{idx}" in runs
    for version in ("base", "final"):
        for idx in (432, 433):
            assert f"{version}-h-shift-{idx}" in runs
    for name in runs:
        if name.startswith("base-h-"):
            assert name.replace("base-", "highMac-") in runs
    native = json.loads((folder / "native.json").read_text())
    for label, count in [("ios-anchor", 198), ("mac-guard", 350)]:
        suite = native[label]
        assert suite["succeeded"] and len(suite["cases"]) == count
        assert all(case[2] == "passed" for case in suite["cases"])
    groups = {}
    for name, run in runs.items():
        version, device, mode, index = name.split("-")
        result = measure(run)
        assert json.loads(json.dumps(result)) == expected[name], name
        for req in run["requests"]:
            assert not req.get("ifRange") and not req.get("strongETag"), name
            if device == "i":
                assert req["profile"] == mode, name
        if version.startswith("stress"):
            print("concurrent builds", name, result["event"], result["state"], result["ms"])
            continue
        if version.startswith("paired") and result["state"] != "completed":
            print("incomplete", name, result["event"], result["state"])
            continue
        assert result["event"] == "end" and result["state"] == "completed", name
        if version in ("base", "final"):
            assert result["first"] is not None and result["position"] >= 39900, name
            if device == "i":
                assert result["selected"] is not None
                # Both versions only repeated unvalidated low-rate prefixes.
                assert result["priorVideoOutcome"] == (
                    {"disconnected-low": result["video"]} if result["video"] else {}
                ), name
                assert f"independent-i-{mode}-{index}" in runs
            for peer in ("base", "final"):
                assert f"{peer}-{device}-{mode}-{index}" in runs
        for group in [mode, "all"] + ([] if mode == "clean" else ["outages"]):
            groups.setdefault((device, group, version), []).append(result)
    print(len(runs), "verified")
    keys = ["total", "video", "audio", "firstCross", "cross", "lowStart", "upgraded",
            "highMs", "n", "ms", "videoBytes", "selected", "excess"]
    print("device profile version count", *keys, "medianFirst", "firstHigh")
    for key, rows in sorted(groups.items()):
        def total(field):
            return None if any(r[field] is None for r in rows) else sum(r[field] for r in rows)
        print(*key, len(rows), *map(total, keys), median(r["first"] for r in rows),
              [r["firstHigh"] for r in rows])


if __name__ == "__main__":
    verify()

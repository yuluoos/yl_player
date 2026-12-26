"""Recompute per-run bytes, initial quality and recovery for Apple HLS."""
from pathlib import Path
import gzip
import importlib.util
import json
import re
from statistics import median

folder = Path(__file__).resolve().parent
previous = folder.with_name("2026-12-26-apple-hls-low-start")
spec = importlib.util.spec_from_file_location("low_start", previous / "verify.py")
prior = importlib.util.module_from_spec(spec)
spec.loader.exec_module(prior)
read_run = prior.read_run


def groups(rows):
    grouped = prior.groups(rows)
    for key, row in rows.items():
        version, device, mode, index = key.split("-")
        if version not in ("base", "final"):
            continue
        peer = "base" if version == "final" else "final"
        other = rows[f"{peer}-{device}-{mode}-{index}"]
        # Same encoding for each one-second video segment of the fixture.
        def switches(r):
            return [(width, round(ms / 1000)) for width, ms in r["widths"]]
        if mode != "clean" and switches(row) == switches(other):
            assert row["displayedBytes"] == other["displayedBytes"]
            grouped.setdefault((device, "sameQuality", version), []).append(row)
        if device != "i":
            continue
        same = row["lowStart"] and other["lowStart"]
        buckets = []
        if int(index) <= 73:
            buckets.append("initial")
        if mode == "weak":
            buckets.append("weakInitial" if int(index) <= 73 else "weakExtra")
            if same:
                buckets.append("weakBothLow")
        if mode != "clean" and same:
            buckets.append("outagesBothLow")
        for name in buckets:
            grouped.setdefault((device, name, version), []).append(row)
    return grouped


def measure(run):
    row = prior.measure(run)
    audio = {}
    video = {}
    for r in sorted(run["requests"], key=lambda x: x["startMs"]):
        m = re.fullmatch(r"network-period-\d+/chunk-([012])-\d+\.m4s", r["asset"])
        if not m or not r["bodyBytesWritten"]:
            continue
        table = audio if m[1] == "2" else video
        table.setdefault(r["asset"], []).append(r)
    # Distinguish two successful whole audio GETs from one interrupted
    # prefix and its replacement. A cancelled GET still costs bytes.
    repeated_audio = sum(sum(x["outcome"] == "complete" and x["status"] == 200
                             for x in rows) > 1 for rows in audio.values())
    # Attribute the overlap to the earlier response that covered the byte.
    # The controlled origin only receives contiguous ranges in these runs.
    def by_cause(table, expected):
        by_outcome = {}
        for rows in table.values():
            intervals = []
            end = 0
            for r in rows:
                start = r["rangeStart"]
                stop = start + r["bodyBytesWritten"]
                assert start <= end
                for a, b, outcome in intervals:
                    size = min(b, stop) - max(a, start)
                    if size > 0:
                        by_outcome[outcome] = by_outcome.get(outcome, 0) + size
                if stop > end:
                    intervals.append((end, stop, r["outcome"]))
                    end = stop
        assert sum(by_outcome.values()) == expected
        return by_outcome

    return dict(row, multipleAudio=repeated_audio, audioCauses=by_cause(audio, row["audio"]),
                videoCauses=by_cause(video, row["video"]))


def verify():
    raw = json.loads(gzip.decompress((folder / "observations.json.gz").read_bytes()))
    expected = json.loads((folder / "results.json").read_text())
    assert len(raw) == 68 and raw.keys() == expected.keys()
    for key, run in raw.items():
        _, device, mode, _ = key.split("-")
        metrics = measure(run)
        assert json.loads(json.dumps(metrics)) == expected[key], key
        assert metrics["event"] == "end" and metrics["state"] == "completed", key
        assert metrics["position"] >= 39900 and metrics["first"] is not None, key
        assert not any(r.get("ifRange") or r.get("strongETag") for r in run["requests"]), key
        if mode == "target":
            assert any(r["asset"] == "network-period-6/chunk-0-00004.m4s" and
                       r["outcome"] == "disconnected" and r["bodyBytesWritten"] == 26624
                       for r in run["requests"]), key
        if device == "i":
            assert all(r["profile"] == mode for r in run["requests"]), key
            master = next(r for r in run["requests"] if r["asset"] == "direct-master.m3u8")
            assert master["endMs"] - master["startMs"] >= 299, key
    for v in ("base", "final", "trial", "interim"):
        for d in ("i", "h"):
            if v == "interim" and d != "h":
                continue
            weak = 7 if d == "i" and v in ("base", "final") else 3
            for scenario, count in [("weak", weak), ("shift", 3), ("clean", 2 if d == "i" else 1),
                                    ("target", 2 if d == "h" else 0)]:
                for i in range(71, 71 + count):
                    assert f"{v}-{d}-{scenario}-{i}" in raw
    reopened = json.loads((folder / "reopen.json").read_text())
    for version, count in (("base", 2), ("final", 1)):
        assert len(reopened[version]) == 3
        for run in reopened[version]:
            assert [r["kind"] for r in run] == ["truncated"] + ["retry"] * count + ["fresh"]
            assert [r["size"] for r in run] == [8192] + [16384] * (count + 1)
            assert all(not r["range"] and not r["ifRange"] for r in run)
            assert run[-1]["start"] >= run[1]["end"]
            if count == 2:
                assert run[2]["start"] < run[1]["end"]
    native = json.loads((folder / "native.json").read_text())
    for suite, size in [("ios-trial10", 199), ("mac-trial10", 352), ("mac-recheck10", 352)]:
        assert native[suite]["succeeded"]
        tests = native[suite]["cases"]
        assert len(tests) == size and all(t[2] == "passed" for t in tests)
    prev = json.loads((previous / "native.json").read_text())
    assert prev["builds-h"]["final"] == native["builds-h"]["base"]
    assert prev["macPlaybackSources"] == native["baselineSources"]
    assert native["phoneProbe"] == prev["phoneProbe"]
    assert set(native["builds-h"]) == {"base", "trial", "interim", "final"}
    assert set(native["builds-i"]) == {"base", "trial", "final"}
    assert native["phoneTrialSources"] == native["macTrialSources"]
    assert native["playbackSources"] == native["macPlaybackSources"]
    assert native["phonePlaybackSources"] == native["macInterimSources"]
    assert {Path(f).name for f, sha in native["phonePlaybackSources"].items()
            if sha != native["macPlaybackSources"][f]} == {"YlHlsMediaProxy.swift"}
    app = "Contents/Frameworks/App.framework/App"
    assert len({binary[app] for binary in native["builds-h"].values()}) == 1
    for key, value in native["playbackSources"].items():
        assert value == native["nativeTests"][key]
    print(len(raw), "verified")
    fields = ("total", "video", "audio", "overlappingAudio", "multipleAudio", "lowStart",
              "firstCross", "cross", "highMs", "n", "ms", "thirdReadBytes", "multipleComplete")
    print("device group version count", *fields, "medianFirst medianHighRequest medianHighPosition")
    for key, rows in sorted(groups(expected).items()):
        print(*key, len(rows), *(sum(r[k] for r in rows) for k in fields),
              median(r["first"] for r in rows), median(r["firstHighRequest"] for r in rows),
              median(r["firstHigh"] for r in rows))


if __name__ == "__main__":
    verify()

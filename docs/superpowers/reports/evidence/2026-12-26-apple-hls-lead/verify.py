"""Recompute iOS HLS first high frame, request ordering, quality and traffic."""
import gzip
import hashlib
import importlib.util
import json
from pathlib import Path

folder = Path(__file__).resolve().parent
previous = folder.with_name("2026-12-26-apple-hls-handover")
spec = importlib.util.spec_from_file_location("handover", previous / "verify.py")
handover = importlib.util.module_from_spec(spec)
spec.loader.exec_module(handover)
read_run = handover.read_run
summarize = handover.summarize
regular = ("tailx46000-301 weakx46000-301 shiftx46000-301 tailx52000-301 tailx46000-302 "
           "clockx46000-301 weakx46000-302 shiftx46000-302 tailx58000-301 tailx46000-303 cleanx46000-301").split()
late = ("tailx7550x46000-311 shiftx7550x46000-313 weakx7550x46000-312 "
        "tailx7550x52000-314 clockx7550x46000-315 tailx7550x46000-316").split()
extra = ["clockx46000-321", "clockx46000-322"]
order = ([f"base-i-{k}" for k in regular] +
         [f"{v}-i-{k}" for i, k in enumerate(late)
          for v in (("lateTrial", "lateBase") if i % 2 else ("lateBase", "lateTrial"))] +
         [f"final-i-{k}" for k in regular] +
         [f"lateFinal-i-{k}" for k in late] +
         [f"{v}-i-{k}" for v in ("repeatFinal", "repeatBase") for k in extra])


def measure(run):
    row = handover.measure(run)
    high = next(e for e in run["events"] if e["w"] == 640 and e["frame"])
    row["bufferAtHigh"] = high["b"]
    row["aheadAtHigh"] = high["b"] - high["p"]
    following = next(e for e in run["events"] if e["p"] >= high["p"] + 200 and e["w"] == 640)
    row["nextPosition"] = following["p"]
    row["nextBuffer"] = following["b"]
    for slot in (23, 24, 25):
        name = f"network-period-{slot // 4}/chunk-1-{slot % 4 + 1:05d}.m4s"
        q = min((r for r in run["requests"] if r["asset"] == name), key=lambda r: r["startMs"], default=None)
        row[f"slot{slot}Start"] = q["startMs"] if q else None
        row[f"slot{slot}End"] = q["endMs"] if q else None
    return row


def aggregate(rows, candidate="lateFinal"):
    groups = {}
    for names, versions in [(regular, ("base", "final")), (late, ("lateBase", candidate)),
                            (extra, ("repeatBase", "repeatFinal"))]:
        for key in names:
            profile = key.split("x")[0]
            a, b = [rows[f"{v}-i-{key}"] for v in versions]
            labels = ["all", profile]
            if profile != "clean":
                labels.append("double")
                if profile == "tail" and key.split("-")[0].endswith("46000"):
                    labels.append("tail46")
                if handover.headroom.pacing.refill.tail.handoff.switches(a) == handover.headroom.pacing.refill.tail.handoff.switches(b):
                    assert a["displayedBytes"] == b["displayedBytes"]
                    labels.append("same")
                if (round(b["firstHigh"] / 1000) <= round(a["firstHigh"] / 1000)
                        and round(b["fall"] / 1000) >= round(a["fall"] / 1000)):
                    labels.append("noLoss")
            for version, row in zip(versions, (a, b)):
                for label in labels:
                    groups.setdefault(version + "-" + label, []).append(row)
    return {key: summarize(items) for key, items in groups.items()}


def verify():
    info = json.loads((folder / "native.json").read_text())
    old = json.loads((previous / "native.json").read_text())
    assert info["base"] == "52cf2a87"
    assert info["builds"]["base"] == old["builds"]["bandFinal"]
    assert info["baselineSources"] == old["playbackSources"]
    assert info["phoneProbe"] == hashlib.sha256((previous / "bandwidth.dart.template").read_bytes()).hexdigest()
    assert info["lateProbe"] == hashlib.sha256((folder / "late.dart.template").read_bytes()).hexdigest()
    assert set(info["builds"]) == {"base", "lateBase", "lateTrial", "lateFinal", "final"}
    assert info["isolatedRetest"]
    for build in info["builds"].values():
        assert build["audio"] == build["video"] == ["http://127.0.0.1:49381"]
    for platform, count in [("ios", 223), ("mac", 378)]:
        suite = info[platform]
        assert suite["succeeded"] and all(case[2] == "passed" for case in suite["cases"])
        current = {tuple(case[:2]) for case in suite["cases"]}
        assert {tuple(case[:2]) for case in old[platform]["cases"]} <= current
        assert len(current) == len(suite["cases"]) == count
    raw = json.loads(gzip.decompress((folder / "observations.json.gz").read_bytes()))
    assert list(raw) == order
    rows = {k: measure(run) for k, run in raw.items()}
    assert json.loads(json.dumps(rows)) == json.loads((folder / "results.json").read_text())
    for key, row in rows.items():
        mode = key.split("-")[2].split("x")[0]
        assert row["event"] == "end" and row["state"] == "completed" and row["position"] >= 39900
        assert row["error"] is None and row["displayedBytes"] is not None
        assert all(q["profile"] == mode and q["ifRange"] is None for q in raw[key]["requests"])
        if mode == "tail":
            assert row["tail"][0][-1] == 0
        if key.startswith("late"):
            assert row["slot23End"] >= 7550
            assert row["bufferAtHigh"] == row["nextBuffer"] == 23000
        if mode != "clean":
            assert row["hits"] == [True, True]
        assert row["lowStart"] and round(row["firstHigh"] / 1000) == 8
        assert row["firstCross"] == 0
    groups = aggregate(rows)
    for key, group in aggregate(rows, candidate="lateTrial").items():
        if key.startswith("lateTrial-"):
            groups[key] = group
    for key, total, cross, high in [
        ("base-double", 18319764, 12, 166018), ("final-double", 18334413, 13, 165016),
        ("lateBase-double", 11352599, 17, 96976), ("lateFinal-double", 11001318, 7, 99975),
        ("lateBase-tail", 5727548, 9, 48985), ("lateFinal-tail", 5519700, 3, 50983)
    ]:
        stats = groups[key]
        assert (stats["total"], stats["cross"], stats["highMs"]) == (total, cross, high)
        assert stats["n"] == stats["ms"] == stats["audio"] == stats["video"] == 0
    assert groups["repeatBase-clock"]["total"] - groups["repeatFinal-clock"]["total"] == 74415
    assert groups["lateFinal-noLoss"]["runs"] == 6
    assert groups["lateFinal-same"]["runs"] == 3
    assert groups["lateBase-same"]["total"] - groups["lateFinal-same"]["total"] == 135952
    assert groups["base-shift"]["total"] == groups["final-shift"]["total"] == 3616118
    return groups


if __name__ == "__main__":
    fields = "runs total video audio n ms highMs highWallMs first firstHighRequest firstHigh fall cross downBytes slot26 beforeBreak both"
    print("version-profile", fields)
    for key, result in sorted(verify().items()):
        print(key, *(result[k] for k in fields.split()))

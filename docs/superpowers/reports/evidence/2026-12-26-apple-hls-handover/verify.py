"""Recompute iOS HLS request order, repeated payloads and displayed quality."""
import gzip
import hashlib
import importlib.util
import json
from pathlib import Path
from statistics import median

folder = Path(__file__).resolve().parent
previous = folder.with_name("2026-12-26-apple-hls-headroom")
spec = importlib.util.spec_from_file_location("headroom", previous / "verify.py")
headroom = importlib.util.module_from_spec(spec)
spec.loader.exec_module(headroom)
read_run = headroom.read_run
order = ("tail-251 shift-251 tail-252 clock-251 tail-253 weak-251 shift-252 "
         "tail-254 clock-252 clean-251 shift-253 tail-255").split()
measure = headroom.measure
band_order = [
    (version, f"{'weak' if index == 297 else 'tail'}x{speed}-{index}")
    for index, speed, reverse in [(291, 52000, False), (292, 58000, True),
                                  (293, 52000, True), (294, 58000, False), (295, 52000, False),
                                  (296, 46000, True), (297, 46000, False), (298, 46000, True)]
    for version in (("bandFinal", "bandBase") if reverse else ("bandBase", "bandFinal"))
]


def aggregate(rows):
    groups = {}
    for name in order:
        base, final = (rows[f"{v}-i-{name}"] for v in ("base", "final"))
        mode = name.split("-")[0]
        tags = ["all", mode]
        if mode != "clean":
            tags.append("double")
            if base["hits"] == final["hits"] == [True, True]:
                tags.append("bothHit")
            if mode != "tail":
                tags.append("timed")
            if headroom.pacing.refill.tail.handoff.switches(base) == headroom.pacing.refill.tail.handoff.switches(final):
                assert base["displayedBytes"] == final["displayedBytes"]
                tags.append("same")
                if mode == "tail":
                    tags.append("tailSame")
            if (round(final["firstHigh"] / 1000) <= round(base["firstHigh"] / 1000)
                    and round(final["fall"] / 1000) >= round(base["fall"] / 1000)):
                tags.append("noLoss")
                if mode == "tail":
                    tags.append("tailNoLoss")
        for version, row in (("base", base), ("final", final)):
            for tag in tags:
                groups.setdefault(version + "-" + tag, []).append(row)
    return {label: summarize(items) for label, items in groups.items()}


def summarize(items):
    stats = headroom.pacing.refill.tail.handoff.reserve.offset.summary(items)
    for field in ("beforeCutHigh", "slot26", "highWallMs", "downBytes", "earlyLow", "beforeBreak", "audioFullReplayBytes"):
        stats[field] = sum(r[field] for r in items)
    stats["both"] = sum(r["hits"] == [True, True] for r in items)
    for field in ("lowAfterHigh", "breakTime"):
        points = [r[field] for r in items if r[field] is not None]
        stats[field] = median(points) if points else None
    return stats


def verify():
    info = json.loads((folder / "native.json").read_text())
    old = json.loads((previous / "native.json").read_text())
    assert info["base"] == "f1588d49"
    assert info["builds"]["base"] == old["builds"]["final"]
    assert info["baselineSources"] == old["playbackSources"]
    probe = (headroom.pacing.refill.previous / "phone_probe.dart.template").read_bytes()
    assert info["phoneProbe"] == old["phoneProbe"] == hashlib.sha256(probe).hexdigest()
    assert set(info["builds"]) == {"base", "grid", "gridR", "held", "final", "bandBase", "bandFinal"}
    for template, source in [("diagnostic", "grid.dart"), ("bandwidth", "gridR.dart")]:
        dart = (folder / (template + ".dart.template")).read_bytes()
        assert hashlib.sha256(dart).hexdigest() == info["trialSources"][source]
    trials = json.loads(gzip.decompress((folder / "trials.json.gz").read_bytes()))
    assert [int(key[-3:]) for key in trials] == [*range(261, 267), *range(271, 284)]
    for run in trials.values():
        assert run["admissions"] and measure(run)["state"] == "completed"
    for build in info["builds"].values():
        assert build["audio"] == build["video"] == ["http://127.0.0.1:49381"]
    for platform in ("ios", "mac"):
        result = info[platform]
        assert result["succeeded"] and all(case[2] == "passed" for case in result["cases"])
        previous_tests = {tuple(r[:2]) for r in old[platform]["cases"]}
        current = {tuple(r[:2]) for r in result["cases"]}
        assert previous_tests <= current and len(current) == len(result["cases"])
        assert len(current) == {"ios": 222, "mac": 378}[platform]
    raw = json.loads(gzip.decompress((folder / "observations.json.gz").read_bytes()))
    assert list(raw) == [f"{v}-i-{name}" for v in ("base", "held", "final") for name in order]
    rows = {k: measure(run) for k, run in raw.items()}
    assert json.loads(json.dumps(rows)) == json.loads((folder / "results.json").read_text())
    for key, row in rows.items():
        mode = key.split("-")[2]
        assert row["event"] == "end" and row["state"] == "completed" and row["position"] >= 39900
        assert row["error"] is None and row["displayedBytes"] is not None
        assert row["lowStart"] and round(row["firstHigh"] / 1000) == 8
        assert row["firstCross"] == 0
        reqs = raw[key]["requests"]
        assert all(q["profile"] == mode and q["ifRange"] is None for q in reqs)
        if mode == "tail":
            assert row["tail"][0][-1] == 0
        for loss in row["interruptions"]:
            if loss["nextStart"]:
                assert loss["nextStart"] == loss["stop"] and loss["nextStatus"] == 206
    groups = aggregate(rows)
    trial = aggregate({f"{v}-i-{name}": rows[f"{version}-i-{name}"] for name in order
                       for v, version in (("base", "base"), ("final", "held"))})
    for mode in ("tail", "clock", "shift", "weak", "clean", "double", "all"):
        groups["held-" + mode] = trial["final-" + mode]
    for version, traffic, segments, high in [
        ("base", 9199500, 5, 85040), ("held", 9403504, 12, 81014), ("final", 9213125, 6, 84021)
    ]:
        tail = groups[version + "-tail"]
        assert (tail["total"], tail["cross"], tail["highMs"]) == (traffic, segments, high)
        assert groups[version + "-double"]["both"] == 11
        full = groups[version + "-all"]
        assert full["ms"] == full["n"] == full["video"] == full["audio"] == 0
    for version in ("base", "final"):
        assert groups[version + "-shift"]["total"] == 5424177
        assert groups[version + "-same"]["total"] == 16463577
        assert groups[version + "-same"]["runs"] == 9
        assert groups[version + "-double"]["beforeBreak"] == 0
    assert [name for name in order if not name.startswith("clean")
            and round(rows["final-i-" + name]["fall"] / 1000)
            < round(rows["base-i-" + name]["fall"] / 1000)] == ["tail-252", "weak-251"]
    bands = json.loads(gzip.decompress((folder / "bandwidth.json.gz").read_bytes()))
    assert list(bands) == [f"{v}-i-{name}" for v, name in band_order]
    band_rows = {key: measure(run) for key, run in bands.items()}
    for key, run in bands.items():
        row = band_rows[key]
        assert row["state"] == "completed" and row["position"] >= 39900 and row["error"] is None
        mode = key.split("-")[2].split("x")[0]
        assert row["hits"] == [True, True]
        if mode == "tail":
            assert row["tail"][0][-1] == 0
        assert row["firstCross"] == 0 and round(row["firstHigh"]/1000) == 8
        assert all(q["profile"] == mode and q["ifRange"] is None for q in run["requests"])
    for version in ("bandBase", "bandFinal"):
        for profile in ("tailx52000", "tailx58000", "tailx46000", "weakx46000"):
            items = [r for k, r in band_rows.items() if k.startswith(f"{version}-i-{profile}-")]
            groups[f"{version}-{profile}"] = summarize(items)
        selected = {name: band_rows[f"{version}-i-{name}"] for v, name in band_order
                    if v == version and name.startswith(("tailx52000", "tailx58000"))}
        matched = [r for name, r in selected.items()
                   if headroom.pacing.refill.tail.handoff.switches(band_rows["bandBase-i-" + name])
                   == headroom.pacing.refill.tail.handoff.switches(band_rows["bandFinal-i-" + name])]
        groups[version + "-faster"] = summarize(list(selected.values()))
        groups[version + "-matched"] = summarize(matched)
    for version, total, cross, high in [
        ("bandBase", 9352113, 9, 83972), ("bandFinal", 9199500, 5, 84997)
    ]:
        result = groups[version + "-faster"]
        assert (result["total"], result["cross"], result["highMs"]) == (total, cross, high)
        assert groups[version + "-matched"]["runs"] == 4
    assert groups["bandBase-matched"]["total"] - groups["bandFinal-matched"]["total"] == 138988
    return groups


if __name__ == "__main__":
    fields = "runs total video audio audioFullReplayBytes n ms highMs highWallMs first firstHighRequest firstHigh fall cross downBytes beforeCutHigh slot26 beforeBreak both"
    print("version-profile", fields)
    for key, result in sorted(verify().items()):
        print(key, *(result[k] for k in fields.split()))

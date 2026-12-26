"""Recompute iOS HLS request order, repeated payloads and displayed quality."""
import gzip
import hashlib
import importlib.util
import json
from pathlib import Path
from statistics import median

folder = Path(__file__).resolve().parent
previous = folder.with_name("2026-12-26-apple-hls-pacing")
spec = importlib.util.spec_from_file_location("pacing", previous / "verify.py")
pacing = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pacing)
read_run = pacing.read_run
order = ("tail-231 clock-231 tail-232 weak-231 clock-232 "
         "tail-233 shift-231 clock-233 tail-234 clean-231").split()
measure = pacing.measure


def trial_measure(run):
    mode = run["requests"][0]["profile"]
    profile = {"burst": "tail", "timed": "clock"}.get(mode, mode)
    return measure(dict(run, requests=[dict(q, profile=profile) for q in run["requests"]]))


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
            if pacing.refill.tail.handoff.switches(base) == pacing.refill.tail.handoff.switches(final):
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
    result = {}
    for label, items in groups.items():
        stats = pacing.refill.tail.handoff.reserve.offset.summary(items)
        for field in ("beforeCutHigh", "slot26", "highWallMs", "downBytes", "earlyLow", "beforeBreak", "audioFullReplayBytes"):
            stats[field] = sum(r[field] for r in items)
        stats["both"] = sum(r["hits"] == [True, True] for r in items)
        for field in ("lowAfterHigh", "breakTime"):
            points = [r[field] for r in items if r[field] is not None]
            stats[field] = median(points) if points else None
        result[label] = stats
    return result


def verify_trials(info):
    trials = json.loads(gzip.decompress((folder / "trials.json.gz").read_bytes()))
    assert [int(k.split("-")[-1]) for k in trials] == list(range(241, 247))
    probe = (folder / "diagnostic.dart.template").read_bytes()
    assert hashlib.sha256(probe).hexdigest() == info["trialSources"]["grid.dart"]
    results = {}
    for key, run in trials.items():
        n = int(key.split("-")[-1])
        r = results[n] = trial_measure(run)
        assert r["state"] == "completed" and r["n"] == 0 and r["hits"] == [True, True]
        assert round(r["firstHigh"] / 1000) == 8
        events = run["admissions"]
        if n != 241:
            frames = [v.split() for e, _, v in events if e == "FRAME20"]
            assert frames[0][1:] == ["320.0", "640.0"]
        if n in (242, 244):
            fills = [list(map(float, v.split())) for e, _, v in events if e == "FILL20"]
            assert any(8 <= t < 8.2 and end == 24 and w == 320 and target == 13.625
                       for t, end, current, target, w in fills)
            assert any(8.2 < t < 8.3 and end == 25 and current == target == 13.625
                       for t, end, current, target, w in fills)
    for old, new in [(241, 242), (243, 244)]:
        a, b = results[old], results[new]
        assert a["slot25Start"] < 7500 and b["slot25Start"] > 9500
        assert a["slot26"] == 60790 and b["slot26"] == 0
        assert pacing.refill.tail.handoff.switches(a) == pacing.refill.tail.handoff.switches(b)
        assert a["displayedBytes"] == b["displayedBytes"]
    assert results[241]["beforeBreak"] == 1 and results[242]["beforeBreak"] == 0
    assert results[241]["total"] - results[242]["total"] == 60790
    assert results[243]["total"] - results[244]["total"] == 100726


def verify():
    info = json.loads((folder / "native.json").read_text())
    old = json.loads((previous / "native.json").read_text())
    assert info["base"] == "12ac8b49"
    assert info["builds"]["base"] == old["builds"]["final"]
    assert info["baselineSources"] == old["playbackSources"]
    probe = (pacing.refill.previous / "phone_probe.dart.template").read_bytes()
    assert info["phoneProbe"] == old["phoneProbe"] == hashlib.sha256(probe).hexdigest()
    verify_trials(info)
    for build in info["builds"].values():
        assert build["audio"] == build["video"] == ["http://127.0.0.1:49381"]
    for platform in ("ios", "mac"):
        result = info[platform]
        assert result["succeeded"] and all(case[2] == "passed" for case in result["cases"])
        previous_tests = {tuple(r[:2]) for r in old[platform]["cases"]}
        current = {tuple(r[:2]) for r in result["cases"]}
        assert previous_tests <= current and len(current) == len(result["cases"])
        if platform == "ios":
            assert current - previous_tests == {
                ("YlDashResourceLoaderTests", "testVodHighFrameKeepsCoastingAcrossAnInflightSegment")
            }
        assert info["other"][platform]["succeeded"]
        assert all(case[2] == "passed" for case in info["other"][platform]["cases"])
        assert current == {tuple(r[:2]) for r in info["other"][platform]["cases"]}
    raw = json.loads(gzip.decompress((folder / "observations.json.gz").read_bytes()))
    assert list(raw) == [f"{v}-i-{name}" for v in ("base", "other", "final") for name in order]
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
    alternate = aggregate({f"{v}-i-{k}": rows[f"{a}-i-{k}"] for k in order
                           for v, a in (("base", "base"), ("final", "other"))})
    for key in ("tail", "clock", "double", "all"):
        groups["other-" + key] = alternate["final-" + key]
    assert info["selected"] == "first"
    for version, total, overlap, early, high in [
        ("base", 7434015, 6, 2, 66983), ("final", 7373225, 5, 0, 66999)
    ]:
        tail = groups[version + "-tail"]
        assert (tail["total"], tail["cross"], tail["beforeBreak"], tail["highMs"]) == (total, overlap, early, high)
        assert groups[version + "-clock"]["total"] == 5519700
        assert groups[version + "-double"]["both"] == 9
        assert groups[version + "-same"]["total"] == 12840194
        full = groups[version + "-all"]
        assert full["n"] == full["ms"] == full["video"] == full["audio"] == 0
    assert groups["base-noLoss"]["total"] - groups["final-noLoss"]["total"] == 13625
    assert [k for k in order if k != "clean-231" and
            round(rows["final-i-" + k]["fall"] / 1000) < round(rows["base-i-" + k]["fall"] / 1000)] == ["tail-233"]
    assert rows["other-i-shift-231"]["ms"] == 271
    return groups


if __name__ == "__main__":
    fields = "runs total video audio audioFullReplayBytes n ms highMs highWallMs first firstHighRequest firstHigh fall cross downBytes beforeCutHigh slot26 beforeBreak both"
    print("version-profile", fields)
    for key, result in sorted(verify().items()):
        print(key, *(result[k] for k in fields.split()))

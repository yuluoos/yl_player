"""Recompute iOS HLS loss, offset, interval coverage and switch positions."""
import gzip
import hashlib
import importlib.util
import json
from pathlib import Path

folder = Path(__file__).resolve().parent
previous = folder.with_name("2026-12-26-apple-hls-second")
spec = importlib.util.spec_from_file_location("second", previous / "verify.py")
second = importlib.util.module_from_spec(spec)
spec.loader.exec_module(second)
read_run = second.read_run


def measure(run):
    r = second.measure(run)
    r["secondFull"] = r["secondOnlySuffix"] = 0
    for b in r["interruptions"]:
        if b["track"] != "video":
            continue
        a = b["asset"]
        segment = 4 * int(a.split("/")[0].split("-")[-1]) + int(a[-9:-4]) - 1
        b["mediaSecond"] = segment
        b["atSwitch"] = r["fall"] is not None and segment == round(r["fall"] / 1000)
        replies = [q for q in run["requests"] if q["asset"] == a and q["bodyBytesWritten"]
                   and q["startMs"] == b["nextTime"]]
        if b["outage"] == 2:
            subsequent = [q for q in run["requests"] if q["asset"] == a
                          and q["bodyBytesWritten"] and q["startMs"] >= b["lostAt"]]
            b["fullAfterLoss"] = any(q["rangeStart"] == 0 for q in subsequent)
            r["secondFull"] += int(b["fullAfterLoss"])
            r["secondOnlySuffix"] += int(not b["fullAfterLoss"] and b["nextStart"] == b["stop"])
        if replies:
            b["nextBytes"] = replies[0]["bodyBytesWritten"]
            b["finish"] = replies[0]["endMs"]
    return r


def groups(rows):
    buckets = {}
    for key, r in rows.items():
        version, device, mode, index = key.split("-")
        tags = [mode, "all"]
        if mode in ("weak", "shift"):
            tags.append("outages")
            first = rows.get(f"base-{device}-{mode}-{index}")
            last = rows.get(f"final-{device}-{mode}-{index}")
            if version in ("base", "final") and first and last:
                if second.quality.switches(first) == second.quality.switches(last):
                    assert first["displayedBytes"] == last["displayedBytes"]
                    tags.extend(["same", mode + "Same"])
                if (all(x["lowStart"] and x["firstHigh"] and x["fall"] for x in (first, last))
                        and round(last["firstHigh"] / 1000) <= round(first["firstHigh"] / 1000)
                        and round(last["fall"] / 1000) >= round(first["fall"] / 1000)):
                    tags.extend(["noLoss", mode + "NoLoss"])
        for tag in tags:
            buckets.setdefault((version, tag), []).append(r)
    return buckets


def summary(group):
    result = second.summary(group)
    for key in ("secondFull", "secondOnlySuffix"):
        result[key] = sum(r[key] for r in group)
    return result


def verify_prior_switches():
    prior = json.loads(gzip.decompress((previous / "observations.json.gz").read_bytes()))
    pairs = []
    for run in prior.values():
        r = measure(run)
        for b in r["interruptions"]:
            if "/chunk-0-" in b["asset"]:
                pairs.append((b["outage"], b["mediaSecond"] - round(r["fall"] / 1000),
                              b["nextStart"] == b["stop"] and b["nextStatus"] == 206))
    assert pairs.count((1, 0, True)) == 22
    assert pairs.count((1, 1, False)) == 6
    assert sum(outage == 2 and not resumed for outage, _, resumed in pairs) == 32
    assert len(pairs) == 60


def replay():
    raw = json.loads(gzip.decompress((folder / "observations.json.gz").read_bytes()))
    rows = {k: measure(v) for k, v in raw.items()}
    assert json.loads(json.dumps(rows)) == json.loads((folder / "results.json").read_text())
    assert len(raw) == 52
    for version in ("base", "stream", "final"):
        assert {k for k in raw if k.startswith(version + "-")} == {
            f"{version}-i-{mode}-{111 + i}" for mode, count in
            [("fixed", 2), ("weak", 6), ("shift", 2), ("clean", 1)] for i in range(count)}
    for key, r in rows.items():
        version, device, mode, index = key.split("-")
        run = raw[key]
        assert device == "i" and r["event"] == "end"
        if version == "chunk":
            assert r["state"] == "failed" and r["error"] == "network.connection_lost"
            continue
        assert r["state"] == "completed"
        assert r["error"] is None and r["position"] >= 39900
        assert all(q["profile"] == mode and q["ifRange"] is None for q in run["requests"])
        if version == "unlisted":
            assert run["port"] == 49382
        if version in ("trace", "single"):
            trace = run["trace"]
            assert [e["requested"] for e in trace if e["kind"] == "IN"] == ["-", "-"]
            upstream = [e["requested"] for e in trace if e["kind"] == "UP"]
            assert upstream[-2:] == ["bytes=26624-33733", "-"]
        if mode == "fixed":
            target = [b for b in r["interruptions"] if b["outage"] == 2 and b["track"] == "video"]
            assert len(target) == 1
            loss = target[0]
            assert loss["asset"] == "network-period-7/chunk-0-00004.m4s"
            assert loss["start"] == 0 and loss["stop"] == 26624
            assert loss["nextStart"] + loss["nextBytes"] == 33734
            if version == "final":
                assert loss["nextStart"] == 26624 and loss["nextBytes"] == 7110
                assert loss["nextStatus"] == 206 and not loss["fullAfterLoss"]
            if version in ("base", "unlisted"):
                assert loss["nextStart"] == 0 and loss["nextBytes"] == 33734
        for b in r["interruptions"]:
            if b["nextStart"]:
                assert b["nextStart"] == b["stop"] and b["nextStatus"] == 206
            if mode in ("weak", "shift"):
                start = ([11000, 19000] if mode == "weak" else [9500, 17250])[b["outage"] - 1]
                assert start <= b["lostAt"] < start + 1200
    return {f"{v}-{k}": summary(g) for (v, k), g in groups(rows).items() if v != "chunk"}


def verify_native():
    info = json.loads((folder / "native.json").read_text())
    assert info["base"] == "2a93a556"
    for label, build in info["builds"].items():
        assert build["origins"] == ([] if label in ("base", "probe") else ["http://127.0.0.1:49381"])
    probe = (folder / "phone_probe.dart.template").read_text()
    assert hashlib.sha256(probe.encode()).hexdigest() == info["phoneProbe"]
    configured = probe.replace("InternetAddress.loopbackIPv4, 0",
                               'InternetAddress.loopbackIPv4, Platform.environment["PLAN"] == "control" ? 49382 : 49381')
    assert hashlib.sha256(configured.encode()).hexdigest() == info["configuredProbe"]
    unlisted = probe.replace("InternetAddress.loopbackIPv4, 0);",
                             "InternetAddress.loopbackIPv4, 49382);\n  stdout.writeln('PORT ${server.port}');")
    assert hashlib.sha256(unlisted.encode()).hexdigest() == info["unlistedProbe"]
    for platform, count in (("ios", 207), ("mac", 354)):
        result = info[f"{platform}-reopen13"]
        assert result["succeeded"] and len(result["cases"]) == count
        assert all(case[2] == "passed" for case in result["cases"])
        names = {case[1] for case in result["cases"]}
        assert "testVodImmutableVideoRejectsChangedOrAmbiguousResponse" in names
        assert "testVodProxyNeverReusesUnvalidatedPrefixAcrossRenditionRequests" in names
        if platform == "ios":
            assert {"testVodImmutableVideoRequiresExplicitExactOrigin",
                    "testVodImmutableVideoDropsOldPrefixIfServerIgnoresRange",
                    "testVodImmutableVideoResumesOnlyTheRepeatedLoss"} <= names


if __name__ == "__main__":
    verify_prior_switches()
    verify_native()
    print("version-profile runs total video audio secondFull secondOnlySuffix secondLost n ms highMs")
    for key, values in sorted(replay().items()):
        fields = "runs total video audio secondFull secondOnlySuffix video2Lost n ms highMs"
        print(key, *(values[field] for field in fields.split()))

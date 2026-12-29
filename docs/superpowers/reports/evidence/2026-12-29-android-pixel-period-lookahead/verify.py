"""Offline check of the single 12 s encrypted DASH transition, no network or device."""
import hashlib
import json
from pathlib import Path

HERE = Path(__file__).resolve().parent
PRIOR = HERE.parent / "2026-12-29-android-pixel-renewal-faults"


def read(name, folder=HERE):
    return json.loads((folder / name).read_bytes())


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def verify():
    build = read("builds.json")
    for name, digest in build["evidence"].items():
        require(hashlib.sha256((HERE / name).read_bytes()).hexdigest() == digest, name)
    require(hashlib.sha256((PRIOR / "builds.json").read_bytes()).hexdigest() == build["previousBuilds"], "prior build")
    prior = read("builds.json", PRIOR)
    require(build["previous"] == prior["candidate"], "candidate ancestry")
    dart = "lib/arm64-v8a/libapp.so"
    require(build["binary"][dart] == prior["isolatedBinary"][dart], "same Flutter probe")
    tests = build["tests"]
    require(len(tests["before"]) == 3 and set(tests["before"].values()) == {"FAILED"} and
            tests["before"].keys() <= tests["final"].keys() and len(tests["final"]) == 5 and
            set(tests["final"].values()) == {"PASSED"}, "JVM")
    old = read("observations.json", PRIOR)["isolated-cross"]
    run = read("observations.json")
    require(run["manifest"] == old["manifest"] and run["later"] == old["later"] and
            any(r.get("status") == "buffering" and r["pos"] == 12076 for r in old["records"]), "baseline")
    rows = run["records"]
    samples = [r for r in rows if r.get("step") in ("playing", "observe", "end")]
    require(len(samples) == 46 and samples[-1]["pos"] > 40000 and
            all(r["status"] == "playing" and r["protected"] and r["mode"] == "hardware" and
                r["decoder"].endswith(".secure") and r["session"] == samples[0]["session"] and
                r["error"] is None for r in samples), "session continuity")
    require(rows[-1]["passed"] and not rows[-2]["incomplete"] and not rows[-2]["omitted"] and
            not any("event" in r for r in rows), "public errors")
    stopped, = [r for r in rows if r.get("step") == "stopped"]
    require(stopped["status"] == "idle" and stopped["session"] is None and not stopped["protected"], "stop")
    requests = [r["timing"] for r in rows if r.get("timing", {}).get("phase") == "transport"]
    require(len(requests) == run["upstream"] == 11 and run["blocked"] == 0 and
            all(t["outcome"] == "returned" for t in requests), "license transport")
    metrics = read("metrics.json")
    require(metrics["otherUrl"] == metrics["licenseParse"] == 0 and
            run["findings"]["credential"] == run["findings"]["payload"] == 0 and
            [r[1] for r in run["diagnostics"]] == ["session.stale"], "diagnostic scope")

    clock = read("clock.json")
    require([r[1] for r in clock if r[0] == "state"] == ["2", "3", "1"], "initial buffer, ready, idle")
    play, stop = [r for r in clock if r[0] == "play"]
    require(play[1] == "true" and stop[1] == "false" and int(stop[2]) >= samples[-1]["pos"], "play intent")
    begin, = [int(r[-1]) for r in clock if r[0] == "prepare"]
    ready, = [int(r[-1]) for r in clock if r[:2] == ["usable", "true"]]
    claim, = [r for r in clock if r[0] == "claim"]
    taken = int(claim[-1])
    require(claim[1] == "4" and int(play[-1]) < begin < ready < taken, "usable before transfer")
    points = [tuple(map(int, r[1:])) for r in clock if r[0] == "clock"]
    (p0, x, t0), (p1, y, t1) = next((a, b) for a, b in zip(points, points[1:]) if a[0] != b[0])
    require((p0, p1) == (0, 1) and x < 12000 <= y and taken < t0 < t1 and
            t1 - t0 < 500 and abs((y - x) - (t1 - t0)) < 50, "boundary progress")
    print(f"Keys ready {taken-ready} ms before claim. Boundary {x} -> {y} ms in {t1-t0} ms. "
          f"No rebuffer through {samples[-1]['pos']} ms.")


if __name__ == "__main__":
    verify()

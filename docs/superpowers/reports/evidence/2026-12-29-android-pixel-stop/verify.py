"""Offline check of the Pixel stop pair. Only sanitized observations are used."""
import hashlib
import json
from pathlib import Path

HERE = Path(__file__).resolve().parent


def read(name):
    return json.loads((HERE / name).read_bytes())


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def verify():
    build = read("builds.json")
    for folder, files in ((HERE, build["evidence"]), (HERE.parent, build["inputs"])):
        for name, digest in files.items():
            require(hashlib.sha256((folder / name).read_bytes()).hexdigest() == digest, name)
    require(list(build["changes"]) == ["packages/yl_player_android/lib/src/android_drm.dart"], "change scope")
    require(len(set(build["failedBefore"])) == 5 and build["failedBefore"] == build["passedAfter"], "unit tests")
    before, fixed = (build["apks"][name]["binary"].copy() for name in ("before", "fixed"))
    dart = "lib/arm64-v8a/libapp.so"
    require(before.pop(dart) != fixed.pop(dart) and before == fixed and "classes.dex" in fixed, "native parity")
    for name in ("before", "fixed"):
        run = read(name + ".json")
        order = run["order"]
        rows = run["records"]
        require(rows[-1]["passed"] and not rows[-2]["incomplete"] and not rows[-2]["omitted"], "probe")
        require(not any("event" in r for r in rows), "public error event")
        require(run["upstream"] == 1 and all(r["timing"]["outcome"] == "returned"
                for r in rows if "timing" in r), "license")
        require(run["findings"]["credential"] == run["findings"]["payload"] == 0, "probe findings")
        states = {r["step"]: r for r in rows if "step" in r}
        start, end, late = (states[key] for key in ("stop-request", "stopped", "settled"))
        require(start["status"] == "playing" and start["protected"] and start["pos"] > 1000 and
                start["session"] and start["mode"] == "hardware" and start["decoder"].endswith(".secure"), "playing")
        require(late["ms"] - end["ms"] >= 1250 and all(
            state["status"] == "idle" and state["session"] is None and not state["protected"] and
            state["error"] is None and state["decoder"] is None for state in (end, late)), "stop fence")
        require(order.count("unmount-empty") == order.count("retired") == 1 and
                order.index("stop-request") < order.index("unmount-empty") < order.index("settled") and
                order.index("stop-request") < order.index("retired") < order.index("settled"), "cleanup callbacks")
        if name == "before":
            require(order.index("unmount-empty") < order.index("detach-present") <
                    order.index("session.stale") < order.index("retired") and "detached" not in order and
                    [r[1] for r in run["diagnostics"]] == ["session.stale"], "reproduce stale detach")
        else:
            require(not run["diagnostics"] and not set(order).intersection(
                {"detach-present", "detach-absent", "detached", "session.stale"}), "late detach or diagnostic")
        print(f"{name}: {end['ms'] - start['ms']} ms stop, {late['ms'] - end['ms']} ms idle check, "
              f"{len(run['diagnostics'])} diagnostics")


if __name__ == "__main__":
    verify()

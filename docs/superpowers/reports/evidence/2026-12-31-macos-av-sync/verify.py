"""Verify the recorded macOS timing samples independently of the test host."""
from pathlib import Path
import json

root = Path(__file__).resolve().parent


def read(name):
    return json.loads((root / (name + ".json")).read_text())


def verify_intel():
    runs = read("independent")
    assert len(runs) == 5
    by_name = {run["name"]: run for run in runs}
    for name, run in by_name.items():
        assert run["pauseDriftUs"] == 0 and run["layer"] == 1
        assert run["pcm"] == 48000 and run["output"] == 44100
        if name == "avc720-reference":
            assert run["result"] == "FAIL" and run["steadyMax"] >= 20000
            assert run["mixer"] == 44100 and run["steadyCorrections"] > 0
        else:
            assert run["result"] == "PASS" and run["mixer"] == 48000
            assert run["steadyMax"] < 20000 and run["steadyCorrections"] == 0
            assert abs(run["stallDelta"]) < 33334
            assert run["posUs"] >= run["totalUs"] - 1500
    assert by_name["avc720-180s"]["totalUs"] == 180000000
    streams = read("system")
    assert len({r["fixture"] for r in streams}) == 11
    assert sum(row["live"] for row in streams) == 4
    for row in streams:
        assert row["result"] == "PASS" and row["display"] and row["frames"] > 150
        assert 0 <= row["p95ms"] < 70 and row["status"] == 1 and row["error"] == 0
        if row["live"]:
            assert row["elapsed"] >= 8.9 and max(row["playlistSequences"]) > 0
        else:
            assert row["afterSeek"] >= 65 and row["elapsed"] > 10


def verify_markers():
    rows = read("markers")
    names = {row["name"] for row in rows}
    assert len(rows) == len(names) == 22 and {"rtmp", "rtmps", "flv-live"} <= names
    for row in rows:
        assert row["texturePublications"] > 30 and row["pcmBlocks"] > 0
        delta = row["audioClockMinusNominalUs"]
        assert len(delta) == 3 and all(abs(x) < 100000 for x in delta)
        assert len(row["videoMarkerMinusNominalUs"]) == 3
    print("marker spread, us", max(max(v) - min(v) for v in
        (row["audioClockMinusNominalUs"] for row in rows)))


def verify_dash():
    rows = read("dash")
    expected = {"manifest", "independent-pto", "cross-codec", "clip-end", "resolution"}
    assert {(r["fixture"], r["run"]) for r in rows} == {
        (fixture, run) for fixture in expected for run in range(3)
    }
    assert all(r["releasedBytes"] == 0 and len(r["deltaUs"]) > 12 for r in rows)
    gaps = sorted(abs(gap) for r in rows for gap in r["deltaUs"])
    print("DASH samples, P95 and max, us", len(gaps), gaps[(95 * len(gaps) - 1) // 100], max(gaps))


def verify_xctest():
    tests = set()
    for name, count in (("avwide", 356), ("marks", 35), ("finalcheck", 35)):
        suite = read(name)
        assert suite["result"] == "Passed" and not suite["skippedTests"] and not suite["failedTests"]
        assert suite["passedTests"] == suite["totalTestCount"] == len(suite["cases"]) == count
        assert all(status == "Passed" for _, status in suite["cases"])
        tests.update(case for case, _ in suite["cases"])
    assert len(tests) == 425

    case = "YlMacosAudioTests/testActualTimedSurfaceSurvivesMainThreadStall()"
    locked = dict(read("locked")["cases"])
    visible = dict(read("finalcheck")["cases"])
    assert locked.keys() == visible.keys() and locked[case] == "Failed"
    assert [key for key in locked if locked[key] != visible[key]] == [case]
    surface = read("surface")
    for name, is_visible in (("stall", False), ("visible", True)):
        sample = surface[name]
        assert sample["stallSeconds"] >= 0.25 and sample["submittedDuringStall"] >= 4
        assert sample["pausedPixelPresent"] is is_visible
        assert [r["phase"] for r in sample["rows"]] == ["playing", "activeEnd"]
        assert all(r["windowOcclusionVisible"] is is_visible for r in sample["rows"])
    assert all(r["clock"]["staleEvents"] == 0 for r in surface["visible"]["rows"])
    print(len(tests), "unique tests passed, visible paused frame verified")


if __name__ == "__main__":
    verify_intel()
    verify_markers()
    verify_dash()
    verify_xctest()

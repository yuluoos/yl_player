"""Offline check of the Mi TV transfer measurements against both raw archives."""

import gzip
import hashlib
import json
from pathlib import Path

HERE = Path(__file__).resolve().parent
PREVIOUS = HERE.with_name("2026-12-26-android-mitv-abr-pace")


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def verify(requests, events, summary):
    positions = []
    for event in events:
        if event.get("rebuffers", 0) > len(positions):
            positions.append(event["positionMs"])
    assert positions == summary["stallPositionsMs"]
    assert sum(4000 <= pos < 22000 for pos in positions) == summary["stalls"]
    assert max(event.get("rebufferMs", 0) for event in events) == summary["totalWaitMs"]
    assert events[-1]["passed"] is False
    assert any(e.get("status") == "completed" and e.get("stage") == "refill underrun" for e in events)
    assert requests and len({r["requestId"] for r in requests}) == len(requests)
    completed = {}
    for row in requests:
        assert row["phaseBoundariesMs"] == [0, 3000, 7000, 11000, 12200, 19000, 20200, 24000]
        assert sum(row["phaseBytesWritten"]) == row["bodyBytesWritten"]
        assert row["profileSha256"] == summary["profileSha256"]
        if row["outcome"] == "complete":
            asset = row["asset"]
            completed[asset] = min(completed.get(asset, float("inf")), row["endMs"])

    limit = min(r["startMs"] for r in requests if r["asset"].endswith("/init-0.m4s"))
    high = [r for r in requests if r["startMs"] < limit and "/chunk-1-" in r["asset"]]
    assert len(high) == summary["startupHighCount"]
    assert sum(r["bodyBytesWritten"] for r in high) == summary["startupHighBytes"]
    assert sum(r["bodyBytesWritten"] for r in high
               if not r["asset"].startswith("network-period-0/")) == summary["higherAheadBytes"]
    assert sum(sum(r["phaseBytesWritten"][1:]) for r in high) == summary["highInSlowPhase"]
    assert round(max(0, max(r["endMs"] for r in high) - limit)) == summary["overlapMs"]

    # The fixture uses separate audio (2), low (0) and high (1) video.
    # Pair the four full fragments in each period, excluding the short AAC tail.
    lags = []
    for period in range(2, 5):
        for number in range(1, 5):
            video = f"network-period-{period}/chunk-0-{number:05}.m4s"
            audio = video.replace("chunk-0-", "chunk-2-")
            lags.append(round(completed[video] - completed[audio]))
    assert lags == summary["videoLagMs"]
    assert round(sum(map(abs, lags)) / len(lags)) == summary["meanAbsoluteGapMs"]
    assert max(map(abs, lags)) == summary["maxAbsoluteGapMs"]
    for start, observed in zip((12200, 20200), summary["resumes"], strict=True):
        when, video = min((end, name) for name, end in completed.items()
                          if end > start and "/chunk-0-" in name)
        audio = video.replace("chunk-0-", "chunk-2-")
        assert video == observed["first"]
        assert round(when - completed[audio]) == observed["videoLagMs"]
        assert round(max(when, completed[audio]) - start) == observed["pairWaitMs"]

    # A timed-out speculative GET can be fetched again. Only the last
    # completed initialization counts toward readiness at that boundary.
    maps = [r for r in requests if "/init-" in r["asset"]]
    unique = {r["asset"]: r["rangeEndExclusive"] for r in maps if r["outcome"] == "complete"}
    assert sum(r["bodyBytesWritten"] for r in maps) - sum(unique.values()) == summary["otherInitBytes"]
    waits = []
    pairs = []
    for period, observed in zip((2, 3, 4), summary["boundaries"], strict=True):
        assert period == observed["period"]
        previous_video = completed[f"network-period-{period-1}/chunk-0-00004.m4s"]
        previous_audio = completed[f"network-period-{period-1}/chunk-2-00005.m4s"]
        prefix = f"network-period-{period}/"
        starts = []
        ends = []
        for kind in (0, 2):
            candidates = [r for r in maps if r["asset"] == f"{prefix}init-{kind}.m4s"]
            starts.append(min(r["startMs"] for r in candidates))
            ends.append(max(r["endMs"] for r in candidates if r["outcome"] == "complete"))
        assert round(abs(starts[0] - starts[1])) == observed["initStartGapMs"]
        assert round(previous_audio - previous_video) == observed["tailAudioMinusVideoMs"]
        assert round(max(ends) - previous_video) == observed["initMinusVideoMs"]
        waits.append(round(max(0, max(ends) - max(previous_video, previous_audio))))
        assert waits[-1] == observed["initWaitMs"]
        pairs.append(round(max(completed[f"{prefix}chunk-{k}-00001.m4s"] for k in (0, 2)) - previous_video))
        assert pairs[-1] == observed["nextPairAfterVideoMs"]
    assert sum(waits) == summary["sumInitWaitMs"]
    assert sum(pairs) == summary["sumNextPairMs"]


def main():
    result = json.loads((HERE / "results.json").read_bytes())
    assert sha(PREVIOUS / "results.json") == result["previousSha256"]
    assert sha(HERE.parents[1] / (PREVIOUS.name + ".md")) == result["previousReportSha256"]
    for folder in (PREVIOUS, HERE):
        data = json.loads((folder / "results.json").read_bytes())
        raw = folder / "observations.jsonl.gz"
        assert sha(raw) == data["observationsSha256"]
        with gzip.open(raw, "rb") as stream:
            rows = [json.loads(line) for line in stream]
        assert len(rows) == data["rows"]
        for name, run in data["runs"].items():
            for protocol in ("dash", "hls"):
                if protocol not in run:
                    continue
                if folder == PREVIOUS and name != result["previousRun"][protocol]:
                    continue
                summary = result["comparison"][protocol] if folder == PREVIOUS else run[protocol]
                selected = [r for r in rows if r["protocol"] == protocol and r["run"] == name]
                verify([r["request"] for r in selected if "request" in r],
                       [r["event"] for r in selected if "event" in r], summary)
                print(name, protocol, "verified")


if __name__ == "__main__":
    main()

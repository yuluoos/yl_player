"""Offline check of the Mi TV transfer measurements against both raw archives."""

import gzip
import hashlib
import json
from pathlib import Path

HERE = Path(__file__).resolve().parent
PREVIOUS = HERE.with_name("2026-12-26-android-mitv-abr-tail")


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def verify(requests, summary):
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
                if folder == PREVIOUS and name != result["previousRun"][protocol]:
                    continue
                summary = result["comparison"][protocol] if folder == PREVIOUS else run[protocol]
                requests = [r["request"] for r in rows if "request" in r and
                            r["protocol"] == protocol and r["run"] == name]
                verify(requests, summary)
                print(name, protocol, "verified")


if __name__ == "__main__":
    main()

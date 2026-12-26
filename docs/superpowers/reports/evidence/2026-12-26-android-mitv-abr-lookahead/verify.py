"""Recheck the frozen Mi TV lookahead measurements offline with Python 3.10+."""

import gzip
import hashlib
import json
import re
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
PREVIOUS = HERE.with_name("2026-12-26-android-mitv-abr-init")
sys.path.insert(0, str(HERE.parents[4] / "tool/decoder_probe/android_budget"))
from verify_refill import summarize


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def verify(events, requests, summary):
    result = summarize(events, requests)
    assert all(summary[key] == value for key, value in result.items())
    assert all(r["profileSha256"] == summary["profileSha256"] and r["serverTiming"]["valid"]
               for r in requests)
    assert all(r["phaseBoundariesMs"] == [0, 3000, 7000, 11000, 12200, 19000, 20200, 24000]
               for r in requests)
    commands = [e for e in events if e.get("command") == "limit"]
    assert len(commands) == 1 and commands[0]["rejected"] is None
    assert commands[0]["positionMs"] == summary["limitMs"]
    for at in (2000, 4000, 8000):
        sample = next(e for e in events if e.get("phase", 0) > 0 and "bufferMs" in e and e["positionMs"] >= at)
        pos, ahead, end = summary[f"at{at}"]
        assert pos == sample["positionMs"] and ahead == sample["bufferMs"] and pos + ahead == end

    # This fixture has four one-second video chunks per Period. Match
    # presentations across the two paths, separately from same-URL retries.
    video = {0: {}, 1: {}}
    done = {}
    for row in requests:
        name = row["asset"]
        if row["outcome"] == "complete":
            done[name] = min(done.get(name, float("inf")), row["endMs"])
        match = re.fullmatch(r"network-period-(\d+)/chunk-([01])-(\d+)[.]m4s", name)
        if match and row["bodyBytesWritten"] and row["startMs"] < 24000:
            period, tier, number = map(int, match.groups())
            assert 1 <= number <= 4
            second = 4 * period + number - 1
            video[tier][second] = video[tier].get(second, 0) + row["bodyBytesWritten"]
    overlap = video[0].keys() & video[1].keys()
    assert sorted(video[1]) == summary["highSeconds"]
    assert sorted(overlap) == summary["bothSeconds"]
    assert sum(video[0][s] for s in overlap) == summary["lowReloadBytes"]
    assert sum(video[1][s] for s in overlap) == summary["highReplacedBytes"]

    # Server-side completion only, not a playback clock or a frame count.
    for cutoff in (7000, 11000, 19000, 24000):
        for s in range(41):
            def end(track):
                return done.get(f"network-period-{s//4}/chunk-{track}-{s%4+1:05}.m4s", float("inf"))
            if max(end(2), min(end(0), end(1))) > cutoff:
                break
        assert 1000 * s == summary[f"pairEnd{cutoff}"]
    waits = []
    for period in (2, 3, 4):
        previous = f"network-period-{period-1}/chunk-"
        # A discarded Period can be fully downloaded twice. Only the last
        # transfer is available to the new loader at the boundary.
        media_end = max(r["endMs"] for r in requests if r["outcome"] == "complete" and
                        r["asset"] in (previous + "0-00004.m4s", previous + "2-00005.m4s"))
        init_end = max(r["endMs"] for r in requests if r["outcome"] == "complete" and
                       r["asset"] in (f"network-period-{period}/init-0.m4s",
                                      f"network-period-{period}/init-2.m4s"))
        waits.append(round(max(0, init_end - media_end)))
    assert sum(waits) == summary["sumInitWaitMs"]
    assert waits == [record["initWaitMs"] for record in summary["boundaries"]]
    for start, observed in zip((12200, 20200), summary["resumes"], strict=True):
        when, name = min((t, n) for n, t in done.items() if t > start and "/chunk-0-" in n)
        assert name == observed["first"]
        assert round(max(when, done[name.replace("chunk-0-", "chunk-2-")]) - start) == observed["pairWaitMs"]


def main():
    data = json.loads((HERE / "results.json").read_bytes())
    assert sha(PREVIOUS / "results.json") == data["previousSha256"]
    assert sha(HERE.parents[1] / (PREVIOUS.name + ".md")) == data["previousReportSha256"]
    for folder in (PREVIOUS, HERE):
        archive = json.loads((folder / "results.json").read_bytes())
        raw = folder / "observations.jsonl.gz"
        assert sha(raw) == archive["observationsSha256"]
        with gzip.open(raw, "rb") as stream:
            rows = [json.loads(line) for line in stream]
        assert len(rows) == archive["rows"]
        for name, run in archive["runs"].items():
            assert run["absentBefore"] and run["absentAfter"]
            for protocol in ("dash", "hls"):
                if protocol not in run or (folder == PREVIOUS and name != data["previousRun"][protocol]):
                    continue
                reference = data["runs"][data["selected"][protocol]]
                assert run["libappSha256"] == reference["libappSha256"]
                summary = data["comparison"][protocol] if folder == PREVIOUS else run[protocol]
                assert all(summary[key] == value for key, value in run[protocol].items())
                assert summary["profileSha256"] == data["comparison"][protocol]["profileSha256"]
                selected = [r for r in rows if r["protocol"] == protocol and r["run"] == name]
                verify([r["event"] for r in selected if "event" in r],
                       [r["request"] for r in selected if "request" in r], summary)
                print(name, protocol, "verified")


if __name__ == "__main__":
    main()

"""Offline replay of DASH double-outage measurements, including failed trials."""

import gzip
import hashlib
import json
from pathlib import Path
import sys

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[4] / 'tool/decoder_probe/android_budget'))
from verify_refill import repeated_bytes, summarize


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def measure(events, requests, automatic):
    phases = [0, 3500 if automatic else 3000, 7000, 11000, 12200, 19000, 20200, 24000]
    if automatic:
        phases.extend([29000, 38000])
    assert len({r['requestId'] for r in requests}) == len(requests)
    assert len({r['profileSha256'] for r in requests}) == 1
    done = {}
    for r in requests:
        assert r['phaseBoundariesMs'] == phases and r['serverTiming']['valid']
        assert sum(r['phaseBytesWritten']) == r['bodyBytesWritten']
        if r['outcome'] == 'complete':
            name = r['asset']
            done[name] = min(r['endMs'], done.get(name, float('inf')))

    def coverage(cutoff):
        for second in range(40):
            key = f"network-period-{second//4}/chunk-{{}}-{second%4+1:05}.m4s"
            low, high, audio = [done.get(key.format(k), float('inf')) for k in range(3)]
            if max(min(low, high), audio) > cutoff:
                return second
        return 40

    # Count overlap only for consecutive complete low-video/audio pairs
    # within one Period. Do not treat the small fifth AAC tail as a pair.
    early = []
    for period in range(1, 5):
        for number in range(1, 4):
            def pair(n):
                return [f"network-period-{period}/chunk-{k}-{n:05}.m4s" for k in (0, 2)]
            if not all(s in done for s in pair(number) + pair(number + 1)):
                continue
            end = max(done[s] for s in pair(number))
            start = max(min(r['startMs'] for r in requests if r['asset'] == s) for s in pair(number + 1))
            if start < end:
                early.append([period, number + 1, round(end - start)])

    resumed = []
    for start in (12200, 20200):
        time, name = min((t, n) for n, t in done.items() if t > start and '/chunk-0-' in n)
        resumed.append([name, round(max(time, done[name.replace('chunk-0-', 'chunk-2-')]) - start)])
    samples = [e for e in events if 'width' in e]
    last = samples[-1]
    assert last['status'] == 'completed' and last['positionMs'] >= 39500
    assert sum('passed' in e for e in events) == 1
    visible = [e for e in samples if e['status'] == 'playing' and e['width'] is not None]
    changes = []
    for e in visible:
        if not changes or e['width'] != changes[-1][1]:
            changes.append([e['positionMs'], e['width']])
    if automatic:
        logged = next(e for e in events if 'changes' in e)
        mismatches = sum(e['selected'] != [e['width']] for e in visible)
        tiers = [item[1] for item in changes]
        assert logged['changes'] == tiers and logged['mismatches'] == mismatches
        assert all(e['automatic'] for e in samples)
        passed = (len(visible) > 40 and not mismatches and tiers == [640, 320, 640]
                  and not last['rebuffers'] and last['rebufferMs'] == 0)
        assert passed == events[-1]['passed']
        gate = dict(mismatches=mismatches, passed=passed)
    else:
        gate = summarize(events, requests)
        assert gate['entryPassed'] == events[-1]['passed']
    positions = []
    for e in samples:
        if e['rebuffers'] > len(positions):
            positions.append(e['positionMs'])
    last_end = max(r['endMs'] for r in requests if r['asset'].startswith('network-period-2/'))
    next_start = min(r['startMs'] for r in requests if r['asset'].startswith('network-period-3/chunk-'))
    return dict(startedMs=next(e['elapsedMs'] for e in events if e.get('stage') == 'started'),
                gapAt12Ms=round(next_start - last_end), visibleSamples=len(visible),
                gate=gate, profileSha256=requests[0]['profileSha256'], earlyPairs=early,
                pairEndSeconds=[coverage(ms) for ms in (11000, 19000, 24000)], resumeMs=resumed,
                extraSleepMs=round(1000 * sum(r['serverTiming']['sleepSeconds'] -
                                              r['serverTiming']['sleepRequestedSeconds'] for r in requests)),
                at16=next([e['positionMs'], e['bufferMs']] for e in samples if e['positionMs'] >= 16000),
                stalls=positions, waitMs=last['rebufferMs'], changes=changes,
                repeatedBytes=repeated_bytes(requests), pictures=len({e['picture'] for e in visible if e['picture'] is not None}),
                audio=all(e['audio'] for e in visible), endMs=last['positionMs'], retryEvents=events[-1]['retryEvents'])


def read(folder):
    data = json.loads((folder / 'results.json').read_text())
    path = folder / 'observations.jsonl.gz'
    assert sha(path) == data['observationsSha256']
    with gzip.open(path) as stream:
        rows = list(map(json.loads, stream))
    assert len(rows) == data['rows']
    return data, rows


def replay(rows, tag, automatic):
    trace = [r for r in rows if r['run'] == tag and r['protocol'] == 'dash']
    return measure([r['event'] for r in trace if 'event' in r],
                   [r['request'] for r in trace if 'request' in r], automatic)


def main():
    data, rows = read(HERE)
    assert {r['run'] for r in rows} == set(data['runs'])
    assert all(r['protocol'] == 'dash' for r in rows)
    assert data['runs']['followPair']['dexSha256'] == data['runs']['followAuto']['dexSha256']
    for group, ref in data['comparison'].items():
        automatic = group == 'auto'
        folder = HERE.with_name(ref['stem'])
        assert sha(folder / 'results.json') == ref['resultsSha256']
        if not automatic:
            assert sha(HERE.parent.parent / (ref['stem'] + '.md')) == data['previousReportSha256']
        previous, archive = read(folder)
        assert previous['device'] == data['device']
        old = replay(archive, ref['run'], automatic)
        assert old == ref['summary'] and not old['gate']['passed']
        selected = data['selected'][group]
        assert data['runs'][selected]['group'] == group
        for tag, run in data['runs'].items():
            if run['group'] != group:
                continue
            assert run['absentBefore'] and run['absentAfter'] and run['clean']
            assert run['libappSha256'] == previous['runs'][ref['run']]['libappSha256']
            summary = replay(rows, tag, automatic)
            assert summary == run['summary']
            assert summary['profileSha256'] == old['profileSha256']
            assert tag == selected or not summary['gate']['passed']
            print(tag, summary['gate']['passed'], summary['pairEndSeconds'], summary['waitMs'])


if __name__ == '__main__':
    main()

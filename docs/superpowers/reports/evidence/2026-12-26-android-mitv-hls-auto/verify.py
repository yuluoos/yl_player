"""Recompute Mi TV HLS automatic double-outage results from the archived probes."""

import gzip
import hashlib
import json
from pathlib import Path
import sys

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[4] / 'tool/decoder_probe/android_budget'))
from verify_refill import repeated_bytes


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def measure(events, requests):
    assert len({r['requestId'] for r in requests}) == len(requests)
    assert len({r['profileSha256'] for r in requests}) == 1
    assets = {}
    done = {}
    for r in requests:
        assert r['profile'] == 'weak-period-dip-v1' and r['serverTiming']['valid']
        assert r['phaseBoundariesMs'] == [0, 3500, 7000, 11000, 12200, 19000, 20200, 24000, 29000, 38000]
        assert sum(r['phaseBytesWritten']) == r['bodyBytesWritten']
        name = r['asset']
        if r['bodyBytesWritten']:
            assets.setdefault(name, []).append(r)
        if r['outcome'] != 'complete':
            continue
        # Require continuous delivery from byte zero, including resumed transfers.
        right = 0
        for part in sorted(assets.get(name, []), key=lambda p: p['rangeStart']):
            if part['endMs'] <= r['endMs'] and part['rangeStart'] <= right:
                right = max(right, part['rangeStart'] + part['bodyBytesWritten'])
        if right == r['rangeEndExclusive']:
            done[name] = min(r['endMs'], done.get(name, float('inf')))

    def position(second, track):
        return f"network-period-{second//4}/chunk-{track}-{second%4+1:05}.m4s"

    pairs, overlap = [], []
    for second in range(40):
        low, high, audio = [position(second, i) for i in range(3)]
        if low in assets and high in assets:
            overlap.append(second)
        video = min(done.get(low, float('inf')), done.get(high, float('inf')))
        pairs.append(max(video, done[audio]))
    assert max(pairs) < float('inf')
    ends = [next(i for i, t in enumerate(pairs) if t > cutoff) for cutoff in (11000, 19000)]
    # Negative values mean both following maps had arrived while
    # the last low-tier video of this discontinuity was still loading.
    map_delta = []
    for period in (3, 4, 5):
        end = done[position(period * 4 + 3, 0)]
        maps = [done[f'network-period-{period+1}/init-{track}.m4s'] for track in (0, 2)]
        map_delta.append(round(max(maps) - end))
    samples = [e for e in events if 'width' in e]
    last = samples[-1]
    visible = [e for e in samples if e['status'] == 'playing' and e['width'] is not None]
    changes = []
    for e in visible:
        if not changes or e['width'] != changes[-1][1]:
            changes.append([e['positionMs'], e['width']])
    tiers = [w for _, w in changes]
    mismatches = sum(e['selected'] != [e['width']] for e in visible)
    logged, = [e for e in events if 'changes' in e]
    assert logged['changes'] == tiers and logged['mismatches'] == mismatches and logged['visible'] == len(visible)
    assert all(e['automatic'] for e in samples)
    passed = (last['status'] == 'completed' and last['positionMs'] >= 39500 and len(visible) > 40
              and not mismatches and tiers == [640, 320, 640]
              and not last['rebuffers'] and last['rebufferMs'] == 0)
    assert passed == events[-1]['passed']
    stalls = []
    for e in samples:
        if e['rebuffers'] > len(stalls):
            stalls.append(e['positionMs'])
    assert len(stalls) == last['rebuffers']
    return dict(passed=passed, profileSha256=requests[0]['profileSha256'],
                startedMs=next(e['elapsedMs'] for e in events if e.get('stage') == 'started'),
                at16=next([e['positionMs'], e['bufferMs']] for e in samples if e['positionMs'] >= 16000),
                mapDeltaMs=map_delta, pairEndSeconds=ends, firstMissingPairMs=[round(pairs[i] - t) for i, t in zip(ends, (12200, 20200))],
                stalls=stalls, waitMs=last['rebufferMs'], endMs=last['positionMs'], changes=changes,
                visible=len(visible), pictures=len({e['picture'] for e in visible if e['picture'] is not None}),
                audio=all(e['audio'] for e in visible), mismatches=mismatches, retryEvents=events[-1]['retryEvents'],
                repeatedBytes=repeated_bytes(requests), bothTiersSeconds=overlap,
                extraSleepMs=round(1000 * sum(r['serverTiming']['sleepSeconds'] -
                                              r['serverTiming']['sleepRequestedSeconds'] for r in requests)))


def main():
    data = json.loads((HERE / 'results.json').read_text())
    raw = HERE / 'observations.jsonl.gz'
    assert sha(raw) == data['observationsSha256']
    previous = HERE.with_name('2026-12-26-android-mitv-dash-overlap')
    assert sha(previous.parent.parent / (previous.name + '.md')) == data['previousReportSha256']
    assert sha(previous / 'results.json') == data['previousResultsSha256']
    prior = json.loads((previous / 'results.json').read_text())
    base = prior['runs'][prior['selected']['auto']]
    assert prior['device'] == data['device']
    assert data['runs']['hlsCurrent']['apkSha256'] == base['apkSha256']
    with gzip.open(raw) as stream:
        rows = list(map(json.loads, stream))
    assert len(rows) == data['rows'] and all(r['protocol'] == 'hls' for r in rows)
    assert {r['run'] for r in rows} == set(data['runs'])
    assert data['selected'] in data['runs']
    for tag, run in data['runs'].items():
        assert run['absentBefore'] and run['absentAfter'] and run['clean']
        assert run['libappSha256'] == base['libappSha256']
        def trace(key):
            return [r[key] for r in rows if r['run'] == tag and key in r]
        result = measure(trace('event'), trace('request'))
        assert result == run['summary']
        assert result['profileSha256'] == base['summary']['profileSha256']
        assert result['passed'] == (tag == data['selected'])
        print(tag, result['passed'], result['pairEndSeconds'], result['waitMs'])


if __name__ == '__main__':
    main()

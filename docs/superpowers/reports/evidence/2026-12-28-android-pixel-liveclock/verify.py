"""Recompute host-to-surface frame age intervals. No optical measurement."""
import gzip
import json
from pathlib import Path
import statistics

HERE = Path(__file__).resolve().parent


def require(value, name):
    if not value:
        raise ValueError(name)


def summarize(name, case):
    rows, receipt = case['records'], case['source']
    ts = receipt['sourceUs']
    require(name == receipt['protocol'] == rows[0]['case'], name)
    require(all(i < j for i, j in zip(ts, ts[1:])), 'source order')
    require(len(ts) <= 4096 and receipt['withheld'] > 0, 'hold applied')
    plan = json.loads((HERE/'plan.json').read_bytes())
    release = receipt['phases']['hold'] + plan['holdMs']*1000
    result = {}
    stages = {}
    sessions = set()
    last = -1
    for row in rows:
        if 'phase' in row:
            phase = row['phase']
            sessions.add(row['session'])
            require(row['start'] == receipt['phases'][phase], phase)
            stages[phase] = []
        if 'id' in row:
            i = row['id']
            require(last <= row['a'] <= row['b'], 'clock order')
            last = row['b']
            expected = 'lowLatency' if phase in ('low', 'hold') else 'smoothPlayback'
            require(row['mode'] == expected, phase)
            if i >= 0:
                require(i < len(ts) and ts[i] <= row['b'], 'source id')
            stages[phase].append(row)
    require(list(stages) == list(plan['phasesMs']), name)
    require(rows[-1]['passed'] and len(sessions) == 2 and
            [r['stopped'] for r in rows if 'stopped' in r] == [True, True], name)
    for phase, group in stages.items():
        valid = [r for r in group if r['id'] >= 0]
        require(len(set(r['id'] for r in valid)) >= 2, phase)
        ranges = [[round((r[k]-ts[r['id']])/1000, 1) for k in ('a', 'b')] for r in valid]
        high = [v[1] for v in ranges]
        result[phase] = dict(samples=len(group), readable=len(valid),
            firstMs=ranges[0], lastMs=ranges[-1],
            medianUpperMs=round(statistics.median(high), 1), maxUpperMs=max(high),
            maxBracketMs=round(max(r['b']-r['a'] for r in valid)/1000, 1),
            cumulativeRebuffers=group[-1]['rebuffers'], cumulativeWaitMs=group[-1]['wait'],
            reconnects=group[-1]['reconnects'])
    recovery = next((r for r in stages['hold'] if r['id'] >= 0 and ts[r['id']] >= release), None)
    result['firstPostHoldSourceFrameObservedAfterMs'] = (
        round((recovery['b']-release)/1000, 1) if recovery else None)
    result['sourceMaxSpacingMs'] = round(max(y-x for x, y in zip(ts, ts[1:]))/1000, 1)
    result['opticalLatencyMs'] = None
    return result


if __name__ == '__main__':
    runs = json.loads(gzip.decompress((HERE/'observations.json.gz').read_bytes()))
    require(set(runs) == set(json.loads((HERE/'plan.json').read_bytes())['profiles']), 'coverage')
    results = {n: summarize(n, run) for n, run in runs.items()}
    require(results == json.loads((HERE/'results.json').read_bytes()), 'results')
    print('Source-to-surface observations verified')

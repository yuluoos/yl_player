"""Replay from the repository root with PYTHONPATH=tool/playback_network."""
import hashlib
import json
from pathlib import Path

from summarize_live import summarize


def load(path):
    return json.loads(path.read_text())


def review(path):
    lines = (path / 'capture.txt').read_text().splitlines()

    def values(marker):
        return [json.loads(x.split('=', 1)[1]) for x in lines if x.startswith(marker + '=')]

    result, = values('YL_LIVE_RESULT')
    samples = values('YL_LIVE_SAMPLE')
    receipt = load(path / 'receipt.json')
    connections = [json.loads(x) for x in (path / 'connections.jsonl').read_text().splitlines()]
    expected = load(path / 'summary.json')
    summary = summarize(result, samples, receipt, connections, exit_code=expected['processExitCode'])
    assert summary == expected and summary['captureComplete']
    assert lines[-1] == 'YL_USB_DONE=' + str(receipt['acceptedConnections'])
    plan = load(path / 'plan.json')
    assert all(plan['trial'][k] == result[k] for k in ('runId', 'protocol', 'baselineMode'))
    assert plan['profileHash'] == result['profileHash'] and plan['mediaHash'] == result['declaredMediaHash']
    points = values('YL_LIVE_POINT')
    times = values('YL_RELAY_TIME_US')
    assert len(points) == len(times) == 136
    # USB console transport can delay the receipt of a point. These host
    # timestamps are diagnostic only, never the clock for recovery checks.
    assert all(y > x for x, y in zip(times, times[1:]))
    for second, point in enumerate(points):
        assert point['elapsedUs'] // 1000000 == second
        assert any(sample['revision'] == point['revision'] and
                   0 <= point['elapsedUs'] - sample['elapsedUs'] <= 10000 and
                   all(sample[k] == point[k] for k in ('mode', 'positionUs', 'status', 'liveOffsetUs'))
                   for sample in samples)
    return dict(samples=len(samples), points=len(points),
                maxAbsConsoleClockDifferenceUs=max(abs(p['elapsedUs']-t) for p, t in zip(points, times)),
                presented=sum(p['framePresented'] for p in points),
                missingOffsets=sum(s['liveOffsetUs'] is None for s in samples),
                largestObservedBufferAheadUs=max(p['bufferedPositionUs']-p['positionUs'] for p in points),
                firstDeliveryAfter87Ms=round(min(c['endMs'] for c in connections
                    if c['phaseBytes'][6]) - 87000, 1),
                progressAfter87Us=summary['progressAfterRecovery'][2]['progressUpperBoundUs'])


if __name__ == '__main__':
    root = Path(__file__).parent
    names = ('low', 'smooth', 'fixed-low', 'fixed-smooth')
    plans = [load(root / name / 'plan.json') for name in names]
    for key in ('profileHash', 'mediaHash', 'dependencyHash', 'harnessHash'):
        assert len({p[key] for p in plans}) == 1
    for before, after in ((0, 1), (2, 3)):
        for key in ('sourceHash', 'dartHash', 'nativeHash'):
            assert plans[before][key] == plans[after][key]
    assert plans[0]['nativeHash'] != plans[2]['nativeHash']
    harness = Path('packages/yl_player/example/tool/ios_live_baseline.dart')
    assert hashlib.sha256(harness.read_bytes()).hexdigest() == plans[0]['harnessHash']
    checks = {name: review(root / name) for name in names}
    assert checks['fixed-low']['progressAfter87Us'] < checks['low']['progressAfter87Us']
    print(json.dumps(checks, indent=2))

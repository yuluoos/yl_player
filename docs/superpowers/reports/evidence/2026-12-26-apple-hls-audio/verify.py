"""Recalculate the traffic table, using the previous report's byte-interval counter."""
import gzip
import importlib.util
import json
from pathlib import Path
import sys

folder = Path(__file__).resolve().parent
previous = folder.with_name('2026-12-26-apple-hls-abr')
sys.path.insert(0, str(previous))
spec = importlib.util.spec_from_file_location('abr', previous / 'verify.py')
abr = importlib.util.module_from_spec(spec)
spec.loader.exec_module(abr)
read_run = abr.read_run


def measure(run):
    result = abr.measure(run)
    # Segments in this fixture span one second. The nearest reported
    # geometry change is not a sample-accurate decoder timestamp.
    changes = result['widths']
    high = 0
    for i, (width, start) in enumerate(changes):
        end = changes[i + 1][1] if i + 1 < len(changes) else result['position']
        if width == 640:
            high += max(0, min(end, 40000) - start)
    # Separate concurrent full reopens from sequential restarts. The
    # interval counter above still owns the byte totals.
    seen = {}
    overlap = sequential = 0
    for request in sorted(run['requests'], key=lambda r: r['startMs']):
        name = request['asset']
        if '/chunk-2-' not in name or not request['bodyBytesWritten']:
            continue
        if name in seen:
            if request['startMs'] < seen[name]:
                overlap += 1
            else:
                sequential += 1
        seen[name] = max(seen.get(name, 0), request['endMs'])
    return dict(result, highMs=high, overlappingAudio=overlap, sequentialAudio=sequential)


def verify():
    records = json.loads(gzip.decompress((folder / 'observations.json.gz').read_bytes()))
    expected = json.loads((folder / 'results.json').read_text())
    groups = {}
    for name, data in records.items():
        build, _, mode, index = name.split('-')
        result = measure(data)
        assert json.loads(json.dumps(result)) == expected[name], name
        assert not any(req.get('strongETag') for req in data['requests']), name
        if mode in ('audio', 'high'):
            target = 'chunk-2-' if mode == 'audio' else 'chunk-1-'
            path = f'network-period-5/{target}00002.m4s'
            assert any(r['asset'] == path and r['outcome'] == 'disconnected' and
                       r['bodyBytesWritten'] == (4096 if mode == 'audio' else 8192)
                       for r in data['requests']), name
        if result['event'] != 'end' or result['state'] != 'completed':
            print('Incomplete', name, result['event'], result['state'])
            continue
        peer = {7: 'j', 8: 'k', 9: 'l'}[int(index) // 10] if build == 'h' else 'h'
        other = expected[f'{peer}-h-{mode}-{index}']
        if other['event'] != 'end' or other['state'] != 'completed':
            print('Excluded unpaired result', name)
            continue
        group = {7: 'trial-j', 8: 'trial-k', 9: 'final'}[int(index) // 10]
        groups.setdefault((group, mode, build), []).append(result)
        groups.setdefault((group, 'all', build), []).append(result)
    assert set(records) == set(expected)
    for name in records:
        build, _, mode, index = name.split('-')
        candidate = {7: 'j', 8: 'k', 9: 'l'}[int(index) // 10]
        for b in ('h', candidate):
            assert f'{b}-h-{mode}-{index}' in records
    print(len(records), 'verified')
    keys = ['total', 'repeated', 'audio', 'video', 'other', 'cross', 'overlappingAudio', 'sequentialAudio', 'highMs', 'n', 'ms']
    print('group profile build runs', *keys)
    for (group, mode, build), rows in sorted(groups.items()):
        print(group, mode, build, len(rows), *[sum(r[key] for r in rows) for key in keys])


if __name__ == '__main__':
    verify()

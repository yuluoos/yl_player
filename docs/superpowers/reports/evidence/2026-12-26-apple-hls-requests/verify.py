"""Verify macOS HLS runs and separate the first upgrade from later switches."""
import gzip
import importlib.util
import json
from pathlib import Path
import re
from statistics import median

folder = Path(__file__).resolve().parent
previous = folder.with_name('2026-12-26-apple-hls-audio')
spec = importlib.util.spec_from_file_location('audio', previous / 'verify.py')
audio = importlib.util.module_from_spec(spec)
spec.loader.exec_module(audio)
read_run = audio.read_run


def measure(run):
    result = audio.measure(run)
    # Count only slots transferred at both rates during the initial low
    # and high runs. A later downshift starts a separate transition.
    opening = set()
    overlap = set()
    high = False
    switched_back = False
    active = {}
    concurrent_video = 0
    for request in sorted(run['requests'], key=lambda r: r['startMs']):
        name = request['asset']
        video = re.fullmatch(r'network-period-(\d+)/chunk-([01])-(\d+)\.m4s', name)
        if not video or not request['bodyBytesWritten']:
            continue
        if request['startMs'] < active.get(name, 0):
            concurrent_video += 1
        active[name] = max(active.get(name, 0), request['endMs'])
        period, track, index = video.groups()
        slot = period, index
        if track == '0':
            if high:
                switched_back = True
            else:
                opening.add(slot)
        elif not switched_back:
            high = True
            if slot in opening:
                overlap.add(slot)
    return dict(result, firstCross=len(overlap), overlappingVideo=concurrent_video)


def verify():
    probes = json.loads((folder / 'parallel.json').read_text())
    assert {(r['track'], r['outage'], r['version']) for r in probes} == {
        (t, o, v) for t in ('audio', 'video') for o in (True, False) for v in ('l', 'o')}
    for row in probes:
        assert row['bodyBytes'] == (2 if row['version'] == 'l' else 1) * row['bytesPerReader']
    records = json.loads(gzip.decompress((folder / 'observations.json.gz').read_bytes()))
    expected = json.loads((folder / 'results.json').read_text())
    assert set(records) == set(expected)
    groups = {}
    for name, data in records.items():
        build, _, mode, index = name.split('-')
        result = measure(data)
        assert json.loads(json.dumps(result)) == expected[name], name
        assert not any(req.get('strongETag') for req in data['requests']), name
        if mode in ('audio', 'high'):
            track = 2 if mode == 'audio' else 1
            path = f'network-period-5/chunk-{track}-00002.m4s'
            assert any(r['asset'] == path and r['outcome'] == 'disconnected' and
                       r['bodyBytesWritten'] == (4096 if mode == 'audio' else 8192)
                       for r in data['requests']), name
        group, candidate = {10: ('trial', 'n'), 11: ('final', 'o'), 12: ('display', 'o')}[int(index) // 10]
        assert build in ('l', candidate)
        for version in ('l', candidate):
            assert f'{version}-h-{mode}-{index}' in records
        peers = [expected[f'{v}-h-{mode}-{index}'] for v in ('l', candidate)]
        if any(r['event'] != 'end' or r['state'] != 'completed' for r in peers):
            print('Incomplete pair', name, result['state'], result['error'], result['ms'])
            assert group == 'trial', name
            continue
        if group == 'display' and index == '121':
            assert not data['frames']
            print('No window samples', name)
            continue
        if group == 'display':
            assert result['display'] and result['display']['samples'] > 0
            print(name, result['display'])
        for key in [mode, 'all'] + (['both'] if mode in ('weak', 'shift') else []):
            groups.setdefault((group, key, build), []).append(result)
    print(len(records), 'verified')
    keys = ['total', 'repeated', 'audio', 'video', 'other', 'firstCross', 'cross',
            'overlappingAudio', 'overlappingVideo', 'highMs', 'n', 'ms']
    print('group profile build runs', *keys, 'medianFirst')
    for (group, mode, build), rows in sorted(groups.items()):
        print(group, mode, build, len(rows), *[sum(r[key] for r in rows) for key in keys],
              median(r['first'] for r in rows))


if __name__ == '__main__':
    verify()

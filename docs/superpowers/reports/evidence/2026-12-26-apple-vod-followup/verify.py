"""Recompute cold-start medians, overlap and screen measurements from recorded runs."""
from collections import defaultdict
import gzip
from itertools import groupby
import json
from pathlib import Path
from statistics import median


def overlap(requests):
    ends = defaultdict(int)
    duplicate = [0, 0]
    for req in sorted(requests, key=lambda r: r.get('rangeStart') or 0):
        size = req['bodyBytesWritten']
        if size:
            name = req['asset']
            start = req['rangeStart']
            end = start + size
            duplicate[int('/chunk-' not in name)] += max(0, min(ends[name], end) - start)
            ends[name] = max(ends[name], end)
    return duplicate


def check_picture(window, result):
    visible = [i for i, frame in enumerate(window) if frame[2] < 1300]
    sequence = window[visible[0]:visible[-1] + 1]
    assert len(sequence) == result['updates']
    assert sum(frame[2] >= 1331 for frame in sequence) == result['black']
    assert sum(dark for dark, _ in groupby(sequence, key=lambda f: f[2] >= 1331)) == result['blackRuns']
    assert max(frame[2] for frame in sequence) == result['maxDark']


def main():
    directory = Path(__file__).resolve().parent
    results = json.loads((directory / 'results.json').read_text())
    with gzip.open(directory / 'observations.json.gz', 'rt') as stream:
        raw = json.load(stream)
    assert results.keys() == raw.keys()
    starts = defaultdict(list)
    for name, run in raw.items():
        stats = results[name]
        assert overlap(run['requests']) == [stats['dup'], stats['lists']]
        first = next(r['t'] for r in run['events'] if r['event'] == 'first')
        assert first == stats['first']
        assert run['events'][-1]['event'] == 'end'
        if name == 'e-h-tag-1':
            assert stats['error'] == 'avplayer.stall_timeout'
        else:
            assert stats['error'] is None
        if '-cold-' in name:
            label, index = name.split('-cold-')
            pair = 'first' if int(index) <= 5 else 'final'
            starts[(pair, label)].append(first)
        if '-post-' in name:
            target = 'network-period-1/chunk-1-00002.m4s'
            spans = [(r['status'], r['rangeStart'], r['bodyBytesWritten'])
                     for r in run['requests'] if r['asset'] == target and r['bodyBytesWritten']]
            if name.startswith('original-'):
                assert spans == [(200, 0, 8192), (200, 0, 8192), (200, 0, 45466)]
            else:
                assert spans == [(200, 0, 8192), (206, 8192, 8192), (206, 16384, 29082)]
        if run['window']:
            check_picture(run['window'], stats)
    for name, times in sorted(starts.items()):
        print(name, times, 'median (ms)', median(times))
    print('verified', len(raw), 'runs')


if __name__ == '__main__':
    main()

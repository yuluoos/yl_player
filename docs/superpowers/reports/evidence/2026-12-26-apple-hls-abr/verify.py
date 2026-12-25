import collections
import gzip
import itertools
import json
import re
import sys
from statistics import median
from pathlib import Path


def read_run(path):
    events = [json.loads(line) for line in (path / 'app.log').read_text().splitlines()
              if line.startswith('{"event"')]
    for event in events:
        event.pop('wall', None)
    frames = []
    if (path / 'meter.log').is_file():
        samples = [list(map(int, line.split()[1:])) for line in (path / 'meter.log').read_text().splitlines()
                   if line.startswith('FRAME ')]
        frames = [[pts - samples[0][1], dark, signature] for _, pts, dark, _, signature in samples]
    requests = [json.loads(line) for line in (path / 'requests.jsonl').read_text().splitlines()]
    return dict(events=events, frames=frames, requests=[{k: row[k] for k in (
        'asset', 'rangeStart', 'rangeEndExclusive', 'status', 'startMs', 'endMs',
        'outcome', 'bodyBytesWritten', 'strongETag', 'profile') if k in row} for row in requests])


def display_stats(frames):
    if not frames:
        return None
    visible = [i for i, (_, dark, _) in enumerate(frames) if dark < 1300]
    assert visible
    frames = frames[visible[0]:visible[-1] + 1]
    changes = [next(group)[0] for _, group in itertools.groupby(frames, key=lambda row: row[2])]
    changes.append(frames[-1][0])
    gaps = [b[0] - a[0] for a, b in zip(frames, frames[1:])]
    return dict(samples=len(frames), black=sum(dark >= 1331 for _, dark, _ in frames),
                spanUs=frames[-1][0] - frames[0][0], maxGapUs=max(gaps),
                longestSameUs=max(b - a for a, b in zip(changes, changes[1:])))


def measure(data):
    events, requests = data['events'], data['requests']
    end = events[-1]
    duplicate = collections.Counter()
    written = collections.Counter()
    covered = collections.Counter()
    variants = collections.defaultdict(set)
    for req in sorted(requests, key=lambda r: r.get('rangeStart') or 0):
        name, length = req['asset'], req['bodyBytesWritten']
        if not length:
            continue
        chunk = re.fullmatch(r'network-period-(\d+)/chunk-([012])-(\d+)\.m4s', name)
        kind = 'other'
        if chunk:
            period, track, index = chunk.groups()
            kind = 'audio' if track == '2' else 'video'
            if kind == 'video':
                variants[period, index].add(track)
        start = req['rangeStart']
        written[kind] += length
        duplicate[kind] += max(0, min(covered[name], start + length) - start)
        covered[name] = max(covered[name], start + length)
    widths = [(int(w), next(group)['p']) for w, group in itertools.groupby(
        (e for e in events if e['frame'] and e['w']), key=lambda e: e['w'])]
    first = next((e['t'] for e in events if e['event'] == 'first'), None)
    return dict(total=sum(written.values()), media=written['audio'] + written['video'],
                repeated=duplicate['audio'] + duplicate['video'], audio=duplicate['audio'],
                video=duplicate['video'], other=duplicate['other'], cross=sum(len(x) > 1 for x in variants.values()),
                requests=len(requests), zero=sum(not r['bodyBytesWritten'] for r in requests),
                event=end['event'], first=first, elapsed=None if first is None else end['t'] - first,
                display=display_stats(data['frames']),
                n=end['n'], ms=end['ms'], position=end['p'], state=end['s'], error=end['error'], widths=widths)


def verify():
    folder = Path(__file__).parent
    raw = json.loads(gzip.decompress((folder / 'observations.json.gz').read_bytes()))
    expected = json.loads((folder / 'results.json').read_text())
    results = {}
    for case, data in raw.items():
        assert data['events'][-1]['event'] in ('end', 'TimeoutException'), case
        assert not any(row.get('strongETag') for row in data['requests']), case
        results[case] = measure(data)
        if 'high' in case:
            assert any(r['asset'] == 'network-period-5/chunk-1-00002.m4s' and
                       r['outcome'] == 'disconnected' and r['bodyBytesWritten'] == 8192
                       for r in data['requests']), case
        if 'view' in case or 'screen' in case:
            assert results[case]['display']['spanUs'] > 30_000_000, case
    assert json.loads(json.dumps(results)) == expected
    print(len(results), 'runs verified')
    groups = collections.defaultdict(list)
    for case, result in results.items():
        build, _, mode, index = case.split('-')
        group = 'pilot' if int(index) < 50 else 'final'
        if result['event'] != 'end' or result['state'] != 'completed':
            print('Incomplete run excluded from full-length totals', case, result['event'])
            continue
        groups[group, mode, build].append(result)
    for key, rows in sorted(groups.items()):
        print(*key, len(rows), 'runs')
        for k in ('total', 'repeated', 'video', 'audio', 'cross', 'n', 'ms'):
            values = [r[k] for r in rows]
            print(' ', k, values, 'median', median(values), 'sum', sum(values))


if __name__ == '__main__':
    if sys.argv[1:]:
        for directory in sys.argv[1:]:
            print(directory, measure(read_run(Path(directory))))
    else:
        verify()

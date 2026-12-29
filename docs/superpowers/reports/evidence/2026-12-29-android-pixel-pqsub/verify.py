"""Recompute the Pixel clear-HDR results offline. Run from the repository root."""
from hashlib import sha256
from pathlib import Path
import gzip
import json
import statistics

HERE = Path(__file__).resolve().parent
receipt = json.loads((HERE / 'receipt.json').read_text())
for group, base in [('evidence', HERE), ('current', Path.cwd())]:
    for name, expected in receipt[group].items():
        assert sha256((base / name).read_bytes()).hexdigest() == expected, name


def load(name):
    result = json.loads(gzip.decompress((HERE / (name + '.json.gz')).read_bytes()))
    rows = result['rows']
    assert sum('done' in row for row in rows) == 1
    assert not any('error' in row for row in rows)
    steps = [row for row in rows if 'step' in row]
    assert steps and all(row['native'] == name.endswith('-layout') for row in steps)
    assert all(row['decoder'] == 'c2.exynos.hevc.decoder' for row in steps)
    return rows, {s['phase']: s for s in result['samples']}


def pace(name):
    rows, _ = load(name + '-pace')
    changes = [r for r in rows if r.get('change') and r['cue'].startswith('T')]
    delays = {}
    for row in changes:
        n = int(row['cue'][1:])
        assert n not in delays and 1 <= n <= 18
        delays[n] = row['pos'] - 800 - (n - 1) * 400
        assert 0 <= delays[n] < 160
    print(name, 'entry (ms)', delays)
    return delays


def pixels(name):
    rows, _ = load(name + '-pace')
    samples = [t['data'] for t in rows if 'data' in t and t['data'][0] >= 0]
    assert all(a[0] <= b[0] for a, b in zip(samples, samples[1:]))
    starts = [20 + i * 14 + i % 3 for i in range(12)]
    delays, gaps = [], []
    for i, start in enumerate(starts):
        end = starts[i + 1] if i + 1 < len(starts) else 190
        slot = [s for s in samples if start <= s[0] < end]
        lit = [s for s in slot if s[9] > 0]
        if not lit:
            continue
        # Classify width from the image alone. Do not use the Dart cue string.
        assert all((s[11] - s[10] > 50) == (i % 2 == 0) for s in lit)
        delays.append((lit[0][0] - start) * 40)
        gaps.append(any(s[9] == 0 and s[0] > lit[-1][0] for s in slot))
    print(name, 'valid samples', len(samples), 'entry (ms)', delays,
          'median', statistics.median(delays), 'clear gaps', sum(gaps))
    return delays, gaps


assert len(pace('baseline')) == 12
assert len(pace('fixed')) == 18
old, _ = pixels('original')
new, gaps = pixels('pixels')
assert len(old) < len(new) == 12 and all(gaps)
assert statistics.median(new) < statistics.median(old)
_, before = load('baseline-layout')
assert before['seek']['mark'] == 230 and before['remount']['mark'] == 232
assert all(before[p]['mark'] < 0 and before[p]['caption'] > 0 for p in ['keySwap', 'resume'])
rows, after = load('fixed-layout')
for label, frame, text in [('remount', 230, 'MMMMMMMMMM'), ('keySwap', 330, 'III')]:
    samples = [s for s in rows if s.get('phase') == label]
    assert samples and all(s['pos'] == frame * 40 and s['cue'] == text and
                           s['data'][0] == frame and s['data'][7] == 4 for s in samples)
    assert after[label]['mark'] == frame
    print(label, 'matched', len(samples), 'paused frames at', frame)
for shot in after.values():
    assert shot['caption'] and shot['control']
    x0, y0, x1, y1 = shot['bbox']
    assert 0 < x0 < x1 < 1440 and 1155 < y0 < y1 < 1965
    assert (x1 - x0 > 200) == (shot['phase'] == 'remount')
assert after['resume']['mark'] > 330
assert len({s['data'][0] for s in rows if s.get('phase') == 'resume'}) > 5

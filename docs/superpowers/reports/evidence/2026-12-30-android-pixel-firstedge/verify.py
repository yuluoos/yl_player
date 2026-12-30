"""Verify the numeric observations offline. No device or APK is required."""
import gzip
import hashlib
import json
from pathlib import Path
from statistics import mean
import sys

ROOT = Path(__file__).resolve().parent
sys.path.insert(0, str(ROOT.parents[4] / 'tool' / 'decoder_probe'))
from android_budget.pixel_hdr_composition import classify

receipt = json.loads((ROOT / 'receipt.json').read_text())


def read(name):
    raw = (ROOT / (name + '.json.gz')).read_bytes()
    assert hashlib.sha256(raw).hexdigest() == receipt['observations'][name]
    return json.loads(gzip.decompress(raw))


def releases(tag):
    rows = read(tag + '-output')
    origin = rows[0][0]
    # This fixture is constant-rate and has no B frames.
    assert all(pts == origin + i * 40000 for i, (pts, _, _) in enumerate(rows))
    return rows


def probe():
    sent = releases('trace')
    copies = [r for r in read('trace-sync') if 'frame' in r]
    assert len(copies) == 12 and len({r['tag'] for r in copies}) == 1
    for row in copies:
        values = row['stripe']
        pairs = list(zip(values, values[16:]))
        assert len(pairs) == 16 and all(abs(a - b) >= 22 for a, b in pairs)
        code = sum((a > b) << (15 - i) for i, (a, b) in enumerate(pairs))
        assert code == 0xA000 | row['frame']
    first, second = copies[:2]
    last = max(i for i, (_, t, _) in enumerate(sent) if t <= first['ns1'])
    later = sent[first['frame']][1] - first['ns1']
    assert first['frame'] > last >= second['frame'] and later > 0
    assert any(p['stripe'] == first['stripe'] for p in copies[1:])
    print('PixelCopy', first['frame'], second['frame'], 'last released', last,
          'future release after callback (ms)', round(later / 1e6, 2))


def screen(tag):
    app = read(tag + '-sync')
    assert app[0]['native'] and app[0]['decoder'] == 'c2.exynos.hevc.decoder'
    assert app[-1]['done'] and app[-2]['status'] == 'playing'
    rows = read(tag + '-screen')
    bins = classify(rows)
    assert all(a[2] < b[2] for a, b in zip(rows, rows[1:]))
    print(tag, len(rows), 'first frames', [r[2] for r in rows[:4]],
          'matched/missed by phase', bins)


def presentation(tag):
    sent = releases(tag)
    layers = read(tag + '-layers')
    def unique(samples):
        return sorted({tuple(r) for _, records in samples for r in records},
                      key=lambda r: r[1])
    video = max((unique(v) for k, v in layers.items() if k != 'window'), key=len)
    window = unique(layers['window'])
    # Require an exact match of releaseTimeNs to desiredPresentTime.
    targets = {request: i for i, (_, _, request) in enumerate(sent)}
    actual = {targets[t]: at for t, at, _ in video if t in targets}
    print(tag, 'video timestamps matched', len(actual), '/', len(video))
    assert len(actual) == len(video)
    # The window changes once per 240 ms static caption. Do not assign
    # the initial onset, a missing transaction or multiple updates to a swap.
    swaps = {}
    missing = []
    for frame in range(26, 476, 6):
        updates = [at for _, at, _ in window
                   if frame in actual and abs(at - actual[frame]) < 120000000]
        if len(updates) != 1:
            missing.append(frame)
            continue
        swaps[frame] = (updates[0] - actual[frame]) / 1e6
    print(tag, 'unpaired', missing)
    return swaps


if __name__ == '__main__':
    probe()
    for name in ('trace', 'edge', 'half'):
        screen(name)
    builds = receipt['builds']
    assert builds['timing']['dart'] == builds['half']['dart']
    assert builds['ten']['dart'] == builds['edge']['dart']
    assert len({builds[n]['dex'] for n in ('timing', 'control', 'ten')}) == 1
    runs = {tag: presentation(tag) for tag in ('control', 'timing', 'ten')}
    common = set.intersection(*(set(r) for r in runs.values()))
    assert len(common) >= 60
    for tag, values in runs.items():
        errors = [values[i] for i in sorted(common)]
        print(tag, 'common', len(common), 'early, same, late',
              sum(d < 0 for d in errors), errors.count(0), sum(d > 0 for d in errors),
              'mean absolute ms', round(mean(map(abs, errors)), 3),
              'range', round(min(errors), 3), round(max(errors), 3),
              'prior misses', {k: round(values[k], 2) for k in (332, 398, 434, 452)
                               if k in values})

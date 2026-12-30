"""Recompute Pixel refresh alignment from archived device timestamps offline."""
import gzip
import hashlib
import json
from pathlib import Path
from statistics import mean

ROOT = Path(__file__).resolve().parent
receipt = json.loads((ROOT / 'receipt.json').read_text())


def unique(samples):
    return sorted({tuple(r) for _, records in samples for r in records},
                  key=lambda r: r[1])


def score(tag, extended=False):
    raw = (ROOT / (tag + '.json.gz')).read_bytes()
    assert hashlib.sha256(raw).hexdigest() == receipt['observations'][tag]
    data = json.loads(gzip.decompress(raw))
    flutter, ticks = data['events']
    assert flutter[0]['native'] and flutter[0]['decoder'] == 'c2.exynos.hevc.decoder'
    sent, layers = data['output'], data['layers']
    origin = sent[0][0]
    assert all(pts == origin + i * 40000 for i, (pts, _, _) in enumerate(sent))
    # The first column in the SurfaceFlinger record must match exactly.
    targets = {request: i for i, (_, _, request) in enumerate(sent)}
    video = max((unique(v) for k, v in layers.items() if k != 'window'), key=len)
    presented = {}
    for t, at, _ in video:
        # Ignore undated startup buffers and pre-caption surface rebinds.
        if t == 0 or targets[t] < 20:
            continue
        assert targets[t] not in presented
        presented[targets[t]] = at
    window = unique(layers['window'])
    short = tag in ('transition', 'ceiling')
    if not short:
        assert any(row.get('done') for row in flutter)
    errors = {}
    missing = []
    stop = 68 if short else 476
    if extended:
        assert tag == 'ceiling'
        stop = max(presented) + 1
    for frame in range(26, stop, 6):
        near = [at for _, at, _ in window
                if frame in presented and abs(at - presented[frame]) < 120000000]
        if len(near) != 1:
            missing.append(frame)
            continue
        errors[frame] = (near[0] - presented[frame]) / 1e6
    if extended:
        assert len(errors) == 19
        tag += ' (all paired)'
    else:
        assert len(errors) == (7 if short else 75)
    values = list(errors.values())
    print(tag, 'paired', len(values), 'early/same/late',
          sum(e < 0 for e in values), values.count(0), sum(e > 0 for e in values),
          'MAE ms', round(mean(map(abs, values)), 3),
          'missing', missing, 'ticks', len(ticks))
    print('mismatches', {f: round(e, 2) for f, e in errors.items() if e})
    return errors


if __name__ == '__main__':
    results = {k: score(k) for k in receipt['observations']}
    before, after = results['phase'], results['snapshot']
    assert len(before) == len(after) == 75
    assert sum(x < 0 for x in after.values()) < sum(x < 0 for x in before.values())
    assert sum(x > 0 for x in after.values()) < sum(x > 0 for x in before.values())
    extended = score('ceiling', extended=True)
    assert all(extended[i] == e for i, e in results['ceiling'].items())

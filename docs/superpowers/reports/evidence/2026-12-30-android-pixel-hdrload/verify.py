"""Recalculate recorded Pixel 6 Pro measurements offline with Python 3."""
from collections import Counter
import gzip
import hashlib
import json
from pathlib import Path
import statistics

ROOT = Path(__file__).resolve().parent
receipt = json.loads((ROOT / 'receipt.json').read_text())


def read(name):
    path = ROOT / (name + '.json.gz')
    raw = path.read_bytes()
    assert hashlib.sha256(raw).hexdigest() == receipt['observations'][path.name]
    return json.loads(gzip.decompress(raw))


def run(name, native=True):
    head, *rows, end = read(name)
    assert end['done'] and head['native'] is native
    assert head['decoder'] == 'c2.exynos.hevc.decoder'
    return rows


def cpu(name, native):
    meter, *marks = run(name, native)
    t, c, h, m, hz, *start = meter['start']
    u, d, k, n, hz2, *stop = meter['end']
    assert hz == hz2 and k == h == 0 and not meter['selected']
    elapsed = u - t
    played = meter['pos'] - meter['from']
    assert elapsed >= 14500 and abs(played - elapsed) < 300
    assert meter['status'] == 'playing' and 55 <= meter['updates'] <= 60
    assert len(marks) == 4 and all(p['frame'] >= 0 and
                                   p['cover'] == (4 if native else -9) for p in marks)
    # Thread groups are snapshots of surviving tasks. Total uses process time.
    total = 100 * (d - c) / elapsed
    main = 100 * (n - m) / 1e6 / elapsed
    def group(i):
        return (stop[i] - start[i]) * 100000 / hz / elapsed
    print(name, f'process={total:.2f}% main={main:.2f}% raster={group(2):.1f}% '
          f'mali={group(9):.1f}%', elapsed, played, [p['frame'] for p in marks])
    return total


def pressure(name, lead):
    rows = run(name + '-sync')
    edges = read(name + '-edges')
    targets = list(range(1120, 15121, 1000))
    assert sorted({p['target'] for p in rows}) == targets
    assert all(p['frame'][0] >= 0 and p['frame'][4:6] == [4, 0] for p in rows)
    onset, clear, jumps = [], [], []
    for i, target in enumerate(targets):
        frames = [p['frame'] for p in rows if p['target'] == target]
        jumps.extend((a[0], b[0]) for a, b in zip(frames, frames[1:]) if b[0] < a[0])
        lit = [j for j, f in enumerate(frames) if f[1]]
        assert lit and lit[-1] + 1 < len(frames)
        assert all((frames[j][3] - frames[j][2] > 50) == (i % 2 == 0) for j in lit)
        assert any(t == target - lead for t, *_ in edges)
        onset.append(frames[lit[0]][0] * 40 - target)
        clear.append(frames[lit[-1] + 1][0] * 40 - target - 240)
    retries = sum(1 <= t - p <= 12 and now >= t and delay == 1
                  for t, p, now, delay in edges)
    print(name, len(rows), 'onset', onset, 'mean', round(statistics.mean(onset), 1),
          'median', statistics.median(onset), 'clear', (min(clear), max(clear)),
          'fast retries', retries, 'backwards', jumps)
    if name == 'tuned':
        assert min(onset) >= 0 and max(onset) <= 80 and max(map(abs, clear)) <= 40
        assert retries > 0


def switch():
    *rows, end = read('switch-transition')
    assert end['done']
    starts = [p for p in rows if 'native' in p] + [end]
    assert [(p['phase'], p['native']) for p in starts[:-1]] == [
        ('hdr', True), ('sdr', False), ('restored', True)]
    screen = read('switch-screen')
    for begin, following in zip(starts, starts[1:]):
        marks = [p for p in rows if p['phase'] == begin['phase'] and 'frame' in p]
        assert len(marks) == 14
        assert all(p['cover'] == (4 if begin['native'] else -9) for p in marks)
        native = [p['frame'] for p in marks]
        system = [f for t, u, f in screen if begin['epoch'] <= t and u < following['epoch']]
        assert len(system) == (0 if begin['phase'] == 'restored' else 8)
        for ids in (native, system):
            assert all(f >= 0 for f in ids) and sorted(set(ids)) == ids
        print(begin['phase'], 'app', native, 'system', system)


def phase():
    assert run('phase-sync')[0]['status'] == 'playing'
    bins = Counter()
    for _, _, f, count, left, right in read('phase-screen'):
        assert 20 <= f < 476
        i, k = divmod(f - 20, 6)
        match = count > 0 and (right - left > 160) == (i % 2 == 0)
        bins[k, match] += 1
        if not match:
            print('mismatch at frame', f, 'offset', k, 'width', right - left)
    print('matched/other by offset', [(bins[k, True], bins[k, False]) for k in range(6)])
    assert bins[5, True] > 0 and not any(bins[k, False] for k in range(1, 6))


if __name__ == '__main__':
    texture = cpu('compare-texture', False)
    cpu('compare-native', True)
    assert cpu('route-file', True) < texture
    for stage, allowance in [('stress', 0), ('lead', 40), ('tuned', 60)]:
        pressure(stage, allowance)
    switch()
    phase()

"""Check the archived numeric observations without a connected device."""
import gzip
from hashlib import sha256
import json
from pathlib import Path
from statistics import mean, median

ROOT = Path(__file__).resolve().parent
STARTS = [1000, 1520, 2000, 2520, 3040, 3520, 4040, 4520, 5040, 5600,
          6080, 6600, 7080, 7600, 8080, 8640, 9120, 9640, 10120, 10640,
          11120, 11600, 12080, 12800, 13280, 13800, 14280, 14800]


def read(version, case):
    rows = json.loads(gzip.decompress((ROOT / f'{version}-{case}.json.gz').read_bytes()))
    if case == 'edges':
        return rows
    assert rows[-1]['done']
    if case == 'cost':
        return rows[:-1]
    assert rows[0]['case'] == case and not rows[0]['native']
    assert rows[0]['decoder'] == 'c2.exynos.hevc.decoder'
    return rows[1:-1]


def timing(version, starts):
    edges = read(version, 'edges')
    frames = [r['frame'] for r in read(version, 'sync') if r['frame'][0] >= 0]
    assert all(a[0] <= b[0] for a, b in zip(frames, frames[1:]))
    pixels, positions = [], []
    for i, start in enumerate(starts):
        lit = [f for f in frames if start-80 <= f[0]*40 < start+400 and f[1]]
        assert lit and all((f[3]-f[2] > 50) == (i % 2 == 0) for f in lit)
        pixels.append(lit[0][0]*40 - start)
        positions.append(next(p-start for t, p, _, _ in edges if t == start and p >= start))
    assert min(pixels) >= 0
    retries = [t for t, p, clock, wait in edges if wait == 1]
    assert len(retries) == len(set(retries))
    print(version, len(frames), 'valid copies,', len(pixels), 'cues,', len(retries), 'fast retries')
    for name, values in [('pixels', pixels), ('published', positions)]:
        print(name, 'mean / median / max ms', round(mean(values), 2), median(values), max(values))
    if version == 'old':
        assert [11600, 11598, 11608, 50] in edges and [14800, 14793, 14803, 50] in edges
    if version == 'edge':
        assert any(t in starts for t in retries)
        print('onset retries', [(t, positions[starts.index(t)], pixels[starts.index(t)])
                                 for t in retries if t in starts])
    return max(pixels), max(positions)


def cpu(row):
    t, c, h, thread = row['start']
    end, cpu_end, heat, thread_end = row['end']
    assert h == heat == 0 and end >= t and cpu_end >= c and thread_end >= thread
    return end-t, cpu_end-c, (thread_end-thread)/1e6


def idle(version):
    row, = read(version, 'idle')
    elapsed, process, main = cpu(row)
    assert not row['selected'] and not row['cue'] and row['status'] == 'playing'
    assert 14500 <= elapsed < 14700 and row['pos']-row['from'] > 14000
    print(version, row['updates'], 'updates, CPU % process / main',
          round(process*100/elapsed, 2), round(main*100/elapsed, 3))


def cost():
    data = read('edge', 'cost')
    assert [r['version'] for r in data] == ['old', 'new', 'new', 'old', 'new', 'old', 'old', 'new']
    for version in ('old', 'new'):
        rows = [r for r in data if r['version'] == version]
        assert all(r['count'] == 300000 for r in rows)
        print(version, 'median CPU ms per batch, process / main',
              median(cpu(r)[1] for r in rows), round(median(cpu(r)[2] for r in rows), 3))


if __name__ == '__main__':
    receipt = json.loads((ROOT / 'receipt.json').read_bytes())
    for name, digest in receipt['evidence'].items():
        assert sha256((ROOT / name).read_bytes()).hexdigest() == digest
    old = timing('old', STARTS)
    new = timing('fixed', STARTS)
    assert new[0] < old[0] and new[1] < old[1]
    timing('edge', list(range(800, 15200, 480)))
    dense = [r['frame'] for r in read('dense', 'sync') if r['frame'][0] >= 0]
    assert [5120, 5118, 5130, 1] in read('edge', 'edges')
    assert not any(r['frame'][0] == 130 for r in read('edge', 'sync'))
    assert any(r[0] == 5120 and r[1] == 5120 for r in read('dense', 'edges'))
    first = next(f for f in dense if f[0]*40 >= 5120 and f[1])
    assert first[3] - first[2] <= 50
    print('dense 5120 ms, first observed delay', first[0]*40 - 5120)
    idle('old')
    idle('fixed')
    cost()

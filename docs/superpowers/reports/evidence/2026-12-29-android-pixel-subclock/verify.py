"""Recompute caption timing and process CPU offline, with no device or images."""
import gzip
from hashlib import sha256
import json
from pathlib import Path
from statistics import mean, median

ROOT = Path(__file__).resolve().parent


def read(build, mode):
    path = ROOT / f'{build}-{mode}.json.gz'
    rows = json.loads(gzip.decompress(path.read_bytes()))
    assert rows[0]['case'] == mode and rows[-1]['done']
    assert rows[0]['decoder'] == 'c2.exynos.hevc.decoder' and not rows[0]['native']
    return rows[1:-1]


def observe(rows, start, end, wide):
    frames = [r['frame'] for r in rows if r['frame'][0] >= 0]
    visible = [j for j, f in enumerate(frames) if f[1] > 0]
    assert visible and visible == list(range(visible[0], visible[-1] + 1))
    assert all((frames[j][3] - frames[j][2] > 50) == wide for j in visible)
    # Use observation indices, since consecutive copies can show the same frame.
    blank = frames[visible[-1] + 1]
    assert blank[1] == 0
    first = frames[visible[0]][0]
    assert start <= first < end <= blank[0]
    cue = 'MMMMMMMMMM' if wide else 'III'
    pos = next(r['pos'] for r in rows if r['cue'] == cue and start*40 <= r['pos'] < end*40)
    return (first - start)*40, (blank[0] - end)*40, pos - start*40


def sync(build):
    rows = read(build, 'sync')
    frames = [r['frame'][0] for r in rows if r['frame'][0] >= 0]
    assert sorted(frames) == frames and frames[0] < 20
    starts = [20 + i*15 + i*3 % 5 for i in range(25)]
    samples = []
    for i, (start, stop) in enumerate(zip(starts, starts[1:])):
        slot = [r for r in rows if start <= r['frame'][0] < stop]
        samples.append(observe(slot, start, start+6, i % 2 == 0))
    print(build, len(frames), 'valid copies,', len(samples), 'cues')
    for name, data in zip(('onset', 'clear', 'media'), zip(*samples)):
        print(f'{name} ms: mean {mean(data):.2f}, median {median(data)}, max {max(data)}')
    return [mean(times) for times in zip(*samples)]


def cpu(build, modes):
    selected = []
    for mode in modes:
        rows = read(build, mode)
        assert len(rows) == 2
        for i, row in enumerate(rows):
            active = row['selected']
            assert active == (mode == f'cpu{1-i}') and active == bool(row['cue'])
            t, c, h = row['start']
            t2, c2, h2 = row['end']
            assert h == h2 == 0 and 7000 <= t2-t < 7300
            assert row['status'] == 'playing' and row['pos'] - row['from'] > 6600
            if active:
                selected.append(row['updates'])
            print(build, mode, active, row['updates'], f'{100*(c2-c)/(t2-t):.2f}%')
    return selected


if __name__ == '__main__':
    receipt = json.loads((ROOT / 'receipt.json').read_text())
    for name, digest in receipt['evidence'].items():
        assert sha256((ROOT / name).read_bytes()).hexdigest() == digest
    before = sync('base')
    after = sync('tuned')
    assert all(a < b for a, b in zip(after, before))
    old = cpu('base', ['cpu0', 'cpu1', 'plain'])
    new = cpu('tuned', ['cpu0', 'cpu1'])
    assert max(new) < min(old)
    rows = read('jump', 'jump')
    for target, start in [(9, 228), (6, 152)]:
        sequence = [r for r in rows if r['target'] == target]
        print('seek', target, 'onset/clear/media ms', observe(sequence, start, start+5, target == 6))

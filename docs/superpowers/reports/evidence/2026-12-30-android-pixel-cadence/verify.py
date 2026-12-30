"""Recompute Pixel refresh alignment from archived device timestamps offline."""
import gzip
import hashlib
import json
from pathlib import Path
from statistics import mean

ROOT = Path(__file__).resolve().parent


def unique(samples):
    return sorted({tuple(r) for _, records in samples for r in records},
                  key=lambda r: r[1])


def score(tag, folder=ROOT):
    receipt = json.loads((folder / 'receipt.json').read_text())
    raw = (folder / (tag + '.json.gz')).read_bytes()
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
    rates = [period / 1e6 for period, _ in layers['window']]
    print(tag, 'display periods (ms)', [round(v, 2) for v in rates])
    assert rates[0] < 9 and rates[-1] > 16
    events = [event for row in flutter for event in row.get('events', [])]
    swaps = {int(row[0]): row for row in data.get('swaps', [])}
    errors = {}
    for frame in range(26, 68, 6):
        target = sent[frame][2]
        near = [(at, ready) for _, at, ready in window
                if abs(at - presented[frame]) < 120000000]
        assert len(near) == 1, (tag, frame, len(near))
        at, ready = near[0]
        errors[frame] = (at - presented[frame]) / 1e6
        ms = frame * 40
        row = swaps.get(ms)
        if tag == 'shift':
            # Every observed transition must have its own complete Flutter
            # event and a worker tick at the position used for that event.
            assert row and 40 <= ms - int(row[1]) <= 80
            index = (frame - 20) // 6
            pos, length, change, vsync, built = events[index]
            assert length == (3 if index % 2 else 10)
            assert int(row[1]) <= pos < ms and change <= built
            assert 0 < target - vsync * 1000 < 80000000
            assert any(p == pos and int(row[4]) <= n < target for p, n, _ in ticks)
        print('frame', frame, 'error ms', round(errors[frame], 3),
              'window ready relative to target ms', round((ready - target) / 1e6, 2),
              'Hz, wait ms', row[2:4] if row else None)
    values = list(errors.values())
    print('early/same/late', sum(e < 0 for e in values), values.count(0),
          sum(e > 0 for e in values), 'MAE ms', round(mean(map(abs, values)), 3))
    if tag == 'shift':
        assert float(swaps[1520][2]) > 110
        for frame in (44, 50):
            row = swaps[frame * 40]
            assert 58 <= float(row[2]) <= 62
            # Still on the fast grid. Check that the timer was armed one
            # 120 Hz period earlier than the legacy 44 ms lead.
            release = sent[frame - 1][2] + 5 * 8333333
            assert abs(release - sent[frame][2]) < 1000000
            lead = release - int(row[4]) - int(row[3]) * 1000000
            assert abs(lead - 52333333) < 1000000
    return errors


if __name__ == '__main__':
    baseline = score('ceiling', ROOT.parent / '2026-12-30-android-pixel-refresh')
    assert baseline[44] > 16
    assert all(value == 0 for value in score('shift').values())

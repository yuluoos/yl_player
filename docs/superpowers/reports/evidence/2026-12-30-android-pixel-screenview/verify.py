"""Offline checks for the private secondary display. No device access."""
import hashlib
import json
from pathlib import Path

HERE = Path(__file__).resolve().parent


def verify():
    data = json.loads((HERE / 'presentation.json').read_bytes())
    assert data['device'] == 'Pixel 6 Pro' and data['api'] == '36' and data['removed']
    builds = json.loads((HERE / 'builds.json').read_bytes())
    assert builds['apk'] == data['sha256']
    assert not builds['physicalExternalTested'] and not builds['protectedPixelsCaptured']
    for name, expected in builds['inputs'].items():
        assert hashlib.sha256((HERE / name).read_bytes()).hexdigest() == expected
    displays = []
    for line in data['output']:
        tag, display, flags = line.split()
        assert tag == 'OUTPUT' and int(display) > 0 and int(flags.split('=')[1]) == 12
        displays.append(int(display))
    assert len(set(displays)) == len(displays) == 3
    assert data['rows'][-1] == {'done': True}
    assert [r for r in data['rows'] if 'requested' in r] == [
        dict(display=d, requested=size) for d, size in zip(displays[1:], [[768, 768], [896, 600]])]
    rows = [r for r in data['rows'] if 'step' in r]
    assert len({r['session'] for r in rows}) == 1 and rows[0]['session']
    assert all(a['ts'] < b['ts'] for a, b in zip(rows, rows[1:]))
    steps = ['start', 'blank', 'paused', 'resumed', 'live', 'off']
    assert [(r['step'], r['i']) for r in rows] == [(s, i) for s in steps for i in range(2)]
    for row in rows:
        assert row['decoder'] == 'c2.exynos.h264.decoder' and not row['native']
        s = row['step']
        generation = 1 + steps.index(s) // 2
        w, h = [(960, 540), (768, 768), (896, 600)][generation - 1]
        assert [row['generation'], row['w'], row['h']] == [generation, w, h]
        assert row['size'] == [w, h] and not row['outside']
        assert row['state'] == ('paused' if s in ('blank', 'paused') else 'playing')
        if s == 'blank':
            assert not any(row[key][0] for key in ('video', 'control', 'text'))
            continue
        height = w * 9 // 16
        top = (h - height) // 2
        assert row['video'][1:] == [0, top, w-1, h-top-1]
        assert min(row['colors']) > .22*w*height
        assert row['control'] == [48*32, w//2-24, h//2-16, w//2+23, h//2+15]
        expected = [0xff0000, 0x00ff00, 0x0000ff, 0xffff00]
        if s != 'start':
            expected = [expected[i] for i in [1, 0, 3, 2]]
        assert len(row['points']) == len(row['colors']) == 4
        for actual, target in zip(row['points'], expected):
            assert all(abs((actual >> n & 255) - (target >> n & 255)) <= 25 for n in (0, 8, 16))
        count, left, y, right, bottom = row['text']
        if s == 'off':
            assert not count and not row['cue']
        else:
            assert row['cue'] == ('A' if s == 'start' else 'SECOND VIEW')
            assert count > 30 and h//2 < y < bottom < h-top and abs(left+right+1-w) <= 6
            assert right-left < 40 if s == 'start' else right-left > 100
    assert rows[2]['pos'] == rows[3]['pos'] < 20000
    assert rows[4]['pos'] == rows[5]['pos'] == 22000
    assert rows[-1]['pos'] > rows[8]['pos'] > rows[6]['pos'] > 22000
    print('Private output, removal, paused seek, live resize and cue clear verified.')


if __name__ == '__main__':
    verify()

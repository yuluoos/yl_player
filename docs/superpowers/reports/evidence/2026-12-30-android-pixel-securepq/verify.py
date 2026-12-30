"""Validate the secure decode route, cue layout, and actual display timestamps."""
import gzip
import json
import hashlib
from pathlib import Path

HERE = Path(__file__).resolve().parent


def check_run(data, count=None):
    rows = data['events']
    assert rows[-1]['passed'] and not rows[-2]['incomplete']
    assert [r['events'] for r in rows if 'events' in r] == [0]
    assert not any('command' in r or 'event' in r for r in rows)
    transfers = [r['timing'] for r in rows if r.get('timing', {}).get('phase') == 'transport']
    assert len(transfers) == data['connections'] == 1 and transfers[0]['outcome'] == 'returned'
    assert {r[0] for r in data['requests']} == {'mpd','mp4'}
    states = [r for r in rows if 'status' in r]
    assert states[0]['step'] == 'playing' and states[-2]['step'] == 'end'
    assert all(s['session'] == states[0]['session'] and s['protected'] and s['mode'] == 'hardware'
               and s['decoder'] == 'c2.exynos.hevc.decoder.secure' and s['status'] == 'playing'
               and s['error'] is None for s in states[:-1])
    assert states[-1]['status'] == 'idle' and not states[-1]['protected']
    ticks = [tick for tick in data['ticks'] if tick[-1]]
    assert all(t[2:4] == [6, 1] for t in ticks)
    assert all(a[-1] <= b[-1] for a, b in zip(ticks, ticks[1:]))
    watch = data['case'] == 'watch'
    times = [3000, 7000, 11000, 15000] if watch else [3000, 4200, 5400, 6600, 7800, 9000, 10200]
    labels = [1, 2, 3, 0] if watch else [1, 2, 3, 0, 4, 1, 0]
    times, labels = times[:count], labels[:count]
    samples = [r for r in rows if 'sample' in r]
    assert [r['layout'] for r in samples] == labels
    assert [r['change'] for r in rows if 'change' in r] == labels
    for r in samples:
        assert r['presented'] and r['visible'] and r['width'] == 640
        assert r['cue'] == ([r['layout']] if r['layout'] else [])
        assert r['inside'] == bool(r['layout'])
    assert states[-2]['pos'] - times[-1] >= 1000
    assert sum(t[0] > times[-1] for t in ticks) >= 2 and ticks[-1][-1] > ticks[-2][-1]
    assert 'BT2020_ITU_PQ' in data['signal']
    frames = data['output']
    assert frames[0][0] == 0 and all(r[0] % 40000 == 0 for r in frames)
    targets = {pts//1000: target for pts, _, target in frames}
    layers = data['layers']
    video = max((v for k,v in layers.items() if k.startswith('surface')), key=len)
    window = max((v for k,v in layers.items() if k.startswith('window')), key=len)
    result = []
    for ms in times:
        at, = [present for target, present, _ in video if target == targets[ms]]
        near = [present for _, present, _ in window if abs(present - at) < 400000000]
        assert len(near) <= 1
        result.append(round((near[0] - at) / 1e6, 3) if near else None)
    return result


def verify():
    builds = json.loads((HERE / 'builds.json').read_bytes())
    results = {}
    for tag, digest in builds['traces'].items():
        raw = (HERE / (tag + '.json.gz')).read_bytes()
        assert hashlib.sha256(raw).hexdigest() == digest
        data = json.loads(gzip.decompress(raw))
        results[tag] = check_run(data, {'cold': 2, 'opening': 1, 'onset': 1}.get(tag))
        print(tag, 'display error in ms', results[tag])
    assert results['timing'][0] > 100 and results['timing'][-1] is None
    assert results['lead'][0] > 40 and results['lead'][1] is None
    assert results['cold'][0] > 40
    assert results['opening'] == results['onset'] == [None]
    # Keep separate trials separate. Final watch contains its own full
    # opening, both changes and the removal at 15 seconds.
    assert len(results['watch']) == 4
    assert max(map(abs, results['watch'])) <= 40
    assert max(map(abs, results['lead'][2:])) <= 40
    assert abs(results['cold'][1]) <= 40


if __name__ == '__main__':
    verify()

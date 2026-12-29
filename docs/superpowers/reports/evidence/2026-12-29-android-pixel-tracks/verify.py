"""Offline Pixel checks. Uses counters and layout data only, never secure pixels."""
import hashlib
import itertools
import json
from pathlib import Path

HERE = Path(__file__).resolve().parent


def read(name):
    return json.loads((HERE / name).read_bytes())


def require(ok, reason):
    if not ok:
        raise ValueError(reason)


def check_run(name):
    data = read(name + '.json')
    media, rows = data['media'], data['records']
    require(media['verifiedTracks'] == media['distinctKids'] == 2, 'encrypted tracks')
    require(media['matchesDefault320'] and not media['matchesDefault854'], 'default id comparison')
    require(media['query'] == 1 and min(media['get320'], media['get854']) > 0 and
            media['marked'] == data['gets'] == 1 + media['get320'] + media['get854'], 'media GETs')
    require(rows[-1]['passed'] and not rows[-2]['incomplete'] and rows[-2]['omitted'] == 0, 'probe')
    require(not data['diagnostics'] and [r['events'] for r in rows if 'events' in r] == [0]
            and not any('command' in r or 'event' in r for r in rows), 'playback failures')
    transfers = [r['timing'] for r in rows if r.get('timing', {}).get('phase') == 'transport']
    require(data['upstream'] == len(transfers) == 1 and transfers[0]['outcome'] == 'returned', 'license')
    logs = data['logs']
    require(logs['start'] and logs['end'] and logs['all']['lines'] > 0 and
            all(logs['all'][k] == 0 for k in ('markers', 'credentials', 'origin', 'buffer', 'wire')), 'logs')
    states = [r for r in rows if 'status' in r]
    require(states[0]['step'] == 'playing' and states[-2]['step'] == 'end' and
            states[-2]['status'] == 'playing' and states[0]['session'], 'session')
    require(all(s['session'] == states[0]['session'] and s['protected'] and s['mode'] == 'hardware'
                and s['decoder'].endswith('.secure') and s['error'] is None for s in states[:-1]), 'secure route')
    stop = states[-1]
    require(stop['step'] == 'stopped' and stop['status'] == 'idle' and
            stop['session'] is None and not stop['protected'], 'stop')
    samples = [r for r in rows if 'sample' in r]
    for r in samples:
        require(r['presented'] and r['visible'] and sorted(r['tracks']) == [320, 854], 'catalog')
        require(r['selected'] == [r['width']], 'selected geometry')
        require(r['cue'] == ([r['layout']] if r['layout'] else []) and
                r['inside'] == bool(r['layout']), 'subtitle layout')
    frames = [list(map(int, s.split()[1:])) for s in data['counters'] if s.startswith('frame ')]
    require(all(width in (320, 854) and drm == 1 for _, width, count, _, drm in frames if count), 'DRM format')
    require(all(a[2] <= b[2] for a, b in zip(frames, frames[1:])), 'render counter')
    return rows, samples, states, frames, media['hashes']


def main():
    metadata = read('builds.json')
    for parent, field in [(HERE, 'evidence'), (HERE.parent, 'inputs')]:
        for name, digest in metadata[field].items():
            require(hashlib.sha256((parent / name).read_bytes()).hexdigest() == digest, name)
    rows, samples, states, frames, hashes = check_run('auto')
    by_step = {r['sample']: r for r in samples}
    require([r['target'] for r in rows if 'target' in r] == [854, 320], 'directions')
    require([r['denied'] for r in rows if 'denied' in r] == [True], 'protected embedded discovery')
    runs = [(width, list(span)) for width, span in itertools.groupby(frames, key=lambda r: r[1]) if width]
    require([width for width, _ in runs] == [320, 854, 320, 854], 'native switches')
    for width, span in runs:
        ready = [f for f in span if f[3] == 3]
        require(len(ready) > 1 and ready[-1][2] > ready[0][2] and ready[-1][0] > ready[0][0], 'new frames')
    for width in (854, 320):
        fixed = by_step['fixed' + str(width)]
        require(fixed['fixed'] == [width] and fixed['width'] == width and not fixed['automatic'], 'fixed')
    require(by_step['auto']['automatic'] and not by_step['auto']['fixed'], 'automatic')
    expected = {'first': 1, 'fixed854': 1, 'fixed320': 1, 'auto': 1, 'pause': 1, 'second': 3,
                'sought': 4, 'offset': 3, 'reset': 4, 'off': 0, 'resume': 0}
    require({key: r['layout'] for key, r in by_step.items()} == expected, 'cue transitions')
    require(all(s['status'] == 'paused' for s in states if s['step'] in
                ('pause', 'second', 'sought', 'offset', 'reset', 'off')), 'paused controls')
    require(by_step['pause']['pos'] == by_step['second']['pos'] < 9000 and
            all(by_step[k]['pos'] == 26000 for k in ('sought', 'offset', 'reset', 'off')) and
            by_step['resume']['pos'] > 27500, 'clock')
    rows, samples, states, frames, other = check_run('watch')
    require(other == hashes, 'same media')
    require([k for k, _ in itertools.groupby(s['layout'] for s in samples)] == [1, 2, 3, 0], 'live sequence')
    require(all((r['pos'] < 9000) == (r['layout'] == 1) for r in samples), 'timed transition')
    taps = [r for r in rows if r.get('contact')]
    require(len(taps) == samples[-1]['hits'] == 4, 'touch through captions')
    require(samples[-1]['sample'] == 'hidden' and states[-2]['pos'] > samples[-1]['pos'] + 1500 and
            frames[-1][2] > max(f[2] for f in frames if f[0] <= samples[-1]['pos']), 'continue after hiding')
    observer = read('observer.json')
    require(not observer['recalledTextSequence'] and observer['readabilityAndClipping'] == '清楚，在画面内，没看到残留'
            and observer['afterHiding'] == '仍在播放', 'observed scope')
    print('Pixel secure video 320 -> 854 -> 320 -> auto, subtitle timing, layout and touch passed')


if __name__ == '__main__':
    main()

"""Offline verification of Pixel Release format and selection observations."""
import hashlib
import json
from pathlib import Path

HERE = Path(__file__).resolve().parent


def read(name):
    return json.loads((HERE / name).read_bytes())


def require(condition, message):
    if not condition:
        raise ValueError(message)


def verify_trial(name, trial, gate):
    rows = trial['records']
    require(rows and rows[0]['case'] == name, name)
    require(all(a['ms'] <= b['ms'] for a, b in zip(rows, rows[1:])), name)
    require(rows[0]['volume'] == (0.25 if name.startswith('listen-') else 0), name)
    if not rows[-1]['passed']:
        return dict(passed=False, error=rows[-2])
    transport, filename = name.split('-', 1)
    output = filename == gate['output']['file']
    info, = [r for r in rows if 'session' in r]
    require(info['mode'] == 'hardware' and info['decoder'], name)
    initial, = [i for i, track in enumerate(info['tracks']) if track[2]]
    final = rows[-2]
    require(final['end'] >= (15500 if output else 3500), name)
    if transport == 'http':
        require(final['http'] and any(k in (200, 206) for k in final['http']), name)
    else:
        require(final['http'] is None, name)
    markers = [row for row in rows if 'marker' in row]
    require([r['marker'] for r in markers] == (gate['output']['markers'] if output else gate['markers']), name)
    for row in markers:
        ref = [0xff0000, 0x00ff00, 0x0000ff, 0xffffff][row['marker']]
        require(all(abs(((row['rgb'] >> s) & 255) - ((ref >> s) & 255)) <= gate['colorTolerance']
                    for s in (0, 8, 16)), name)
        require(row['waitMs'] <= gate['markerDeadlineMs'], name)
    switches = [r['track'] for r in rows if 'track' in r]
    if filename in gate['multi'] or output:
        require(len(info['tracks']) == 2, name)
        require(switches == [1-initial, initial] + ([1-initial] if output else []), name)
    if output:
        for i, row in enumerate(markers):
            require(1700 <= row['pos'] - gate['output']['segmentMs'] * i < 3600, name)
    else:
        require([r['seek'] for r in markers[1:-1]] == gate['seeksMs'], name)
        for row in markers[1:-1]:
            require(abs(row['pos'] - row['seek']) <= gate['maxPositionErrorMs'], name)
    return dict(passed=True, decoder=info['decoder'], markers=len(markers), switches=switches,
                finalMs=final['end'], underruns=final['underruns'])


def verify():
    builds = read('builds.json')
    for filename, digest in builds['evidence'].items():
        require(hashlib.sha256((HERE / filename).read_bytes()).hexdigest() == digest, filename)
    gate, media, runs = read('gate.json'), read('media.json'), read('observations.json')
    output = gate['output']['file']
    require(set(media) == set(gate['paused']) | {output}, 'fixture set')
    require({n: m['sha256'] for n, m in media.items()} == builds['inputs'], 'APK fixtures')
    cases = {t + '-' + n for t in gate['transports'] for n in gate['paused']}
    cases.add('http-' + output)
    require(set(runs) == cases | {'listen-' + output}, 'case set')
    for observation in ('visual', 'pitch'):
        runs[observation + '-' + output] = read(observation + '.json')
    observer = read('observer.json')
    require(observer['listen']['audible'] is True, 'audible output')
    colors = [['红', '绿', '蓝', '白'][m] for m in gate['output']['markers']]
    require(observer['visual']['report'].split() == observer['visual']['colors'] == colors, 'screen')
    tones = gate['output']['toneHz']
    require(len(set(tones)) == 2, 'two reference pitches')
    pitches = ['低' if hz == min(tones) else '高' for hz in tones]
    require(observer['pitch']['report'].split() == observer['pitch']['pitch'] == pitches, 'pitch')
    results = {}
    for name, trial in runs.items():
        filename = name.split('-', 1)[1]
        followup = name.startswith(('visual-', 'pitch-'))
        case = 'listen-' + output if followup else name
        result = verify_trial(case, trial, gate)
        require(result['passed'], name)
        rows = trial['records']
        info, = [r for r in rows if 'session' in r]
        streams = media[filename]['streams']
        require(result['decoder'] == 'c2.exynos.' + streams[0]['codec_name'] + '.decoder', name)
        codecs = {'aac': 'mp4a.40.2', 'opus': 'audio/opus', 'ac3': 'audio/ac3',
                  'vorbis': 'audio/vorbis', 'dts': 'dts'}
        tracks = [codecs[s['codec_name']] for s in streams[1:]]
        require([t[0] for t in info['tracks']] == tracks and info['tracks'][0][2], name)
        markers = [r for r in rows if 'marker' in r]
        current = 0
        for row in rows:
            if 'track' in row:
                current = row['track']
            if 'marker' in row or 'track' in row:
                require(row['codec'] == tracks[current], name)
        if filename == output:
            require([r['codec'] for r in markers] == [codecs[c] for c in gate['output']['tracks']], name)
            for i, hz in enumerate(gate['output']['toneHz']):
                observed = streams[1+i%2]['positiveZeroCrossings'][i]
                require(abs(observed - hz) <= 2, name)
        if followup:
            require(not trial['routes'], 'observer follow-up did not sample audio routes')
        elif filename == output:
            route = 'bt_a2dp(80)' if name.startswith('listen-') else 'speaker(2)'
            require(trial['routes'] and all(r['route'] == route for r in trial['routes']), name)
            require(all(any(r['latestMs'] == mark['ms'] for r in trial['routes'])
                        for mark in markers), name)
            result['systemMediaRoute'] = route
        else:
            expected = [0, 1, 0, 0, 0] if filename in gate['multi'] else [0]*5
            require([r['codec'] for r in markers] == [tracks[i] for i in expected], name)
        result['maxMarkerWaitMs'] = max(r['waitMs'] for r in markers)
        results[name] = result
    return results


if __name__ == '__main__':
    results = verify()
    require(results == read('results.json'), 'summary mismatch')
    print(len(results), 'trials verified, including separate observer reports for screen and pitch.')

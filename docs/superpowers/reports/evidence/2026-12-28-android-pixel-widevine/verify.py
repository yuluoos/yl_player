"""Verify public sample identity, parser/selector repros and redacted Pixel results."""
import hashlib
import json
from pathlib import Path

HERE = Path(__file__).resolve().parent


def read(name):
    return json.loads((HERE / name).read_bytes())


def require(ok, label):
    if not ok:
        raise ValueError(label)


def verify():
    builds = read('builds.json')
    for file, digest in builds['scripts'].items():
        require(hashlib.sha256((HERE / file).read_bytes()).hexdigest() == digest, file)
    runs = read('observations.json')
    expected = {
        'base-cenc': ('container.unsupported', False),
        'parser-cenc': ('drm.protection_insufficient', False),
        'trace-cenc': ('drm.protection_insufficient', False),
        'tunnel-cenc': ('drm.provisioning_required', True),
        'tunnel-cbcs': ('drm.provisioning_required', True),
    }
    results = {}
    for name, (code, video) in expected.items():
        run = runs[name]
        rows = run['records']
        label, profile = name.split('-')
        require(label in builds['apks'] and rows[0]['case'] == profile, name)
        require(rows[-1]['passed'] is False, name)
        error, = [r['command'] for r in rows if r.get('command')]
        require(error['code'] == code and error['scope'] == 'command', name)
        require(error['id'] and error['redacted'] and not error['retryable'], name)
        last = rows[-2]
        require(last['session'] is None and not last['protected'] and last['status'] == 'idle', name)
        requests = run['media']
        length = read('media.json')['/'+profile+'.mpd']['bytes']
        require(requests[0] == ['mpd', 200, 0, length-1], name)
        if video:
            init, first = requests[1:]
            require(init[:3] == ['mp4', 206, 0] and first[:3] == ['mp4', 206, init[3]+1], name)
        else:
            require(len(requests) == 1, name)
        results[name] = dict(code=code, videoRanges=len(requests)-1, playback=False)
    require(runs['trace-cenc']['trace'] == [
        'query video=true secure=true tunnel=false all=1 secureCount=1',
        'query video=true secure=true tunnel=true all=0 secureCount=0',
        'reject YlProtectedCodecSelector',
    ], 'selector trace')
    connect = runs['tunnel-connect']
    require(connect['records'][-2]['tls'] and connect['records'][-1]['passed']
            and not connect['media'], 'TLS')
    results['tunnel-connect'] = dict(tls=True)
    require(set(results) == set(runs), 'unaccounted trials')
    return results


if __name__ == '__main__':
    require(verify() == read('results.json'), 'summary')
    print('Verified all recorded attempts. Media requests and TLS alone do not prove playback.')

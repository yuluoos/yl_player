"""Offline checks for the Pixel provisioning and protected playback observations."""
import hashlib
import json
from pathlib import Path

HERE = Path(__file__).resolve().parent


def read(name):
    return json.loads((HERE / name).read_bytes())


def require(ok, name):
    if not ok:
        raise ValueError(name)


def check():
    builds = read('builds.json')
    for directory, refs in [(HERE, builds['scripts']),
                            (HERE.parent / '2026-12-28-android-pixel-widevine', builds['previous'])]:
        for name, digest in refs.items():
            require(hashlib.sha256((directory / name).read_bytes()).hexdigest() == digest, name)
    for apk, info in builds['apks'].items():
        require(info['pluginCandidate'] == builds['candidate' if apk == 'renewfix' else 'initial'], apk)
        require(info['testTransport'] == (apk in ('play', 'renewfix')), apk)
    tests = read('tests.json')['attempts']
    final = {**tests['provision'], **tests['endpoint']}
    require(len(final) == 6 and set(final.values()) == {'PASSED'}, 'JVM')
    runs = read('observations.json')
    for label, expected in [('init', 'NETWORK_FAILED'), ('viausb', 'PROVISIONED')]:
        row, = runs[label + '-provision']['records']
        require(row['provision'] == expected and row['passed'] == (label == 'viausb'), label)
    direct = runs['viausb-cenc']['records']
    require(direct[-3]['command']['code'] == 'drm.license_timeout' and
            direct[-3]['command']['redacted'] and direct[-2]['session'] is None and
            not direct[-2]['protected'] and not direct[-1]['passed'], 'direct')
    for case in ['cenc', 'cbcs', 'faults', 'expire']:
        rows = runs['play-' + case]['records']
        require(rows[0]['case'] == case and rows[-1]['passed'], case)
        play, = [r for r in rows if r.get('step') == 'playing']
        require(play['session'] and play['pos'] > 1000 and play['status'] == 'playing', case)
        for r in rows:
            if r.get('step') in ['playing', 'seek', 'retained']:
                require(r['session'] == play['session'] and r['mode'] == 'hardware' and
                        r['protected'] and r['decoder'].endswith('.secure') and not r['error'], case)
        stopped, = [r for r in rows if r.get('step') == 'stopped']
        require(not stopped['protected'] and stopped['session'] is None, case)
        if case in ['cenc', 'cbcs']:
            seek, = [r for r in rows if r.get('step') == 'seek']
            require(seek['pos'] >= 9000 and seek['status'] == 'playing', case)
            require([t['phase'] for t in rows[-2]['timings'] if t['outcome'] == 'returned'] ==
                    ['connect', 'responseHeaders', 'body', 'transport'], case)
    faults = runs['play-faults']['records']
    indices = [i for i, r in enumerate(faults) if 'fault' in r]
    require([faults[i]['fault'] for i in indices] == ['denied', 'timeout', 'cancel'], 'order')
    ids = set()
    for i, code in zip(indices, ['drm.license_denied', 'drm.license_timeout', 'load.cancelled']):
        r = faults[i]
        err = r['command']
        require(r['faultRequests'] == r['faultChallenges'] == 1 and not r['faultServerFailed']
                and r['faultUpstreamRequests'] == 0, code)
        require(err['code'] == code and err['scope'] == 'command' and err['redacted']
                and not err['retryable'] and err['id'] and err['id'] not in ids, code)
        ids.add(err['id'])
        if code == 'load.cancelled':
            require(not faults[i+1]['protected'] and faults[i+1]['session'] is None, code)
        else:
            require(faults[i+2]['step'] == 'retained' and faults[i+2]['pos'] > faults[i+1]['pos'], code)
    expired = runs['play-expire']['records']
    event, = [r for r in expired if 'event' in r]
    end, = [r for r in expired if r.get('step') == 'end']
    err = event['event']
    require(event['session'] == end['session'] and err == end['error'] and end['status'] == 'failed'
            and err['code'] == 'drm.license_expired' and err['scope'] == 'session'
            and err['id'] and err['id'] not in ids and err['redacted'] and not err['retryable']
            and 27000 <= event['ms'] <= 36000, 'expiry')
    new_tests = read('tests.json')['renewal']['results']
    require(len(new_tests) == 3 and set(new_tests.values()) == {'PASSED'}, 'renewal JVM')
    before = runs['play-renew']['records']
    stalls = [r['pos'] for r in before if r.get('status') == 'buffering']
    require(not before[-1]['passed'] and len(stalls) >= 10 and set(stalls) == {4158}
            and before[-2]['truncated'], 'renewal regression')
    rows = runs['renewfix-renew']['records']
    times = [r['timing'] for r in rows if 'timing' in r and r['timing']['phase'] == 'transport']
    samples = [r for r in rows if r.get('step') == 'observe']
    require(rows[-1]['passed'] and not rows[-2]['incomplete'] and not rows[-2]['omitted'], 'trace')
    require(len(samples) == 44 and samples[-1]['pos'] >= 40000 and
            all(s['protected'] and s['mode'] == 'hardware' and s['status'] == 'playing'
                and s['decoder'].endswith('.secure') and not s['error'] for s in samples)
            and all(b['pos'] > a['pos'] for a, b in zip(samples, samples[1:])), 'progress')
    require(len(times) == 10 and all(t['outcome'] == 'returned' for t in times)
            and times[-1]['startedUs'] > 20000000, 'license refresh')
    stopped, = [r for r in rows if r.get('step') == 'stopped']
    require(not stopped['protected'] and stopped['session'] is None, 'release')
    print('Provisioning, protected playback, faults, expiry and renewal verified.')


if __name__ == '__main__':
    check()

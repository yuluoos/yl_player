"""Offline assertions for the renewal fault, lifecycle and multi-Period observations."""
import hashlib
import json
from pathlib import Path

HERE = Path(__file__).resolve().parent


def read(name):
    return json.loads((HERE / name).read_bytes())


def require(condition, label):
    if not condition:
        raise ValueError(label)


def one(rows, step):
    result, = [r for r in rows if r.get('step') == step]
    return result


def correlated(run, code):
    rows = run['records']
    event, = [r for r in rows if 'event' in r]
    err = event['event']
    end = one(rows, 'end')
    require(err['id'] and err['code'] == code and err['scope'] == 'session' and
            err['redacted'] and not err['retryable'] and end['status'] == 'failed'
            and event['session'] == end['session'] == one(rows, 'playing')['session']
            and end['error'] == err and [err['id'], code] in run['diagnostics'], code)


def check():
    builds = read('builds.json')
    for name, digest in builds['evidence'].items():
        require(hashlib.sha256((HERE / name).read_bytes()).hexdigest() == digest, name)
    for name, digest in builds['sources'].items():
        folder = '2026-12-28-android-pixel-widevine' if name == 'media.py' else '2026-12-29-android-pixel-provision'
        require(hashlib.sha256((HERE.parent / folder / name).read_bytes()).hexdigest() == digest, name)
    tests = read('tests.json')
    require(tests['before']['failed'] == 2 and tests['after']['passed'], 'Dart')
    require(len(tests['kotlin']) == 2 and set(tests['kotlin'].values()) == {'PASSED'}, 'JVM')
    runs = read('observations.json')
    for label, run in runs.items():
        rows = run['records']
        if label in ('connect-stall', 'fixed-shaka'):
            require(run['findings']['uri'] == run['system']['flutterDoc'] and not run['system']['otherUrl']
                    and not run['findings']['credential'] and not run['findings']['payload'], label + ' log')
            failure, = [r['command'] for r in rows if r.get('command')]
            code = 'drm.license_denied' if label == 'fixed-shaka' else 'drm.license_timeout'
            failed = one(rows, 'failed')
            require(failure['scope'] == 'command' and failure['code'] == code
                    and not failure['retryable'] and failure['redacted']
                    and [failure['id'], code] in run['diagnostics'] and failed['session'] is None
                    and failed['status'] == 'idle' and not failed['protected'], label)
            if label == 'fixed-shaka':
                require(run['upstream'] == 1 and [r['httpStatus'] for r in rows if 'httpStatus' in r] == [401]
                        and not rows[-2]['incomplete'], 'provider')
            continue
        play = one(rows, 'playing')
        require(play['protected'] and play['decoder'].endswith('.secure') and play['mode'] == 'hardware', label)
        require(not run['findings']['credential'] and not run['findings']['payload']
                and run['findings']['uri'] == run['system']['flutterDoc']
                and not run['system']['otherUrl'], label + ' log')
    home = runs['baseline-home']
    events = [i[1] for i in home['system']['lifecycle']]
    require(events == ['start', 'resume', 'paused', 'stop', 'restart', 'start', 'resume'], 'activity')
    require(home['background'][0]['sameProcess'] and home['background'][0]['resumed'], 'resume')
    rows = home['records']
    paused = [r['pos'] for r in rows if r.get('status') == 'paused']
    end = one(rows, 'end')
    require(len(paused) >= 2 and len(set(paused)) == 1 and end['pos'] > 40000 and
            end['protected'] and end['session'] == one(rows, 'playing')['session'] and
            end['status'] == 'playing' and not one(rows, 'stopped')['protected'], 'background')
    for label in ('baseline-stall', 'fixed-stall'):
        run = runs[label]
        rows = run['records']
        # The embedded normal-renewal test expects 40s success. Here an intentional
        # outage must end playback and produce exactly one non-retryable event.
        require(run['upstream'] == run['blocked'] == 1 and not rows[-1]['passed'], label)
        correlated(run, 'drm.license_timeout')
        require(rows[-2]['incomplete'] == (label == 'baseline-stall'), label + ' pending')
        phases = [r['timing']['phase'] for r in rows if r.get('timing', {}).get('outcome') == 'failed']
        require(sorted(phases) == (['transport'] if label == 'baseline-stall' else ['connect', 'transport']), label)
    base = runs['baseline-cross']
    require(base['system']['licenseParse'] > 0, 'MediaDrm error')
    correlated(base, 'drm.session_failed')
    for label in ('baseline-cross', 'fixed-cross'):
        run = runs[label]
        require(run['manifest'] == base['manifest'] and 'bytes=0-1902' in run['later']
                and 'bytes=1903-395669' in run['later'] and
                one(run['records'], 'end')['pos'] > 12000, label)
    corrected = runs['fixed-cross']
    require(corrected['system']['licenseParse'] > 0, 'system parse error')
    correlated(corrected, 'drm.license_response_invalid')
    late = runs['fixed-late']
    require(late['manifest'] != base['manifest'] and 'bytes=1903-395669' in late['later']
            and late['records'][-1]['passed'] and one(late['records'], 'end')['pos'] > 40000, '24s')
    stop = runs['fixed-stop']
    rows = stop['records']
    require(stop['upstream'] == 9 and stop['blocked'] == 1 and rows[-1]['passed']
            and not rows[-2]['incomplete'] and not one(rows, 'stopped')['protected']
            and one(rows, 'stopped')['session'] is None and not any('event' in r for r in rows), 'cancel')
    require(sorted(r['timing']['phase'] for r in rows if r.get('timing', {}).get('outcome') == 'failed')
            == ['connect', 'transport'], 'cancel pending')
    again = runs['followup-cross']
    require(again['manifest'] == base['manifest'] and again['system']['licenseParse'] > 0, 'repro')
    correlated(again, 'drm.license_response_invalid')
    isolated = runs['isolated-cross']
    rows = isolated['records']
    require(isolated['manifest'] == base['manifest'] and 'bytes=0-1902' in isolated['later']
            and 'bytes=1903-395669' in isolated['later'] and isolated['system']['licenseParse'] == 0,
            'same input')
    require(rows[-1]['passed'] and not rows[-2]['incomplete'] and one(rows, 'end')['pos'] > 40000
            and not one(rows, 'stopped')['protected'] and one(rows, 'stopped')['session'] is None
            and not any('event' in r for r in rows), 'isolated periods')
    transports = [r['timing'] for r in rows if r.get('timing', {}).get('phase') == 'transport']
    require(len(transports) == 10 and all(t['outcome'] == 'returned' for t in transports), 'transport')
    require([r['pos'] for r in rows if r.get('status') == 'buffering'] == [12076], 'switch wait')
    require(tests['overlap'] and builds['newApk'] != builds['isolatedApk'], 'period test')
    print('Verified renewal failures, Shaka denial, lifecycle and isolated periods including the switch wait.')


if __name__ == '__main__':
    check()

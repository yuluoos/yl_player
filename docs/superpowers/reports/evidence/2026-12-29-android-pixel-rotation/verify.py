"""Verify only the archived Widevine log probes and negative tests, offline."""
from pathlib import Path
import hashlib
import json
import uuid

HERE = Path(__file__).resolve().parent


def read(name):
    return json.loads((HERE / name).read_bytes())


def require(value, reason):
    if not value:
        raise ValueError(reason)


def one(rows, field):
    result, = [r[field] for r in rows if field in r]
    return result


def check_run(label, code):
    run = read(label + '.json')
    rows, logs, media = run['records'], run['logs'], run['media']
    require(rows[-1]['passed'] and not rows[-2]['incomplete'] and rows[-2]['omitted'] == 0, 'probe completion')
    require(media['marked'] > 0 and media['query'] == 1, 'media sentinels')
    require(logs['start'] and logs['end'] and logs['diagnosticLines'] == 1, 'log coverage')
    require(logs['player']['lines'] > 0 and logs['player']['stack'] == 0, 'player logs')
    require(logs['all']['stack'] == logs['exo']['stack'], 'stack origin')
    for field in ('markers', 'credentials', 'origin', 'buffer', 'wire'):
        require(logs['all'][field] == 0, field)
    states = {r['step']: r for r in rows if 'step' in r}
    stop = states['stopped']
    require(stop['session'] is None and not stop['protected'] and stop['status'] == 'idle', 'cleanup')
    if label == 'rotation':
        require(media['distinctVerifiedKids'] == 2 and media['second'] >= 2, 'changed KID')
        require(run['upstream'] == run['blocked'] == 1 and one(rows, 'events') == 1, 'single fault')
        transport = [r['timing'] for r in rows if r.get('timing', {}).get('phase') == 'transport']
        require([t['outcome'] for t in transport] == ['returned', 'failed'], 'delivery order')
        require(transport[1]['endedUs'] - transport[1]['startedUs'] >= 9900000, 'deadline')
        playing, end = states['playing'], states['end']
        event, = [r for r in rows if 'event' in r]
        require(playing['protected'] and playing['mode'] == 'hardware' and
                playing['decoder'].endswith('.secure') and playing['pos'] > 1000, 'initial playback')
        require(playing['session'] == event['session'] == end['session'] and end['status'] == 'failed'
                and 11900 <= end['pos'] < 12500, 'period boundary')
        error = event['event']
        require(error == end['error'] and error['scope'] == 'session', 'event correlation')
    else:
        error = one(rows, 'command')
        require(error['scope'] == 'command' and one(rows, 'events') == 0 and
                states['failed']['session'] is None and not states['failed']['protected'], 'admission')
        require(run['upstream'] == run['blocked'] == 0, 'local only')
        if label == 'dual':
            require(media['distinctWidevineDescriptions'] and media['sampleGroups'] == 5 and
                    not any('timing' in row for row in rows), 'dual PSSH rejection')
        else:
            require(run['markedLicense'] and run['denials'] == 1, 'license sentinel')
            if label == 'checked':
                require(error['fixedText'], 'exact public message')
    # The first regex also matched the ordinary word "authorization" in the
    # fixed public message. Keep that failed observation and check the new run.
    require(error['redacted'] == (label != 'canary'), 'public redaction')
    require(error['code'] == code and not error['retryable'] and
            run['diagnostics'] == [[str(uuid.UUID(error['id'])), code]], 'diagnostic correlation')
    print(label, code, logs['all']['lines'], 'lines,', logs['exo']['stack'], 'Media3 stack matches')
    return error['id']


def verify():
    build = read('builds.json')
    for folder, entries in ((HERE, build['evidence']), (HERE.parent, build['inputs'])):
        for name, digest in entries.items():
            require(hashlib.sha256((folder / name).read_bytes()).hexdigest() == digest, name)
    require(build['unit'] == {'before': ['FAILED'] * 2, 'after': ['PASSED'] * 2}, 'unit evidence')
    apks = build['apks']
    require(apks['rotation.apk']['binary']['classes.dex'] ==
            apks['rotationcheck.apk']['binary']['classes.dex'], 'same native build')
    ids = {check_run('rotation', 'drm.license_timeout'), check_run('dual', 'drm.unsupported'),
           check_run('canary', 'drm.license_denied'), check_run('checked', 'drm.license_denied')}
    require(len(ids) == 4, 'distinct failure IDs')


if __name__ == '__main__':
    verify()

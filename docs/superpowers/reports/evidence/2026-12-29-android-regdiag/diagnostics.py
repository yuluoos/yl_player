"""Cross-check only sanitized observations. This verifier never contacts a device or network."""
from pathlib import Path
import importlib.util
import json
import re
import uuid

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[4]
PREVIOUS = HERE.parent / '2026-12-29-android-err07-unified'
HISTORY = {
    'consumer': '2026-12-02-android-mitv-distribution-err11-err01/results.json',
    'dns': '2026-12-02-android-mitv-err02-dns-fix/results.json',
    'resolver': '2026-12-02-release-source-review/android-errors.json',
    'rtmp': '2026-12-02-android-mitv-distribution-dns-rtmp/rtmp.json',
    'budget': '2026-12-22-android-memory-decoder/results.json',
    'dolby': '2026-12-03-android-cph2065/dolby-release.json',
    'subtitles': '2026-12-02-android-mitv-remaining-sweep/subtitle-window.json',
    'session': '2026-12-02-android-mitv-err12-final/results.json',
    'safe': '2026-12-24-android-six-groups/results.json',
    'mapper': '2026-12-20-retry-diagnostics/checks.json',
}


def require(ok, label):
    if not ok:
        raise ValueError(label)


def history():
    old = {k: json.loads((HERE.parent / name).read_bytes()) for k, name in HISTORY.items()}
    mapper = ROOT / 'packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlFailureMapper.kt'
    kinds = dict(re.findall(r'^    ([A-Z_]+)\(AndroidFailureCategory\.\w+, "([a-z0-9._]+)"', mapper.read_text(), re.M))
    require(kinds == old['mapper']['androidKindsChecked'] and len(kinds) == 46, 'native codes')
    user = old['consumer']
    require(user['multiSource']['outcome'] == user['subscription']['outcome'] == 'passed', 'ERR-01/11')
    require(user['diagnosticRedaction']['requirement'] == 'REG-DIAG', 'consumer log review')
    for key in ('direct1', 'direct2'):
        case = old['dns']['cases'][key]
        require(not case['leaks'] and case['proxyDnsIds'][0] in case['message'], 'ERR-02')
    for run in old['resolver']['coldStarts']:
        require({'script.timeout', 'script.host_api_unsupported', 'script.invalid_result',
                 'script.http_forbidden'} <= {c['code'] for c in run['cases']}, 'ERR-03/04/05')
    details = old['safe']['scenarios']['suite/diagnostics']['details']
    denied = [d for d in details if d['stage'] == 'rejection']
    require({d['code'] for d in denied} == {'network.http_forbidden', 'policy.unsupported',
            'decoder.unavailable', 'container.unsupported'}, 'non-DRM code set')
    require(all(d['diagnosticUnique'] and d['redacted'] and not d['retryable'] and
                d['scope'] == 'command' and d['retained'] for d in denied), 'command isolation')
    rt = old['rtmp']
    require(rt['outcome'] == 'passed' and rt['handshake']['diagnostics'][0]['reference']
            in rt['handshake']['message'] and 'network.rtmp_disconnected' in str(rt), 'ERR-06')
    spec = importlib.util.spec_from_file_location('license_errors', PREVIOUS / 'errors.py')
    errors = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(errors)
    errors.verify()
    for run in old['budget']['flutterRelease']['runs']:
        require(run['code'] == 'resource.exhausted' and run['scope'] == 'session'
                and not run['retryable'] and run['recoveredMs'] > 0, 'ERR-08')
    require(any(i and code == 'decoder.dolby_vision_unsupported'
                for i, code in old['dolby']['sameProcessDiagnostics']), 'ERR-09')
    for key in ('fixed-first', 'fixed-repeat'):
        case = old['subtitles']['cases'][key]
        require(not case['logsExposeFixturePath'] and case['subtitleDiagnostics']
                and all(code == 'subtitle.malformed' and retry == 'false' and i
                        for code, retry, i in case['subtitleDiagnostics']), 'ERR-10')
    session = old['session']
    require(session['outcome'] == 'passed' and len(session['unknown']['runs']) == 2
            and session['cases']['replace']['ref'] in session['cases']['replace']['log'], 'ERR-12')


def verify():
    history()
    seen = set()
    total = 0
    for name in ('local', 'budget', 'before-invalid', 'invalid'):
        data = json.loads((HERE / (name + '.json')).read_bytes())
        rows, logs, peer = data['records'], data['logs'], data['media']
        pairs = data['diagnostics']
        require(rows[-1]['passed'] and logs['start'] and logs['end'], name)
        require(logs['playback'] >= 1 and logs['bridge'] >= logs['playback']
                and logs['unknown'] == logs['exo']['lines'] == 0, 'fixed Media3 markers')
        require(len(pairs) == logs['diagnosticLines'] and peer['marked'] > 0, 'request and log controls')
        for key in ('all', 'player', 'exo'):
            require(all(logs[key][field] == 0 for field in
                        ('markers','credentials','origin','buffer','wire','exception','stack')), 'leak')
        total += logs['all']['lines']
        for ident, code in pairs:
            require(str(uuid.UUID(ident)) == ident and ident not in seen, 'diagnostic identity')
            seen.add(ident)

        def check(failure, code, scope, retryable, category):
            require(failure == dict(code=code, scope=scope, retryable=retryable, category=category,
                                    id=failure['id'], redacted=True), name)
            require(pairs.count([failure['id'], code]) == 1, 'native correlation')

        if name == 'budget':
            retry, = [row for row in rows if 'retry' in row]
            event, = [row for row in rows if 'event' in row]
            state, = [row for row in rows if row.get('step') == 'terminal']
            frame, = [row for row in rows if 'frame' in row]
            require(frame['frame'] == state['session'] == event['session'] == retry['session']
                    and frame['ms'] < retry['ms'] < event['ms'] <= state['ms'], 'session order')
            require(state['status'] == 'failed' and state['error'] == event['event']
                    and retry['retry']['id'] != event['event']['id'], 'state and event')
            for item in (retry['retry'], event['event']):
                check(item, 'network.http_status.504', 'session', True, 'network')
            first, last = peer['errors']
            require(data['status'] == 504 and retry['index'] == 1 and retry['delay'] == 350
                    and last-first >= 350 and peer['segments'] == peer['query'] == 1
                    and peer['marked'] == 4 and len(pairs) == 4, 'one retry budget')
        else:
            failure, = [row['command'] for row in rows if 'command' in row]
            state, = [row for row in rows if row.get('step') == 'failed']
            require(state['session'] is None and state['error'] is None and state['status']=='idle'
                    and not any('event' in r or 'retry' in r for r in rows), 'command scope')
            if name == 'local':
                check(failure, 'drm.license_failed', 'command', False, 'network')
                require(data['status'] == 502 and data['markedLicense'] and data['posts']==1, 'POST')
            elif name == 'invalid':
                check(failure, 'source.invalid', 'command', False, 'source')
                require(peer['query'] == peer['marked'] == 1 and peer['segments']==0, 'manifest once')
            else:
                check(failure, 'decoder.unsupported', 'command', False, 'decoder')
                require(peer['query'] == 2, 'pre-fix duplicate fetch')
    print('Reviewed ERR-01..12, 46 native codes,', total, 'process log lines,', len(seen), 'distinct diagnostics')


if __name__ == '__main__':
    verify()

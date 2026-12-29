"""Validate archived ERR-07 outcomes without network, a handset or stored license data."""
from pathlib import Path
import json
import uuid

HERE = Path(__file__).resolve().parent
PROVISION = HERE.parent / '2026-12-29-android-pixel-provision'
RENEW = HERE.parent / '2026-12-29-android-pixel-renewal-faults'
ROTATE = HERE.parent / '2026-12-29-android-pixel-rotation'


def require(value, field):
    if not value:
        raise ValueError(field)


def one(rows, field, value):
    row, = [item for item in rows if item.get(field) == value]
    return row


def verify():
    seen = set()

    def error(item, kind, scope):
        code = 'drm.license_' + kind
        category = 'platform' if kind == 'expired' else 'network'
        require(item['code'] == code and item['category'] == category and item['scope'] == scope, code)
        require(item['redacted'] and not item['retryable'], 'public error')
        key = uuid.UUID(item['id'])
        require(key not in seen, 'duplicate diagnostic')
        seen.add(key)

    def command(run, kind):
        rows = run['records']
        item, = [row['command'] for row in rows if 'command' in row]
        error(item, kind, 'command')
        require(run['diagnostics'] == [[item['id'], item['code']]], 'native command diagnostic')
        for step in (('failed', 'stopped') if kind == 'failed' else ('failed',)):
            state = one(rows, 'step', step)
            require(state['status'] == 'idle' and state['session'] is None and
                    not state['protected'] and state['error'] is None, 'candidate isolation')
        require(not any('event' in row for row in rows), 'unexpected event')

    def session(run, kind):
        rows = run['records']
        event, = [r for r in rows if 'event' in r]
        item = event['event']
        error(item, kind, 'session')
        end = one(rows, 'step', 'end')
        playing = one(rows, 'step', 'playing')
        require(playing['protected'] and playing['decoder'].endswith('.secure'), 'secure playback')
        require(playing['session'] == event['session'] == end['session'] and
                end['error'] == item and end['status'] == 'failed', 'event and state')
        if kind == 'expired':
            require(27000 <= event['ms'] <= 36000, '30 second policy')
        else:
            require([item['id'], item['code']] in run['diagnostics'], 'native timeout diagnostic')
            require(run['upstream'] == run['blocked'] == 1, 'one blocked exchange')
        return end

    early = json.loads((PROVISION / 'observations.json').read_bytes())
    later = json.loads((RENEW / 'observations.json').read_bytes())
    command(later['fixed-shaka'], 'denied')
    require(later['fixed-shaka']['upstream'] == 1 and
            [r['httpStatus'] for r in later['fixed-shaka']['records'] if 'httpStatus' in r] == [401], '401')
    session(early['play-expire'], 'expired')
    session(later['fixed-stall'], 'timeout')
    rotating = json.loads((ROTATE / 'rotation.json').read_bytes())
    boundary = session(rotating, 'timeout')
    require(rotating['media']['distinctVerifiedKids'] == 2 and
            11900 <= boundary['pos'] < 12500, 'changed key')
    faults = early['play-faults']['records']
    for kind in ('denied', 'timeout'):
        record = one(faults, 'fault', kind)
        error(record['command'], kind, 'command')
        require(record['faultChallenges'] == record['faultRequests'] == 1 and not
                record['faultServerFailed'] and not record['faultUpstreamRequests'], 'single challenge')
        n = faults.index(record)
        current, continued = faults[n+1:n+3]
        require(current['protected'] and current['session'] == continued['session'] and
                current['pos'] < continued['pos'], 'incumbent playback')
    for status in (410, 503):
        run = json.loads((HERE / ('http%d.json' % status)).read_bytes())
        require(run['status'] == status and run['markedLicense'] and run['posts'] == 1, 'HTTP negative')
        command(run, 'failed')
        rows = run['records']
        require(rows[-1]['passed'] and not rows[-2]['incomplete'] and rows[-2]['omitted'] == 0, 'cleanup')
        require([r['timing']['outcome'] for r in rows if r.get('timing', {}).get('phase') == 'transport']
                == ['failed'], 'one failed exchange')
        logs = run['logs']
        require(logs['start'] and logs['end'] and logs['diagnosticLines'] == 1 and
                logs['all']['lines'] > 0 and logs['player']['stack'] == 0 and
                logs['all']['stack'] == logs['exo']['stack'], 'stack attribution')
        require(all(logs['all'][k] == 0 for k in ('markers', 'credentials', 'origin', 'buffer', 'wire')), 'canaries')
    print('ERR-07 verified', len(seen), 'distinct diagnostics')


if __name__ == '__main__':
    verify()

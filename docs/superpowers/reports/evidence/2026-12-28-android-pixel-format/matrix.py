"""Compare the retained Android format receipts with the current REQ-10 catalog."""
import hashlib
import json
from pathlib import Path

HERE = Path(__file__).resolve().parent
CATALOG = HERE.parents[4] / 'tool/media_matrix/cases.json'


def require(value, label):
    if not value:
        raise ValueError(label)


def load(name):
    return json.loads((HERE.parent / name).read_bytes())


def compare():
    data = CATALOG.read_bytes()
    catalog = json.loads(data)['cases']
    tv = load('2026-11-22-android-mitv-format-recovery/matrix-after-rechecks.json')
    phone = load('2026-12-24-android-six-groups/results.json')
    require(hashlib.sha256(data).hexdigest() == phone['fixtures']['cases.json'], 'catalog')
    require(tv['formatScopeAcceptance'] and not tv['missing'] and not tv['errors'], 'TV matrix')
    expected = {(c['id'], t): c for c in catalog for t in ('file', 'http')}
    selected = {(r['caseId'], r['transport']): r for r in tv['rows']}
    require(len(selected) == len(tv['rows']) == 44 and selected.keys() == expected.keys(), 'rows')
    supported = set()
    for key, case in expected.items():
        row = selected[key]
        require(row['identityBound'] and row['mediaHash'] == case['sha256'], key)
        require(phone['fixtures'][case['file']] == case['sha256'], key)
        if case['integrity'] == 'truncated':
            require(not row['accepted'] and 'container.unsupported' in row['failure'], key)
        elif case['supportRequirement'] == 'diagnostic':
            require(not row['accepted'] and 'decoder.unsupported' in row['failure'], key)
        else:
            require(row['accepted'] and row['collectorPassed'] and row['extractionValid'], key)
            supported.add(key[1] + '-' + key[0])
    verdicts = phone['formatVerdicts']
    require(len(supported) == 40 and supported == verdicts.keys(), 'phone paths')
    require(all(v['passed'] for v in verdicts.values()), 'phone matrix')

    batches = load('2026-12-25-android-mitv-format/results.json')['batches']
    initial = batches['stable']
    repeat = batches['repeat']
    require(initial['build'] == repeat['build'], 'same TV build')
    paused = initial['scenarios']
    require(len(paused) == 20, 'paused seek matrix')
    for name, result in paused.items():
        if not result['passed']:
            require(repeat['scenarios'][name.replace('stable/', 'repeat/')]['passed'], name)
    run = load('2026-12-22-android-route-soak/results.json')['rtmp']['runs']['verified']
    require(run['passed'] and run['maxLoggedUnderruns'] == 0, 'route soak')
    require([p['output'] for p in run['phases']] ==
            ['a2dp', 'speaker', 'a2dp', 'speaker', 'a2dp'], 'audio routes')
    print('TV and OPPO 40/40 each, 4 TV negatives, 20 TV paused seeks, 2 route round trips')


if __name__ == '__main__':
    compare()

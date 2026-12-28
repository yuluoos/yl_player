"""Check one video body per media interval while retaining the OPPO ABR gate."""
import gzip
import hashlib
import json
from pathlib import Path
import re
import sys

HERE = Path(__file__).resolve().parent
PRIOR = HERE.with_name('2026-12-28-android-oppo-abr-oscillation')
FIXTURE = HERE.with_name('2026-12-26-android-mitv-abr-oscillation')
NET = HERE.parents[4] / 'tool/playback_network'
sys.path.insert(0, str(NET))
from android_abr_oscillation import measure
from network_profile import load_profiles


def sha(p):
    return hashlib.sha256(p.read_bytes()).hexdigest()


def evaluate(case, gate, profile, media, events, requests):
    assert case in ('hls-rebounds', 'hls-dips')
    result = measure(case, gate, profile, media, events, requests)
    bodies = {}
    for request in sorted(requests, key=lambda r: r['startMs']):
        m = re.fullmatch(r'network-period-(\d+)/chunk-([01])-(\d+)\.m4s', request['asset'])
        if not m or not request['bodyBytesWritten']:
            continue
        period, tier, index = map(int, m.groups())
        assert 0 <= period < 10 and 1 <= index <= 4
        second = 4 * period + index - 1
        bodies.setdefault(second, []).append([tier, request['bodyBytesWritten']])
    assert set(bodies) == set(range(40))
    repeated = {str(k): v for k, v in bodies.items() if len(v) > 1}
    result.update(videoBodies=sum(map(len, bodies.values())), repeatedSeconds=repeated,
                  videoBytes=sum(size for group in bodies.values() for _, size in group),
                  overlapPassed=result['passed'] and not repeated)
    return result


def replay():
    if not __debug__:
        raise RuntimeError('Assertions are required')
    gate = json.loads((PRIOR / 'gate.json').read_text())
    assert sha(PRIOR / 'gate.json') == 'a30c0bf8bc504d33b5fa951020acf599753013e9da1f272c1f5640b50da346ea'
    for name in ('oscillation.dart.template', 'media.sha256'):
        assert sha(FIXTURE / name) == gate[name]
    media = {name: h for h, name in (line.split('  ./') for line in (FIXTURE / 'media.sha256').read_text().splitlines())}
    profiles = load_profiles(NET / 'android_abr_oscillation.json')
    capture = json.loads((HERE / 'capture.json').read_text())
    before = json.loads((PRIOR / 'capture.json').read_text())
    assert sha(PRIOR / 'capture.json') == capture['previousCaptureSha256']
    assert sha(NET / 'android_abr_oscillation.py') == before['sourceSha256']['tool/playback_network/android_abr_oscillation.py']
    runs, selected = {}, {}
    cases = ['hls-rebounds', 'hls-dips']
    for folder, info in ((PRIOR, before), (HERE, capture)):
        path = folder / 'observations.jsonl.gz'
        assert sha(path) == info['observationsSha256']
        with gzip.open(path, 'rt') as stream:
            rows = [json.loads(line) for line in stream]
        if folder == PRIOR:
            rows = [r for r in rows if r['build'] == 'oscbase' and r['case'] in cases]
        for tag, package in info['packages'].items():
            if folder == PRIOR and tag != 'oscbase':
                continue
            assert tag not in runs
            receipt = package['receipt']
            assert receipt['absentBefore'] and receipt['absentAfter'] and receipt['sha'] == package['apk']
            assert (receipt['model'], receipt['api'], receipt['firmware']) == ('CPH2065', '31', 'CPH2065_11_F.69')
            assert package['libraries'] == before['packages']['oscbase']['libraries']
            pending = [case for case in cases if case not in selected]
            assert pending
            if folder == HERE:
                assert list(receipt['cases']) == pending
            runs[tag] = {}
            for case in pending:
                row = rows.pop(0)
                assert (row['build'], row['case']) == (tag, case)
                assert row['cleanup']['clean'] and receipt[row['cleanup']['label']] == row['events'][-1]['passed']
                assert all(r['timelineMode'] == 'first-get' for r in row['requests'])
                profile = profiles['abr-brief-' + case.split('-')[1] + '-v1']
                result = evaluate(case, gate, profile, media, row['events'], row['requests'])
                if folder == PRIOR:
                    assert result['passed'] and not result['overlapPassed']
                else:
                    assert receipt['cases'][case] == result
                runs[tag][case] = result
                if result['overlapPassed']:
                    selected[case] = tag
        assert not rows
    return dict(captureSha256=sha(HERE / 'capture.json'), runs=runs, selected=selected,
                pending=[case for case in cases if case not in selected])


if __name__ == '__main__':
    actual = replay()
    if actual != json.loads((HERE / 'results.json').read_text()):
        raise SystemExit('HLS overlap results differ')
    print('Verified', actual['selected'], 'pending', actual['pending'])

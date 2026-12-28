"""Compare OPPO HLS recovery against the two recorded slow, overlap-free runs."""
import gzip
import importlib.util
import json
from pathlib import Path

HERE = Path(__file__).resolve().parent
PRIOR = HERE.with_name('2026-12-28-android-oppo-hls-overlap')
spec = importlib.util.spec_from_file_location('overlap', PRIOR / 'verify.py')
overlap = importlib.util.module_from_spec(spec)
spec.loader.exec_module(overlap)
sha = overlap.sha

# Earlier aligned restart, with half a second for the public sampling interval.
TARGET_MS = {'hls-rebounds': 32000, 'hls-dips': 24000}


def evaluate(case, gate, profile, media, events, requests):
    result = overlap.evaluate(case, gate, profile, media, events, requests)
    target = TARGET_MS[case]
    high = next((e['positionMs'] for e in events if e.get('status') == 'playing'
                 and e.get('positionMs', 0) >= 10000 and e.get('width') == 640
                 and e['selected'] == [640] and e['picture'] is not None), None)
    decision = result['notificationPositionMs']
    first = next((s for s in range(10, 40) if any(
        req['asset'] == f'network-period-{s // 4}/chunk-1-{s % 4 + 1:05d}.m4s'
        and req['outcome'] == 'complete' and req['bodyBytesWritten'] for req in requests)), None)
    result.update(firstHighSegmentMs=first * 1000 if first is not None else None, highPictureMs=high,
                  recoveryPassed=result['overlapPassed'] and first is not None and first * 1000 <= target
                  and decision[-1][0] <= target + 500 and high is not None and high <= target + 500)
    return result


def replay():
    if not __debug__:
        raise RuntimeError('Assertions are required')
    gate = json.loads((overlap.PRIOR / 'gate.json').read_text())
    assert sha(overlap.PRIOR / 'gate.json') == 'a30c0bf8bc504d33b5fa951020acf599753013e9da1f272c1f5640b50da346ea'
    for name in ('oscillation.dart.template', 'media.sha256'):
        assert sha(overlap.FIXTURE / name) == gate[name]
    media = {name: h for h, name in (line.split('  ./') for line in (overlap.FIXTURE / 'media.sha256').read_text().splitlines())}
    profiles = overlap.load_profiles(overlap.NET / 'android_abr_oscillation.json')
    capture = json.loads((HERE / 'capture.json').read_text())
    before = json.loads((PRIOR / 'capture.json').read_text())
    assert sha(PRIOR / 'capture.json') == capture['previousCaptureSha256']
    assert sha(overlap.NET / 'android_abr_oscillation.py') == before['sourceSha256']['tool/playback_network/android_abr_oscillation.py']
    packages = capture['packages']
    for original, retry in (('hlslead', 'hlsquiet'), ('hlsbridge', 'hlsverify')):
        assert packages[original]['apk'] == packages[retry]['apk']
        assert packages[original]['code'] == packages[retry]['code']
    for file, digest in packages['hlsverify']['code'].items():
        assert [h for p, h in capture['sourceSha256'].items() if p.endswith('/' + file)] == [digest]
    runs, selected = {}, {}
    cases = ['hls-rebounds', 'hls-dips']
    for folder, info in ((PRIOR, before), (HERE, capture)):
        path = folder / 'observations.jsonl.gz'
        assert sha(path) == info['observationsSha256']
        with gzip.open(path, 'rt') as stream:
            rows = [json.loads(line) for line in stream]
        if folder == PRIOR:
            rows = [r for r in rows if r['build'] == 'hlscut' and r['case'] in cases]
        for tag, package in info['packages'].items():
            if folder == PRIOR and tag != 'hlscut':
                continue
            assert tag not in runs
            receipt = package['receipt']
            assert receipt['absentBefore'] and receipt['absentAfter'] and receipt['sha'] == package['apk']
            assert (receipt['model'], receipt['api'], receipt['firmware']) == ('CPH2065', '31', 'CPH2065_11_F.69')
            assert package['libraries'] == before['packages']['hlscut']['libraries']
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
                    assert result['overlapPassed'] and not result['recoveryPassed']
                else:
                    assert receipt['cases'][case] == result
                runs[tag][case] = result
                if result['recoveryPassed']:
                    selected[case] = tag
        assert not rows
    return dict(captureSha256=sha(HERE / 'capture.json'), runs=runs, selected=selected,
                pending=[case for case in cases if case not in selected])


if __name__ == '__main__':
    actual = replay()
    if actual != json.loads((HERE / 'results.json').read_text()):
        raise SystemExit('HLS recovery results differ')
    print('Verified', actual['selected'], 'pending', actual['pending'])

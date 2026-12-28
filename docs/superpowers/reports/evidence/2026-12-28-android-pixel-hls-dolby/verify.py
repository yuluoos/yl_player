"""Offline replay for the same-PQ HLS selection and Pixel instrumentation checks."""
import gzip
import hashlib
import json
from pathlib import Path
import sys

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[4]
NET = ROOT / 'tool/playback_network'
PREVIOUS = HERE.with_name('2026-12-28-android-pixel-abr')
TV = HERE.with_name('2026-12-26-android-mitv-abr-oscillation')
sys.path.insert(0, str(NET))
from android_abr_oscillation import measure
from network_profile import load_profiles


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def replay():
    if not __debug__:
        raise RuntimeError('Assertions are required')
    gate = json.loads((HERE / 'gate.json').read_bytes())
    assert sha(HERE / 'gate.json') == 'fd4e780ed9358abbf6eb302ab1580d250d44c475370cb72882958f8c5a2b1643'
    assert sha(PREVIOUS / 'gate.json') == gate['reference']
    criteria = json.loads((PREVIOUS / 'gate.json').read_bytes())
    assert sha(TV / 'oscillation.dart.template') == criteria['oscillation.dart.template']
    previous = json.loads((PREVIOUS / 'capture.json').read_bytes())['packages']['pxmixfix']
    assert sha(HERE / 'media.sha256') == gate['media']
    media = {name: h for h, name in (line.split('  ./') for line in (HERE / 'media.sha256').read_text().splitlines())}
    assert sha(HERE / 'master.m3u8') == gate['master'] == media['direct-master.m3u8']
    assert all(media[name] == media['direct-0.m3u8'] for name in gate['forbidden'])
    profile = load_profiles(NET / 'android_abr_oscillation.json')['abr-brief-rebounds-v1']
    capture = json.loads((HERE / 'capture.json').read_bytes())
    for name, digest in capture['sourceSha256'].items():
        if (ROOT / name).parent in (HERE, NET, PREVIOUS):
            assert sha(ROOT / name) == digest
    cases = capture['native']
    assert list(cases) == ['dvred', 'dvgreen', 'dvparsed']
    assert cases['dvred']['source'] != cases['dvparsed']['source']
    assert len(capture['unitTests']) == 4
    for tag, run in cases.items():
        assert run['absentBefore'] and run['absentAfter']
        assert len(run['tests']) == 3 and run['tests'] == cases['dvparsed']['tests']
        assert run['codes'] == [1, 0 if tag == 'dvparsed' else -2] * 3
    assert all('expected:<' in error for error in cases['dvred']['errors'])
    assert 'PatternSyntaxException' in cases['dvgreen']['cause']
    assert not cases['dvparsed']['errors']
    path = HERE / 'observations.jsonl.gz'
    assert sha(path) == capture['observationsSha256']
    summaries = {}
    with gzip.open(path, 'rt') as stream:
        for tag, package in capture['packages'].items():
            row = json.loads(next(stream))
            receipt = package['receipt']
            assert package['apk'] == receipt['sha'] and package['libraries'] == previous['libraries']
            assert receipt['absentBefore'] and receipt['absentAfter']
            assert receipt['model'] == 'Pixel 6 Pro' and receipt['abi'] == 'arm64-v8a'
            assert receipt['fingerprint'] == previous['receipt']['fingerprint']
            assert list(receipt['cases']) == [gate['case']]
            assert row['case'] == gate['case'] and row['build'] == tag and row['cleanup']['clean']
            assert receipt[row['cleanup']['label']] == row['events'][-1]['passed']
            assert all(r['timelineMode'] == 'first-get' for r in row['requests'])
            assert not any(item['passed'] for item in summaries.values())
            result = measure(row['case'], criteria, profile, media, row['events'], row['requests'])
            hits = [r['asset'] for r in row['requests'] if r['asset'] in gate['forbidden']]
            result['dolbyRequests'] = len(hits)
            if hits:
                result['passed'] = False
                result['failed'].append('incompatibleVariant')
            assert result == receipt['cases'][row['case']]
            result['dolbyPlaylists'] = hits
            summaries[tag] = result
        assert next(stream, None) is None
    packages = capture['packages']
    assert packages['dvbase']['apk'] == gate['baseline'] == previous['apk']
    assert packages['dvbase']['dex'] != packages['dvrelease']['dex']
    assert summaries['dvbase']['dolbyRequests'] > 0
    assert summaries['dvrelease']['passed'] and summaries['dvrelease']['audio']
    return dict(captureSha256=sha(HERE / 'capture.json'), playback=summaries,
                nativePassed=len(cases['dvparsed']['tests']), unitPassed=len(capture['unitTests']))


if __name__ == '__main__':
    summary = replay()
    if summary != json.loads((HERE / 'results.json').read_bytes()):
        raise SystemExit('Results differ')
    print('Verified same-PQ HLS release playback and', summary['nativePassed'], 'device parser checks')

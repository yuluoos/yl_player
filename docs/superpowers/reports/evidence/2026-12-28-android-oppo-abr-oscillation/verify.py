"""Replay OPPO automatic bitrate cases without repeating a passing run."""
import gzip
import hashlib
import json
import re
from pathlib import Path
import sys

HERE = Path(__file__).resolve().parent
TV = HERE.with_name('2026-12-26-android-mitv-abr-oscillation')
NET = HERE.parents[4] / 'tool/playback_network'
sys.path.insert(0, str(NET))
from android_abr_oscillation import measure
from network_profile import load_profiles


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def replay():
    if not __debug__:
        raise RuntimeError('Assertions are required')
    gate = json.loads((HERE / 'gate.json').read_text())
    assert sha(HERE / 'gate.json') == 'a30c0bf8bc504d33b5fa951020acf599753013e9da1f272c1f5640b50da346ea'
    assert sha(TV / 'gate.json') == '9bd4c3d8a41424e1a74d355daf2da04c2f7f29e370de69f1a913a9c284e99147'
    original = json.loads((TV / 'gate.json').read_text())
    assert gate == dict(original, scope=gate['scope'], baseline=gate['baseline'])
    assert sha(NET / 'android_abr_oscillation.py') == json.loads((TV / 'results.json').read_text())['evaluatorSha256']
    for name in ('oscillation.dart.template', 'media.sha256'):
        assert sha(TV / name) == gate[name]
    profiles = load_profiles(NET / 'android_abr_oscillation.json')
    assert gate['profiles'] == {k: p.sha256 for k, p in profiles.items()}
    media = {name: h for h, name in (line.split('  ./') for line in (TV / 'media.sha256').read_text().splitlines())}
    capture = json.loads((HERE / 'capture.json').read_text())
    assert capture['base'] == gate['baseline']
    path = HERE / 'observations.jsonl.gz'
    assert sha(path) == capture['observationsSha256']
    selected, runs = {}, {}
    selector = next(h for path, h in capture['sourceSha256'].items() if path.endswith('/YlFixedVideoTrackSelector.kt'))
    assert capture['packages']['oscbase']['selectorSha256'] == 'ec06443eeb034204c7c13c411cd2adbf9817f452e0dafeb2facc04aa7205252a'
    assert list(capture['packages'].values())[-1]['selectorSha256'] == selector
    with gzip.open(path, 'rt') as stream:
        for build, package in capture['packages'].items():
            receipt = package['receipt']
            assert (receipt['model'], receipt['api'], receipt['firmware']) == ('CPH2065', '31', 'CPH2065_11_F.69')
            assert receipt['absentBefore'] and receipt['absentAfter'] and receipt['sha'] == package['apk']
            assert package['libraries'] == capture['packages']['oscbase']['libraries']
            pending = [c for c in gate['cases'] if c not in selected]
            assert pending and list(receipt['cases']) == pending
            runs[build] = {}
            for case in pending:
                row = json.loads(next(stream))
                assert row['case'] == case and row['build'] == build and row['cleanup']['clean']
                protocol, pattern = case.split('-')
                label = row['cleanup']['label']
                assert re.fullmatch(rf'abr-{protocol}-[0-9]+-{pattern}', label)
                assert receipt[label] == row['events'][-1]['passed']
                assert all(r['timelineMode'] == 'first-get' for r in row['requests'])
                profile = profiles['abr-brief-' + pattern + '-v1']
                summary = measure(case, gate, profile, media, row['events'], row['requests'])
                assert receipt['cases'][case] == summary
                runs[build][case] = summary
                if summary['passed']:
                    selected[case] = build
        assert next(stream, None) is None
    return dict(captureSha256=sha(HERE / 'capture.json'), runs=runs, selected=selected,
                pending=[case for case in gate['cases'] if case not in selected])


if __name__ == '__main__':
    results = replay()
    if results != json.loads((HERE / 'results.json').read_text()):
        raise SystemExit('Unexpected oscillation results')
    print('Verified', results['selected'], 'pending', results['pending'])

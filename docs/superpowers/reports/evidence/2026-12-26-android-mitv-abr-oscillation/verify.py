"""Offline replay of the predeclared Android TV ABR oscillation matrix."""

import gzip
import hashlib
import json
from pathlib import Path
import sys

HERE = Path(__file__).resolve().parent
NET = HERE.parents[4] / 'tool/playback_network'
sys.path.insert(0, str(NET))
from android_abr_oscillation import measure
from network_profile import load_profiles


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def main():
    data = json.loads((HERE / 'results.json').read_text())
    gate = json.loads((HERE / 'gate.json').read_text())
    assert sha(HERE / 'gate.json') == data['gateSha256'] == '9bd4c3d8a41424e1a74d355daf2da04c2f7f29e370de69f1a913a9c284e99147'
    assert sha(NET / 'android_abr_oscillation.py') == data['evaluatorSha256']
    for name in ['oscillation.dart.template', 'media.sha256']:
        assert sha(HERE / name) == gate[name]
    profiles = load_profiles(NET / 'android_abr_oscillation.json')
    assert gate['profiles'] == {k: p.sha256 for k, p in profiles.items()}
    media = {name: h for h, name in (line.split('  ./') for line in (HERE / 'media.sha256').read_text().splitlines())}
    prior = HERE.with_name('2026-12-26-android-mitv-hls-auto')
    assert sha(prior.parent.parent / (prior.name + '.md')) == data['previousReportSha256']
    assert sha(prior / 'results.json') == data['previousResultsSha256']
    old = json.loads((prior / 'results.json').read_text())
    assert data['device'] == old['device']
    baseline = data['runs']['baseline']
    assert baseline['dexSha256'] == old['runs'][old['selected']]['dexSha256']
    path = HERE / 'observations.jsonl.gz'
    assert sha(path) == data['observationsSha256']
    with gzip.open(path) as stream:
        rows = list(map(json.loads, stream))
    assert len(rows) == data['rows']
    assert {(r['run'], r['case']) for r in rows} == {
        (tag, case) for tag, run in data['runs'].items() for case in run['cases']}
    selected = {}
    for tag, run in data['runs'].items():
        assert run['absentBefore'] and run['absentAfter']
        assert run['libappSha256'] == baseline['libappSha256']
        assert list(run['cases']) == [k for k in gate['cases'] if k not in selected]
        for case, stored in run['cases'].items():
            def trace(key):
                return [r[key] for r in rows if r['run'] == tag and r['case'] == case and key in r]
            profile = profiles['abr-brief-' + case.split('-')[1] + '-v1']
            summary = measure(case, gate, profile, media, trace('event'), trace('request'))
            assert stored['clean'] and stored['summary'] == summary
            if summary['passed']:
                selected[case] = tag
            print(tag, case, summary['failed'] or 'pass', summary['notificationPositionMs'])
    assert selected == data['selected']
    assert set(selected) == set(gate['cases'])


if __name__ == '__main__':
    main()

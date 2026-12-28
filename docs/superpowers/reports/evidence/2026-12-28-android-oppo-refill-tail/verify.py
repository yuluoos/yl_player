"""Replay the CPH2065 refill and final-frame evidence from the repository."""
import gzip
import hashlib
import json
from pathlib import Path
import sys

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[4]
sys.path.insert(0, str(ROOT / 'tool/decoder_probe/android_budget'))
sys.path.insert(0, str(ROOT / 'tool/playback_network'))
from verify_refill import summarize
from network_profile import load_profiles

PROFILES = dict(drain='weak-drain-refill-v1', recover='weak-recovery-dip-v1',
                period='weak-period-dip-v1')
BUILDS = ('abr', 'paired')


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def check_tail(capture):
    old, new = (capture['controlledSoftware'][name] for name in ('phonebase', 'fixed'))
    for run in (old, new):
        assert run['absentBefore'] and run['absentAfter']
        assert run['samples'].count(
            'target=250 position=250 status=PAUSED pixel=[239, 13, 14] pts=[273022] errors=[]') == 2
        for mode in ('Paused', 'Playing'):
            assert f'INSTRUMENTATION_STATUS: test=software{mode}SeekInsideLastFrame' in run['runner']
    assert 'Tests run: 2,  Failures: 2' in old['runner']
    assert any('target=3999 position=3999 status=PAUSED pixel=null pts=[]' in line
               for line in old['runner'])
    assert 'end=COMPLETED pts=[] errors=[]' in old['samples']
    assert 'OK (2 tests)' in new['runner']
    assert ('target=3999 position=3999 status=PAUSED pixel=[236, 235, 236] '
            'pts=[3981356] errors=[]') in new['samples']
    assert new['samples'].count('end=COMPLETED pts=[3981356] errors=[]') == 2


def replay():
    if not __debug__:
        raise RuntimeError('Assertions are required')
    capture = json.loads((HERE / 'capture.json').read_text())
    check_tail(capture)
    for name, digest in capture['previousReports'].items():
        assert sha(HERE.parent.parent / name) == digest
    packages = capture['packages']
    for lib in ('libapp.so', 'libflutter.so', 'libyl_player_ffmpeg.so'):
        path = 'lib/arm64-v8a/' + lib
        assert packages['abr'][path] == packages['paired'][path] == packages['finalhls'][path]
    assert packages['abr']['classes.dex'] != packages['paired']['classes.dex']
    for path in ('assets/format_matrix/ps-avc-mp3.mpg', 'lib/arm64-v8a/libyl_player_ffmpeg.so'):
        assert packages['phonebase'][path] == packages['fixed'][path]
    media = HERE.parent / '2026-12-26-android-mitv-abr-oscillation/media.sha256'
    assert sha(media) == '3d3e61983e28c6d661589138654708b3130eac1cf87ea4896bcf916940bf274e'
    assets = {str(Path(path)): digest for digest, path in
              (line.split(None, 1) for line in media.read_text().splitlines())}
    profiles = load_profiles(ROOT / 'tool/playback_network/android_refill_diagnostics.json')
    observations = HERE / 'observations.jsonl.gz'
    assert sha(observations) == capture['observationsSha256']
    runs = {}
    with gzip.open(observations, 'rt') as stream:
        for line in stream:
            row = json.loads(line)
            build, case = row['build'], row['case']
            scenario, protocol = case.split('/')
            name = build + '/' + case
            assert name not in runs
            receipt = row['receipt']
            assert receipt['absentBefore'] and receipt['absentAfter']
            assert receipt['sha'] == packages[build]['apk']
            label = row['cleanup']['label']
            assert row['cleanup']['clean'] and label.startswith(f'abr-{protocol}-')
            assert receipt[label] == row['events'][-1]['passed']
            profile = PROFILES[scenario]
            for req in row['requests']:
                assert req['profile'] == profile and req['profileSha256'] == profiles[profile].sha256
                assert req['runId'] == f'oppo-abr-{protocol}-refill'
                if req['bodyBytesWritten']:
                    assert req['assetSha256'] == assets[req['asset']]
            runs[name] = summarize(row['events'], row['requests'])
    cases = {f'{s}/{p}' for s in PROFILES for p in ('dash', 'hls')}
    assert set(runs) == {f'{b}/{case}' for b in BUILDS for case in cases} | {'finalhls/period/hls'}
    assert not runs['paired/period/hls']['passed']
    totals = {}
    for build in (*BUILDS, 'latestPerCase'):
        def key(case):
            if build != 'latestPerCase':
                return build + '/' + case
            return ('finalhls/' if case == 'period/hls' else 'paired/') + case
        metrics = [runs[key(case)] for case in cases]
        totals[build] = {key: sum(m[key] for m in metrics) for key in (
            'passed', 'stalls', 'stallMs', 'waitUntil4Ms', 'recoveryWaitMs',
            'totalWaitMs', 'repeatedMediaBytes', 'writtenBytes', 'dropsAfterUpgrade')}
    return dict(captureSha256=sha(HERE / 'capture.json'), runs=runs, totals=totals)


if __name__ == '__main__':
    actual = replay()
    if actual != json.loads((HERE / 'results.json').read_text()):
        raise SystemExit('Capture or metrics differ')
    print(json.dumps(actual['totals'], indent=2))

"""Replay the new Pixel coverage, retaining the original failed disconnect."""
from collections import Counter, defaultdict
import gzip
import hashlib
from itertools import groupby
import json
from pathlib import Path
import re
import sys

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[4]
TV = HERE.with_name('2026-12-26-android-mitv-abr-oscillation')
OUTAGE = HERE.with_name('2026-12-28-android-oppo-hls-outage')
PREVIOUS = HERE.with_name('2026-12-28-android-honor-abr')
NET = ROOT / 'tool/playback_network'
sys.path.insert(0, str(NET))
from android_abr_oscillation import measure
from network_profile import load_profiles


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def coverage(requests):
    video, audio, chunks = defaultdict(set), set(), defaultdict(list)
    for r in requests:
        match = re.fullmatch(r'network-period-(\d+)/chunk-([012])-(\d+).m4s', r['asset'])
        if not match or not r['bodyBytesWritten']:
            continue
        period, track, number = map(int, match.groups())
        if track == 2:
            audio.add((period, number))
        else:
            video[period * 4 + number - 1].add(track)
        chunks[r['asset']].append(r)
    continuous = True
    for parts in chunks.values():
        offset = 0
        for part in sorted(parts, key=lambda r: r['startMs']):
            continuous &= offset == part['rangeStart']
            offset += part['bodyBytesWritten']
        continuous &= part['outcome'] == 'complete' and offset == part['rangeEndExclusive']
    return dict(overlapSeconds=sorted(i for i in video if len(video[i]) > 1),
                videoSeconds=len(video), audioChunks=len(audio), continuousRanges=continuous)


def disconnect(row, profile, media):
    requests, events = row['requests'], row['events']
    paths = defaultdict(list)
    video = []
    for r in sorted(requests, key=lambda x: x['startMs']):
        assert r['runId'] == 'pixel-' + row['build'] + '-hls-outage'
        assert r['profileSha256'] == profile.sha256 and r['timelineMode'] == 'first-get'
        assert r['phaseBoundariesMs'] == [0, 3500, 14000, 22000] and r['phaseBytesWritten'][2] == 0
        assert r['method'] == 'GET' and r['strongETag'] and media[r['asset']] == r['assetSha256']
        paths[r['asset']].append(r)
        if r['outcome'] == 'complete' and (m := re.search(r'/chunk-([01])-', r['asset'])):
            video.append(int(m[1]))
    interrupted = [p for p in paths.values() if any(r['outcome'] == 'disconnected' for r in p)]
    assert interrupted and any(14000 <= r['startMs'] < 22000 for r in requests)
    retries = [e for e in events if 'retry' in e]
    assert all(e['code'] == 'network.connection_lost' for e in retries)
    assert all(1 <= e['retry'] <= 4 and e['delayMs'] == 550 * 2 ** (e['retry'] - 1) for e in retries)
    assert len(retries) == events[-1]['retryEvents']
    samples = [e for e in events if 'bufferMs' in e]
    before = max((e for e in samples if e['elapsedMs'] <= 14000), key=lambda e: e['elapsedMs'])
    assert before['elapsedMs'] >= 13500 and before['width'] == 320
    pictures = [e for e in samples if e['status'] == 'playing' and e['picture'] is not None]
    notices = [e['tierEvent'] for e in events if 'tierEvent' in e]
    valid = all(e['automatic'] and e['selected'] == [e['width']] and
                e['rates'] == [{320: 414000, 640: 764000}[e['width']]] for e in pictures + notices)
    for rows in (pictures, notices):
        valid &= [w for w, _ in groupby(e['width'] for e in rows)] == [640, 320, 640]
    valid &= [k for k, _ in groupby(video)] == [1, 0, 1]
    stats = coverage(requests)
    last = samples[-1]
    passed = (events[-1]['passed'] and last['status'] == 'completed' and last['positionMs'] >= 39500
              and all(e['rebuffers'] == 0 and e['rebufferMs'] == 0 for e in samples)
              and len(pictures) > 40 and all(e['audio'] for e in pictures) and valid
              and stats['continuousRanges'] and stats['videoSeconds'] == 40 and stats['audioChunks'] == 50
              and not stats['overlapSeconds'] and before['bufferMs'] >= 8000)
    if passed:
        assert Counter(e['retry'] for e in retries) == {i: len(interrupted) for i in range(1, 5)}
        for attempts in interrupted:
            assert [r['outcome'] for r in attempts] == ['disconnected'] * 4 + ['complete']
            assert attempts[-1]['startMs'] >= 22000
    return dict(passed=passed, reserveMs=before['bufferMs'], rebuffers=last['rebuffers'],
                waitMs=last['rebufferMs'], retries=len(retries), visible=len(pictures),
                highPictureMs=next((e['positionMs'] for e in pictures if e['positionMs'] > 10000
                                    and e['width'] == 640), None), endMs=last['positionMs'], **stats)


def replay():
    if not __debug__:
        raise RuntimeError('Assertions are required')
    gate = json.loads((HERE / 'gate.json').read_bytes())
    assert sha(HERE / 'gate.json') == 'c8932f4610e1047de514cf463e9450e9d10ae7a2137132f81c00e6cda1b1f53e'
    original = json.loads((TV / 'gate.json').read_bytes())
    assert gate == dict(original, scope=gate['scope'], baseline=gate['baseline'])
    for name in ('oscillation.dart.template', 'media.sha256'):
        assert sha(TV / name) == gate[name]
    media = {name: h for h, name in (line.split('  ./') for line in (TV / 'media.sha256').read_text().splitlines())}
    profiles = load_profiles(NET / 'android_abr_oscillation.json')
    assert gate['profiles'] == {k: p.sha256 for k, p in profiles.items()}
    assert sha(OUTAGE / 'profiles.json') == 'bf5687efa309f8e7ba7764d74cfdc159ee1f6def027b4f2c3dea86c9ae4991cc'
    outage = load_profiles(OUTAGE / 'profiles.json')['hls-outage-v1']
    capture = json.loads((HERE / 'capture.json').read_bytes())
    assert capture['base'] == gate['baseline']
    for name, digest in capture['sourceSha256'].items():
        if (ROOT / name).parent in (HERE, NET, PREVIOUS):
            assert sha(ROOT / name) == digest
    path = HERE / 'observations.jsonl.gz'
    assert sha(path) == capture['observationsSha256']
    previous = json.loads((PREVIOUS / 'capture.json').read_bytes())['packages']['stffix']
    packages = capture['packages']
    assert packages['pxbase']['apk'] == previous['apk']
    assert packages['pxbase']['dex'] != packages['pxfix']['dex']
    core, = [v for k, v in capture['sourceSha256'].items() if k.endswith('/YlMedia3Core.kt')]
    assert list(packages.values())[-1]['coreSha256'] == core
    mixed = json.loads((HERE / 'mixed-gate.json').read_bytes())
    assert sha(HERE / 'mixed-gate.json') == '3920347248fc919b8d3abae60083cecd1834db41bd7b1ce0005b3e40035ad0ce'
    assert mixed['original'] == sha(HERE / 'gate.json')
    extra = media.copy()
    extra['direct-master.m3u8'] = hashlib.sha256(mixed['master'].encode()).hexdigest()
    extra[mixed['forbidden']] = media['direct-0.m3u8']
    inventory = ''.join(f'{digest}  ./{name}\n' for name, digest in sorted(extra.items()))
    assert hashlib.sha256(inventory.encode()).hexdigest() == mixed['mediaSha256']
    assert packages['pxmixbase']['apk'] == packages['pxfix']['apk']
    assert list(packages) == ['pxbase', 'pxfix', 'pxmixbase', 'pxmixfix']
    assert packages['pxfix']['dex'] != packages['pxmixfix']['dex']
    assert packages['pxmixbase']['factorySha256'] != packages['pxmixfix']['factorySha256']
    factory, = [v for k, v in capture['sourceSha256'].items() if k.endswith('/YlMediaSourceFactory.kt')]
    assert packages['pxmixfix']['factorySha256'] == factory
    assert all(packages[tag]['coreSha256'] == core for tag in ('pxfix', 'pxmixbase', 'pxmixfix'))
    cases = ['hls-outage', *gate['cases']]
    selected, runs = {}, {}
    with gzip.open(path, 'rt') as stream:
        for tag, package in packages.items():
            receipt = package['receipt']
            assert (receipt['model'], receipt['api'], receipt['firmware']) == (
                'Pixel 6 Pro', '36', 'CP1A.260405.005')
            assert receipt['abi'] == capture['abi'] == 'arm64-v8a'
            assert receipt['memTotalKiB'] == capture['memTotalKiB'] >= 4 * 1024 ** 2
            assert receipt['fingerprint'] == capture['firmware'] == (
                'google/raven/raven:16/CP1A.260405.005/15001963:user/release-keys')
            assert receipt['absentBefore'] and receipt['absentAfter'] and receipt['sha'] == package['apk']
            assert package['libraries'] == previous['libraries']
            pending = ['hls-outage'] if tag == 'pxbase' else [c for c in cases if c not in selected]
            is_mixed = tag.startswith('pxmix')
            if is_mixed:
                assert 'mixed' not in selected
                pending = [mixed['case']]
            assert pending and list(receipt['cases']) == pending
            runs[tag] = {}
            for case in pending:
                row = json.loads(next(stream))
                assert (row['build'], row['case']) == (tag, case) and row['cleanup']['clean']
                protocol, pattern = case.split('-')
                label = row['cleanup']['label']
                assert re.fullmatch(rf'abr-{protocol}-[0-9]+-{pattern}', label)
                assert receipt[label] == row['events'][-1]['passed']
                assert all(r['timelineMode'] == 'first-get' for r in row['requests'])
                if case == 'hls-outage':
                    assert receipt['cases'][case] == row['events'][-1]
                    summary = disconnect(row, outage, media)
                else:
                    profile = profiles['abr-brief-' + pattern + '-v1']
                    summary = measure(case, gate, profile, extra if is_mixed else media,
                                      row['events'], row['requests'])
                    if is_mixed:
                        summary['pqRequests'] = sum(r['asset'] == mixed['forbidden'] for r in row['requests'])
                        if summary['pqRequests']:
                            summary['failed'].append('incompatibleVariant')
                            summary['passed'] = False
                    assert receipt['cases'][case] == summary
                    summary.update(coverage(row['requests']))
                if is_mixed:
                    case = 'mixed'
                runs[tag][case] = summary
                if summary['passed']:
                    selected[case] = tag
        assert next(stream, None) is None
    assert not runs['pxbase']['hls-outage']['passed']
    return dict(captureSha256=sha(HERE / 'capture.json'), runs=runs, selected=selected,
                pending=[case for case in [*cases, 'mixed'] if case not in selected])


if __name__ == '__main__':
    actual = replay()
    if actual != json.loads((HERE / 'results.json').read_bytes()):
        raise SystemExit('Pixel results differ')
    print('Verified', actual['selected'], 'pending', actual['pending'])

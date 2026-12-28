"""Replay only the previously failing managed-default HLS disconnect."""
import gzip
import hashlib
import json
import re
import sys
from collections import Counter, defaultdict
from itertools import groupby
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[4]
PRIOR = HERE.with_name('2026-12-28-android-oppo-hls-outage')
FIXTURE = HERE.with_name('2026-12-26-android-mitv-abr-oscillation')
sys.path.insert(0, str(ROOT / 'tool/playback_network'))
from network_profile import load_profiles


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def replay():
    capture = json.loads((HERE / 'capture.json').read_bytes())
    for folder in (HERE, PRIOR, FIXTURE):
        for path, digest in capture['sourceSha256'].items():
            if (ROOT / path).parent == folder:
                assert sha(ROOT / path) == digest
    assert sha(FIXTURE / 'oscillation.dart.template') == '1ca5452d77090d439a917704eafbb87523fc7b59f5fcb1296ce2d4eae3d751ec'
    prior = json.loads((PRIOR / 'results.json').read_bytes())
    assert prior['pending'] == ['hls-outage'] and prior['captureSha256'] == sha(PRIOR / 'capture.json')
    old = json.loads((PRIOR / 'capture.json').read_bytes())['packages']['outfix']
    path = HERE / 'observations.jsonl.gz'
    assert sha(path) == capture['observationsSha256']
    with gzip.open(path, 'rt') as stream:
        row, = map(json.loads, stream)
    assert row['case'] == 'hls-outage' and row['cleanup']['clean']
    assert list(capture['packages']) == [row['build']]
    package = capture['packages'][row['build']]
    assert old['dex'] == package['dex']
    assert old['libraries'].keys() == package['libraries'].keys()
    assert [k for k, v in old['libraries'].items() if package['libraries'][k] != v] == ['lib/arm64-v8a/libapp.so']
    receipt = package['receipt']
    events = row['events']
    assert receipt['cases'] == {'hls-outage': events[-1]} and receipt[row['cleanup']['label']]
    assert receipt['absentBefore'] and receipt['absentAfter'] and receipt['sha'] == package['apk']
    assert (receipt['model'], receipt['api'], receipt['firmware']) == ('CPH2065', '31', 'CPH2065_11_F.69')

    profile = load_profiles(PRIOR / 'profiles.json')['hls-outage-v1']
    media = {name: h for h, name in (line.split('  ./') for line in (FIXTURE / 'media.sha256').read_text().splitlines())}
    chunks = defaultdict(list)
    attempts = defaultdict(list)
    for r in sorted(row['requests'], key=lambda r: r['startMs']):
        assert r['runId'] == 'oppo-' + row['build'] + '-hls-outage'
        assert r['profileSha256'] == profile.sha256 and r['timelineMode'] == 'first-get'
        assert r['phaseBoundariesMs'] == [0, 3500, 14000, 22000] and r['phaseBytesWritten'][2] == 0
        assert r['method'] == 'GET' and r['strongETag'] and r['assetSha256'] == media[r['asset']]
        attempts[r['asset']].append(r)
        if r['bodyBytesWritten'] and '/chunk-' in r['asset']:
            chunks[r['asset']].append(r)
    resumed, video, audio = {}, {}, set()
    for asset, parts in chunks.items():
        period, track, n = map(int, re.fullmatch(r'network-period-(\d+)/chunk-([012])-(\d+).m4s', asset).groups())
        if track == 2:
            audio.add((period, n))
        else:
            second = period * 4 + n - 1
            assert second not in video
            video[second] = track
        offset = 0
        for part in parts:
            assert part['rangeStart'] == offset
            offset += part['bodyBytesWritten']
        assert parts[-1]['outcome'] == 'complete' and offset == parts[-1]['rangeEndExclusive']
        if len(parts) > 1:
            group = attempts[asset]
            assert [r['outcome'] for r in group] == ['disconnected'] * 4 + ['complete']
            assert all(14000 <= r['startMs'] < 22000 for r in group[1:4])
            assert group[-1]['startMs'] >= 22000 and group[-1]['status'] == 206
            resumed[asset] = dict(offset=parts[-1]['rangeStart'], endMs=round(parts[-1]['endMs']))
    assert len(resumed) == 2 and sum('/chunk-2-' in key for key in resumed) == 1
    assert audio == {(p, n) for p in range(10) for n in range(1, 6)}
    assert set(video) == set(range(40))
    assert [k for k, _ in groupby(video[i] for i in range(40))] == [1, 0, 1]

    retries = [e for e in events if 'retry' in e]
    delays = [550, 1100, 2200, 4400]
    assert all(e['code'] == 'network.connection_lost' for e in retries)
    assert Counter((e['retry'], e['delayMs']) for e in retries) == Counter(dict.fromkeys(enumerate(delays, 1), 2))
    assert events[-1]['passed'] and events[-1]['retryEvents'] == len(retries)
    samples = [e for e in events if 'bufferMs' in e]
    assert samples[-1]['status'] == 'completed' and samples[-1]['positionMs'] >= 39500
    assert max(e['rebuffers'] for e in samples) == 0 and samples[-1]['rebufferMs'] == 0
    before = max((e for e in samples if e['elapsedMs'] <= 14000), key=lambda e: e['elapsedMs'])
    assert before['elapsedMs'] >= 13500 and before['width'] == 320 and before['bufferMs'] >= 8000
    pictures = [e for e in samples if e['status'] == 'playing' and e['picture'] is not None]
    assert len(pictures) > 40 and all(e['audio'] for e in pictures)
    for records in (pictures, [e['tierEvent'] for e in events if 'tierEvent' in e]):
        assert [w for w, _ in groupby(e['width'] for e in records)] == [640, 320, 640]
        assert all(e['automatic'] and e['selected'] == [e['width']]
                   and e['rates'] == [{320: 414000, 640: 764000}[e['width']]] for e in records)
    return dict(captureSha256=sha(HERE / 'capture.json'), case=row['case'], passed=True,
                sampleMs=before['elapsedMs'], reserveMs=before['bufferMs'], retryDelaysMs=delays,
                resumed=resumed, videoSeconds=len(video), audioChunks=len(audio), visible=len(pictures),
                highPictureMs=next(e['positionMs'] for e in pictures if e['positionMs'] > 10000 and e['width'] == 640),
                endMs=samples[-1]['positionMs'], rebufferMs=samples[-1]['rebufferMs'])


if __name__ == '__main__':
    if replay() != json.loads((HERE / 'results.json').read_bytes()):
        raise SystemExit('Default HLS retry results differ')
    print('Verified OPPO HLS default recovery')

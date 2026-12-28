"""Recompute the OPPO sustained HLS outage comparison from captured events and HTTP logs."""
import gzip
import hashlib
import json
import re
import sys
from itertools import groupby
from pathlib import Path

HERE = Path(__file__).resolve().parent
PREVIOUS = HERE.with_name('2026-12-28-android-oppo-hls-recovery')
FIXTURE = HERE.with_name('2026-12-26-android-mitv-abr-oscillation')
sys.path.insert(0, str(HERE.parents[4] / 'tool/playback_network'))
from network_profile import load_profiles


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def changes(values):
    return [v for v, _ in groupby(values)]


def evaluate(row, media, profiles):
    case = row['case']
    held = case == 'hls-silence'
    profile = profiles['hls-silence-v1' if held else 'hls-outage-v1']
    events, requests = row['events'], row['requests']
    assert requests and row['cleanup']['clean']
    assert len({r['requestId'] for r in requests}) == len(requests)
    chunks, audio, tiers = {}, set(), {}
    for r in requests:
        assert r['profileSha256'] == profile.sha256 and r['timelineMode'] == 'first-get'
        assert r['runId'] == 'oppo-' + row['build'] + '-' + case
        assert r['phaseBoundariesMs'] == [0, 3500, 14000, 22000]
        assert r['phaseBytesWritten'][2] == 0 and r['strongETag']
        assert media[r['asset']] == r['assetSha256'] and r['method'] == 'GET'
        m = re.fullmatch(r'network-period-(\d+)/chunk-([012])-(\d+).m4s', r['asset'])
        if m and r['bodyBytesWritten']:
            period, track, n = map(int, m.groups())
            chunks.setdefault(r['asset'], []).append(r)
            if track == 2:
                audio.add((period, n))
            else:
                tiers.setdefault(period * 4 + n - 1, set()).add(track)
    # A partial GET and its Range continuation must cover the body exactly once.
    contiguous = True
    for parts in chunks.values():
        offset = 0
        for r in sorted(parts, key=lambda r: r['rangeStart']):
            contiguous &= offset == r['rangeStart']
            offset += r['bodyBytesWritten']
        contiguous &= r['outcome'] == 'complete' and r['rangeEndExclusive'] == offset
    disconnected = sum(r['outcome'] == 'disconnected' for r in requests)
    if held:
        assert not disconnected and any(r['startMs'] < 22000 <= r['endMs'] for r in requests)
    else:
        assert disconnected and any(14000 <= r['startMs'] < 22000 for r in requests)
    retries = [e for e in events if 'retry' in e]
    delays = [550, 1100, 2200, 4400] if case == 'hls-extended' else [500, 1000, 2000]
    assert bool(retries) != held
    assert all(1 <= e['retry'] <= len(delays) and e['delayMs'] == delays[e['retry'] - 1]
               and e['code'] == 'network.connection_lost' for e in retries)
    samples = [e for e in events if 'bufferMs' in e]
    # App clock starts before the first GET. Do not equate wall time with media position.
    before = max((e for e in samples if e['elapsedMs'] <= 14000), key=lambda e: e['elapsedMs'])
    assert before['elapsedMs'] >= 13500 and before['width'] == 320
    pictures = [e for e in samples if e['status'] == 'playing' and e['picture'] is not None]
    notifications = [e['tierEvent'] for e in events if 'tierEvent' in e]
    expected = [640, 320, 640]
    visible = changes(e['width'] for e in pictures)
    matches = all(e['automatic'] and e['selected'] == [e['width']]
                  and e['rates'] == [{320: 414000, 640: 764000}[e['width']]]
                  for e in pictures + notifications)
    end = samples[-1]
    stalls = max(e['rebuffers'] for e in samples)
    error = next((e for e in events if 'error' in e), {})
    first_high = next((e['positionMs'] for e in pictures if e['positionMs'] > 10000 and e['width'] == 640), None)
    overlap = sum(len(v) - 1 for v in tiers.values())
    complete = (end['status'] == 'completed' and end['positionMs'] >= 39500
                and set(tiers) == set(range(40)) and audio == {(p, n) for p in range(10) for n in range(1, 6)})
    passed = (events[-1]['passed'] and complete and not stalls and end['rebufferMs'] == 0
              and before['bufferMs'] >= 8000 and not overlap and contiguous and matches
              and len(pictures) > 40 and all(e['audio'] for e in pictures)
              and visible == [e['width'] for e in notifications] == expected
              and changes(tiers[i] for i in range(40)) == [{1}, {0}, {1}])
    return dict(passed=passed, sampleMs=before['elapsedMs'], reserveMs=before['bufferMs'],
                rebufferCount=stalls, rebufferMs=end['rebufferMs'], endMs=error.get('positionMs', end['positionMs']),
                failure=error.get('code') or error.get('stage'), disconnected=disconnected, retries=len(retries),
                videoSeconds=len(tiers), audioChunks=len(audio), overlapSeconds=overlap, continuousRanges=contiguous,
                visible=visible, highPictureMs=first_high)


def replay():
    assert sha(HERE / 'profiles.json') == 'bf5687efa309f8e7ba7764d74cfdc159ee1f6def027b4f2c3dea86c9ae4991cc'
    profiles = load_profiles(HERE / 'profiles.json')
    media = {name: h for h, name in (line.split('  ./') for line in (FIXTURE / 'media.sha256').read_text().splitlines())}
    capture = json.loads((HERE / 'capture.json').read_bytes())
    assert capture['previousCaptureSha256'] == sha(PREVIOUS / 'capture.json')
    original = json.loads((PREVIOUS / 'capture.json').read_bytes())['packages']['hlsverify']
    packages = capture['packages']
    assert packages['outbase']['apk'] == original['apk']
    assert packages['outbase']['code'] == packages['outbudget']['code']
    assert packages['outbase']['dex'] == packages['outbudget']['dex']
    assert packages['outbudget']['dex'] != packages['outfix']['dex']
    assert packages['outbudget']['libraries'] == packages['outfix']['libraries']
    for file, digest in packages['outfix']['code'].items():
        assert [h for p, h in capture['sourceSha256'].items() if p.endswith('/' + file)] == [digest]
    for p in (HERE / 'verify.py', HERE / 'probe.patch', FIXTURE / 'media.sha256'):
        assert capture['sourceSha256'][str(p.relative_to(HERE.parents[4]))] == sha(p)
    path = HERE / 'observations.jsonl.gz'
    assert sha(path) == capture['observationsSha256']
    with gzip.open(path, 'rt') as stream:
        rows = [json.loads(line) for line in stream]
    cases = ['hls-extended', 'hls-silence', 'hls-outage']
    selected, runs = {}, {}
    for tag, package in packages.items():
        receipt = package['receipt']
        assert receipt['absentBefore'] and receipt['absentAfter'] and receipt['sha'] == package['apk']
        assert (receipt['model'], receipt['api'], receipt['firmware']) == ('CPH2065', '31', 'CPH2065_11_F.69')
        expected = {'outbase': ['hls-outage', 'hls-silence'], 'outbudget': ['hls-extended']}
        assert list(receipt['cases']) == expected.get(tag, [c for c in cases if c not in selected])
        runs[tag] = {}
        for case in receipt['cases']:
            row = rows.pop(0)
            assert (row['build'], row['case']) == (tag, case)
            assert row['events'][-1] == receipt['cases'][case]
            assert receipt[row['cleanup']['label']] == row['events'][-1]['passed']
            result = evaluate(row, media, profiles)
            runs[tag][case] = result
            if result['passed']:
                selected[case] = tag
    assert not rows
    return dict(captureSha256=sha(HERE / 'capture.json'), runs=runs, selected=selected,
                pending=[case for case in cases if case not in selected])


if __name__ == '__main__':
    actual = replay()
    if actual != json.loads((HERE / 'results.json').read_text()):
        raise SystemExit('HLS outage results differ')
    print('Verified', actual['selected'], 'pending', actual['pending'])

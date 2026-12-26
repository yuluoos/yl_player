"""Replay the Mi TV fixed quality observations, including the failed ID assumption."""
import gzip
import hashlib
from itertools import groupby
import json
from pathlib import Path
import sys
import xml.etree.ElementTree as ET

HERE = Path(__file__).resolve().parent
NET = HERE.parents[4] / 'tool/playback_network'
sys.path.insert(0, str(NET))
from network_profile import load_profiles

AVC = ('avc1.42c01e', 700000)
HEVC = ('hvc1.1.6.L63.90', 700000)
LOW = (HEVC[0], 520000)
TIERS = [AVC, HEVC, LOW, AVC]


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def fixture():
    media = {name: digest for digest, name in
             (line.split('  ./') for line in (HERE / 'media.sha256').read_text().splitlines())}
    assert media['manifest.mpd'] == sha(HERE / 'manifest.mpd')
    periods = ET.parse(HERE / 'manifest.mpd').findall('{*}Period')
    probes = json.loads((HERE / 'probe.json').read_text())
    assert len(periods) == len(probes) == 4
    for i, (period, probe) in enumerate(zip(periods, probes)):
        assert period.get('start') == f'PT{4*i}S' and period.get('duration') == 'PT4S'
        assert period.findtext('{*}BaseURL') == f'part-{i}/'
        video, = period.findall('.//{*}Representation[@mimeType="video/mp4"]')
        assert (video.get('codecs'), int(video.get('bandwidth'))) == TIERS[i]
        assert (video.get('id'), video.get('width'), video.get('height')) == ('0', '640', '360')
        assert probe['codec_name'] == ('h264' if TIERS[i] == AVC else 'hevc')
        assert (probe['width'], probe['height'], probe['pix_fmt']) == (640, 360, 'yuv420p')
        assert probe['r_frame_rate'] == '24/1' and probe['nb_read_frames'] == '96'
    return media


def selection(sample, tier, fixed):
    assert (sample['codec'], sample['rate']) == tier
    assert sample['selected'] == 1 and sample['audio']
    assert sample['automatic'] is (fixed is None)
    assert sample['reason'] == ('user' if fixed else 'trackUnavailable')
    assert sample['fixedFirst'] == sample['firstId'] == (fixed == 'first')
    if 'fixedSecond' in sample:
        assert sample['fixedSecond'] == sample['secondId'] == (fixed == 'second')


def continuous(events):
    frames = [set() for _ in TIERS]
    changes = []
    pending = []
    fixed = 'first'
    for x in events:
        if x.get('fixedAt', 0) > 0:
            assert 5100 <= x['fixedAt'] < 8000
            fixed = 'second'
        if 'part' not in x or 'automatic' not in x:
            continue
        pos, part = x['positionMs'], x['part']
        assert part == min(pos // 4000, 3)
        if x['status'] == 'completed':
            assert pos == 16000 and part == 3
        else:
            assert x['status'] == 'playing'
        if x['width'] is None and x['status'] != 'completed':
            # The last catalog is retained while geometry is unavailable.
            assert part == 1 and pos < 4300 and not changes[1:]
            selection(x, AVC, 'first')
            pending.append(pos)
            continue
        if not changes or part != changes[-1]['part']:
            assert part == len(changes) and pos % 4000 < 800
            changes.append({'part': part, 'positionMs': pos})
            fixed = 'first' if part == 0 else None
        selection(x, TIERS[part], fixed)
        if 300 <= pos % 4000 < 3800 and x['width'] == 640 and x['picture'] is not None:
            frames[part].add(x['picture'])
    counts = list(map(len, frames))
    assert len(changes) == 4 and min(counts) >= 3
    assert counts == events[-2]['pictures'] and events[-2]['fallback'] == [1, 2, 3]
    last = events[-3]
    assert last['status'] == 'completed'
    return dict(confirmed=changes, pendingGeometryMs=pending, distinctPictures=counts,
                completedMs=last['positionMs'], rebuffers=last['rebuffers'], waitMs=last['waitMs'])


def paused(tag, events):
    targets = [6100, 1250] if tag == 'seek' else [14900, 9500, 1350]
    samples = [x for x in events if 'target' in x]
    pictures = {}
    for target, group in groupby(samples, key=lambda x: x['target']):
        rows = list(group)
        assert target == targets[len(pictures)] and len(rows) >= 3
        for x in rows:
            assert x['status'] == 'paused' and x['positionMs'] == target
            selection(x, TIERS[target // 4000], 'first' if target == 14900 else None)
        picture = rows[-1]['picture']
        assert picture is not None and picture not in pictures.values()
        assert all(x['width'] == 640 and x['picture'] == picture for x in rows[-3:])
        pictures[str(target)] = picture
    assert len(pictures) == len(targets)
    if tag == 'seek':
        assert events[-2]['stage'] == 'return-id' and events[-2]['error'] == 'StateError'
    else:
        assert events[-3]['code'] == 'source.missing' and events[-2]['fixedAt'] == 1350
    return dict(pausedPictures=pictures)


def replay():
    media = fixture()
    profile = load_profiles(NET / 'android_startup_profiles.json')['cold-wide-v1']
    with gzip.open(HERE / 'observations.jsonl.gz', 'rt') as f:
        rows = [json.loads(line) for line in f]
    runs = {}
    for tag, group in groupby(rows, key=lambda row: row['run']):
        assert tag not in runs
        batch = list(group)
        receipt = batch[0]['receipt']
        scope, end = receipt['scope'], receipt['end']
        events = [row['event'] for row in batch if 'event' in row]
        requests = [row['request'] for row in batch if 'request' in row]
        assert len(batch) == 1 + len(events) + len(requests)
        assert scope['absentBefore'] and scope['absentAfter'] and end['clean']
        assert scope[end['label']] == events[-1]['passed'] == (tag != 'seek')
        assert events[-1]['retryEvents'] == 0 and requests
        for req in requests:
            assert req['method'] == 'GET' and req['assetSha256'] == media[req['asset']]
            assert req['profile'] == 'cold-wide-v1' and req['profileSha256'] == profile.sha256
            assert req['serverTiming']['valid'] and req['outcome'] == 'complete' and req['status'] == 200
        if tag == 'base':
            assert len(requests) == len(media) and {req['asset'] for req in requests} == set(media)
        stale = [x for x in events if 'staleAt' in x]
        assert all(x['code'] == 'source.missing' for x in stale)
        assert [x['staleAt'] // 4000 for x in stale] == {'base': [1, 2], 'seek': [], 'skip': [0]}[tag]
        fixed = [x['fixedAt'] for x in events if 'fixedAt' in x]
        assert fixed == {'base': [0, 5414], 'seek': [0, 6100], 'skip': [0, 1350]}[tag]
        detail = continuous(events) if tag == 'base' else paused(tag, events)
        runs[tag] = dict(passed=events[-1]['passed'], failureStage=events[-2].get('stage'),
                         apkSha256=scope['sha'], dexSha256=receipt['apkEntries']['classes.dex'],
                         requests=len(requests), events=len(events), fixedMs=fixed,
                         rejectedMs=[x['staleAt'] for x in stale], **detail)
    assert list(runs) == ['base', 'seek', 'skip']
    assert len({r['dexSha256'] for r in runs.values()}) == 1
    previous = HERE.with_name('2026-12-26-android-mitv-abr-oscillation')
    files = ['fixture.py', 'manifest.mpd', 'media.sha256', 'probe.json', 'observations.jsonl.gz',
             'MainActivity.kt.template', 'verify.py', *(f'{tag}.dart.template' for tag in runs)]
    return dict(runs=runs, sha256={name: sha(HERE / name) for name in files},
                previousReportSha256=sha(previous.parent.parent / (previous.name + '.md')),
                previousResultsSha256=sha(previous / 'results.json'))


if __name__ == '__main__':
    if not __debug__:
        raise RuntimeError('Assertions must be enabled')
    assert replay() == json.loads((HERE / 'results.json').read_text())
    print('Verified two passing runs and one retained return-id failure.')

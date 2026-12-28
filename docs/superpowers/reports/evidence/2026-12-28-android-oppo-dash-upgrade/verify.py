"""Compare a single deep DASH release with the recorded handoff baseline."""
import gzip
import importlib.util
import json
from pathlib import Path
import re

HERE = Path(__file__).resolve().parent
PRIOR = HERE.parent / '2026-12-28-android-oppo-dash-handoff'
spec = importlib.util.spec_from_file_location('handoff', PRIOR / 'verify.py')
handoff = importlib.util.module_from_spec(spec)
spec.loader.exec_module(handoff)
sha = handoff.sha


def recovery(row):
    events = row['events']
    requests = row['requests']
    result = handoff.measure(events, requests)
    clear, = [e for e in events if e.get('command') == 'clear']
    samples = [e for e in events if e.get('phase') == 5 and 'width' in e]
    assert samples[0]['elapsedMs'] >= clear['elapsedMs']
    visible = next(c['positionMs'] for c in result['visibleChanges'] if c['width'] == 640)
    # Use the media timeline for segment coverage and player position.
    # HTTP times are relative to the first GET, not the play command.
    high = {}
    low = set()
    for req in requests:
        match = re.fullmatch(r'network-period-(\d+)/chunk-([01])-(\d+)[.]m4s', req['asset'])
        if not match or req['status'] != 200 or req['outcome'] != 'complete' or not req['bodyBytesWritten']:
            continue
        period, tier, index = map(int, match.groups())
        second = 4 * period + index - 1
        if tier == 1 and second >= 24:
            high[second] = req
        if tier == 0 and period == 6 and req['endMs'] <= 24000:
            low.add(index)
    assert low == {1, 2, 3, 4} and samples[0]['bufferMs'] >= 4000
    start = 40
    while start - 1 in high:
        start -= 1
    first = high[min(high)]
    result.update(clearPositionMs=clear['positionMs'], initialBufferMs=samples[0]['bufferMs'],
                  peakBufferMs=max(e['bufferMs'] for e in samples),
                  firstHighRequestMs=round(first['startMs']), firstHighCompleteMs=round(first['endMs']),
                  firstHighPositionMs=visible, mediaDelayMs=visible - clear['positionMs'],
                  highTailSeconds=40 - start, rebufferCount=samples[-1]['rebuffers'])
    result['upgradePassed'] = (result['deliveryPassed'] and not result['rebufferCount']
                               and start <= 35 and visible <= 35500 and start == min(high))
    return result


def replay():
    if not __debug__:
        raise RuntimeError('Assertions are required')
    before, after = [json.loads((p / 'capture.json').read_text()) for p in (PRIOR, HERE)]
    assert sha(PRIOR / 'capture.json') == after['previousCaptureSha256']
    media = HERE.parent / '2026-12-26-android-mitv-abr-oscillation/media.sha256'
    assert sha(media) == '3d3e61983e28c6d661589138654708b3130eac1cf87ea4896bcf916940bf274e'
    assets = {str(Path(path)): digest for digest, path in
              (line.split(None, 1) for line in media.read_text().splitlines())}
    profile = 'weak-deep-release-v1'
    digest = handoff.load_profiles(PRIOR / 'deep.json')[profile].sha256
    runs = {}
    for folder, capture, build in ((PRIOR, before, 'dashresume'), (HERE, after, 'hdpace')):
        obs = folder / 'observations.jsonl.gz'
        assert sha(obs) == capture['observationsSha256']
        with gzip.open(obs, 'rt') as stream:
            rows = [json.loads(line) for line in stream]
        if folder == HERE:
            assert len(rows) == 1
        row, = [r for r in rows if r['build'] == build and r['case'] == 'deep/dash']
        package = capture['packages'][build]
        for lib in ('libapp.so', 'libflutter.so', 'libyl_player_ffmpeg.so'):
            path = 'lib/arm64-v8a/' + lib
            assert package[path] == before['packages']['dashresume'][path]
        receipt = row['receipt']
        assert receipt['absentBefore'] and receipt['absentAfter'] and receipt['sha'] == package['apk']
        assert row['cleanup']['clean'] and receipt[row['cleanup']['label']] == row['events'][-1]['passed']
        for req in row['requests']:
            assert req['profile'] == profile and req['profileSha256'] == digest
            assert req['runId'] == 'oppo-abr-dash-refill' and req['timelineMode'] == 'first-get'
            if req['bodyBytesWritten']:
                assert req['assetSha256'] == assets[req['asset']]
        runs[build] = recovery(row)
    assert not runs['dashresume']['upgradePassed'] and runs['hdpace']['upgradePassed']
    return dict(captureSha256=sha(HERE / 'capture.json'), runs=runs)


if __name__ == '__main__':
    if replay() != json.loads((HERE / 'results.json').read_text()):
        raise SystemExit('DASH upgrade result mismatch')
    print('Verified recorded baseline and one deep DASH upgrade run.')

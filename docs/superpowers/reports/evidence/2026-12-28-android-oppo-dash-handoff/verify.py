"""Replay only the OPPO DASH runs with outstanding delivery defects."""
from collections import defaultdict
import gzip
import hashlib
import json
from pathlib import Path
import re
import sys

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[4]
PRIOR = HERE.parent / '2026-12-28-android-oppo-refill-tail'
sys.path.insert(0, str(ROOT / 'tool/decoder_probe/android_budget'))
sys.path.insert(0, str(ROOT / 'tool/playback_network'))
from verify_refill import repeated_bytes, summarize
from network_profile import load_profiles

PROFILES = dict(drain='weak-drain-refill-v1', period='weak-period-dip-v1',
                recover='weak-recovery-dip-v1')


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def measure(events, requests):
    result = summarize(events, requests)
    commands = [e['command'] for e in events if 'command' in e and e['rejected'] is None]
    assert commands == ['limit', 'fixLow', 'auto', 'clear']
    init = defaultdict(list)
    tiers = defaultdict(set)
    periods = defaultdict(list)
    for req in requests:
        if not req['bodyBytesWritten']:
            continue
        if '/init-' in req['asset']:
            init[req['asset']].append(req)
        match = re.fullmatch(r'network-period-(\d+)/chunk-([012])-(\d+)[.]m4s', req['asset'])
        if match:
            period, tier, index = map(int, match.groups())
            if tier != 2:
                tiers[period, index].add(tier)
            periods[period].append(req)
    # The fixture's maps fit in a single response. Count overlapping
    # prefixes even if a connection dropped before sending the whole map.
    assert all(req['rangeStart'] == 0 for rows in init.values() for req in rows)
    result['repeatedInitBytes'] = sum(sum(req['bodyBytesWritten'] for req in rows)
                                      - max(req['bodyBytesWritten'] for req in rows) for rows in init.values())
    assert set(tiers) == {(p, i) for p in range(10) for i in range(1, 5)}
    result['repeatedByPeriod'] = {str(p): repeated_bytes(rows) for p, rows in periods.items()
                                  if repeated_bytes(rows)}
    result['crossTierSeconds'] = sorted(p * 4 + i - 1 for (p, i), v in tiers.items() if len(v) > 1)
    assert sum(result['repeatedByPeriod'].values()) == result['repeatedMediaBytes']
    result['deliveryPassed'] = (result['passed'] and result['totalWaitMs'] == 0
                                and result['repeatedMediaBytes'] == 0
                                and result['repeatedInitBytes'] == 0 and not result['crossTierSeconds'])
    return result


def replay():
    if not __debug__:
        raise RuntimeError('Assertions are required')
    capture = json.loads((HERE / 'capture.json').read_text())
    prior = json.loads((PRIOR / 'capture.json').read_text())
    assert sha(PRIOR / 'capture.json') == capture['previousCaptureSha256']
    assert sha(PRIOR / 'observations.jsonl.gz') == prior['observationsSha256']
    assert sha(HERE / 'observations.jsonl.gz') == capture['observationsSha256']
    media = HERE.parent / '2026-12-26-android-mitv-abr-oscillation/media.sha256'
    assert sha(media) == '3d3e61983e28c6d661589138654708b3130eac1cf87ea4896bcf916940bf274e'
    assets = {str(Path(path)): digest for digest, path in
              (line.split(None, 1) for line in media.read_text().splitlines())}
    profiles = load_profiles(ROOT / 'tool/playback_network/android_refill_diagnostics.json')
    profiles.update(load_profiles(HERE / 'deep.json'))
    supplements = dict(buffered='weak-buffered-period-v1', deep='weak-deep-release-v1')
    runs = {}
    extra = {}
    latest = {}
    for directory in (PRIOR, HERE):
        with gzip.open(directory / 'observations.jsonl.gz', 'rt') as stream:
            for line in stream:
                row = json.loads(line)
                build = row['build']
                if directory == PRIOR and (build != 'paired' or not row['case'].endswith('/dash')):
                    continue
                scenario, protocol = row['case'].split('/')
                assert protocol == 'dash'
                package = (prior if directory == PRIOR else capture)['packages'][build]
                for lib in ('libapp.so', 'libflutter.so', 'libyl_player_ffmpeg.so'):
                    path = 'lib/arm64-v8a/' + lib
                    assert package[path] == prior['packages']['paired'][path]
                receipt = row['receipt']
                assert receipt['absentBefore'] and receipt['absentAfter'] and receipt['sha'] == package['apk']
                assert row['cleanup']['clean'] and receipt[row['cleanup']['label']] == row['events'][-1]['passed']
                profile = supplements.get(scenario) or PROFILES[scenario]
                for req in row['requests']:
                    assert req['profile'] == profile and req['profileSha256'] == profiles[profile].sha256
                    assert req['runId'] == 'oppo-abr-dash-refill'
                    if req['bodyBytesWritten']:
                        assert req['assetSha256'] == assets[req['asset']]
                name = build + '/' + scenario
                assert name not in runs
                if scenario in supplements:
                    assert directory == HERE
                    if scenario in extra:
                        assert not runs[extra[scenario]]['deliveryPassed']
                    runs[name] = measure(row['events'], row['requests'])
                    extra[scenario] = name
                else:
                    if directory == HERE:
                        assert not runs[latest[scenario]]['deliveryPassed']
                    runs[name] = measure(row['events'], row['requests'])
                    latest[scenario] = name
    assert set(extra) == set(supplements)
    assert set(latest) == set(PROFILES)
    totals = {}
    for group, names in [('before', ['paired/' + s for s in PROFILES]), ('latest', latest.values())]:
        totals[group] = {key: sum(runs[name][key] for name in names) for key in (
            'deliveryPassed', 'stalls', 'totalWaitMs', 'recoveryWaitMs',
            'repeatedMediaBytes', 'repeatedAudioBytes', 'repeatedInitBytes', 'writtenBytes', 'dropsAfterUpgrade')}
    return dict(captureSha256=sha(HERE / 'capture.json'), runs=runs, latest=latest, supplements=extra, totals=totals)


if __name__ == '__main__':
    actual = replay()
    if actual != json.loads((HERE / 'results.json').read_text()):
        raise SystemExit('Evidence or metrics differ')
    print(json.dumps(actual['totals'], indent=2))

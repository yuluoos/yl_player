"""Check automatic ABR reversals independently in HTTP, player events and samples."""

import re


def transitions(observations):
    """Collapse adjacent equal tiers, even when Period IDs or URIs change."""
    result = []
    for timestamp, tier in observations:
        if not result or result[-1][1] != tier:
            result.append([round(timestamp), tier])
    return result


def measure(case, gate, profile, assets, events, requests):
    protocol, pattern = case.split('-')
    expected = gate['expectedTiers']
    rates = gate['trackBps'][protocol]
    widths = gate['widths']
    recovery = gate['firstSustainedRecoveryMs'][pattern]
    boundaries = [s['atMs'] for s in profile.steps]
    if (case not in gate['cases'] or profile.id != f'abr-brief-{pattern}-v1'
            or profile.sha256 != gate['profiles'][profile.id] or recovery not in boundaries):
        raise ValueError('wrong scenario or profile')
    if not requests or len({r['requestId'] for r in requests}) != len(requests):
        raise ValueError('absent or duplicate requests')
    video = []
    delivered = set()
    pulse = gate['pulsePhaseIndices'][pattern]
    exposure = [0] * len(pulse)
    for r in sorted(requests, key=lambda x: (x['startMs'], x['requestId'])):
        sizes = r['phaseBytesWritten']
        if (r['profileSha256'] != profile.sha256 or r['profile'] != profile.id
                or r['runId'] != 'mitv-abr-' + case or not r['serverTiming']['valid']
                or r['asset'] not in assets or r['assetSha256'] != assets[r['asset']]
                or r['phaseBoundariesMs'] != boundaries or len(sizes) != len(boundaries)
                or not all(type(n) is int and n >= 0 for n in sizes)
                or sum(sizes) != r['bodyBytesWritten']):
            raise ValueError('wrong request identity or byte accounting')
        match = re.fullmatch(r'network-period-([0-9])/chunk-([01])-0000([1-4])\.m4s', r['asset'])
        if not match or r['method'] != 'GET' or r['outcome'] != 'complete':
            continue
        if (r['status'] != 200 or r['rangeStart'] != 0 or
                r['bodyBytesWritten'] != r['rangeEndExclusive'] or not r['bodyBytesWritten']):
            raise ValueError('expected complete, full video objects')
        period, tier, number = map(int, match.groups())
        delivered.add((period, number))
        video.append((r['startMs'], tier))
        for i, index in enumerate(pulse):
            exposure[i] += sizes[index]
    http = transitions(video)
    ingress = 'manifest.mpd' if protocol == 'dash' else 'direct-master.m3u8'
    valid_source = any(r['asset'] == ingress and r['outcome'] == 'complete' for r in requests)
    samples = [e for e in events if 'bufferMs' in e]
    notices = [(e['positionMs'], e['tierEvent']) for e in events if 'tierEvent' in e]
    visible = [(e['positionMs'], e) for e in samples if e['status'] == 'playing' and e['width'] is not None]
    if (not samples or not visible or not notices or sum('passed' in e for e in events) != 1
            or any(b['elapsedMs'] < a['elapsedMs'] for a, b in zip(events, events[1:]))):
        raise ValueError('incomplete or unordered playback log')

    def track(row):
        if row['width'] in widths:
            index = widths.index(row['width'])
            if row['selected'] == [row['width']] and row['rates'] == [rates[index]]:
                return index
        return None

    public = transitions((pos, track(row)) for pos, row in notices)
    sampled = transitions((pos, track(row)) for pos, row in visible)
    mismatches = sum(track(row) is None for _, row in notices + visible)
    last = samples[-1]
    conditions = {
        'probe': events[-1]['passed'] is True,
        'complete': last['status'] == 'completed' and last['positionMs'] >= gate['minimumEndPositionMs'],
        'automatic': all(e['automatic'] is True for e in samples + [row for _, row in notices]),
        'selection': mismatches <= gate['maxSelectionMismatches'],
        'visible': len(visible) >= gate['minimumVisibleSamples'],
        'continuous': all(e['rebuffers'] == gate['maxRebuffers'] and
                          e['rebufferMs'] == gate['maxRebufferMs'] for e in samples),
        'media': valid_source and len(delivered) == 40,
        'pulseCoverage': sum(n > 0 for n in exposure) >= gate['minimumPulsesWithVideoBytes'],
        'response': (any(boundaries[1] <= t < recovery and tier == 0 for t, tier in video)
                     and any(t >= recovery and tier == 1 for t, tier in video)),
    }
    for key, path in [('requests', http), ('notifications', public), ('samples', sampled)]:
        conditions[key] = [tier for _, tier in path] == expected
    return dict(passed=all(conditions.values()), failed=[k for k, ok in conditions.items() if not ok],
                requestStartMs=http, notificationPositionMs=public, samplePositionMs=sampled,
                pulseVideoBytes=exposure, visible=len(visible), mismatches=mismatches,
                audio=all(row['audio'] for _, row in visible),
                pictures=len({row['picture'] for _, row in visible if row['picture'] is not None}),
                rebuffers=last['rebuffers'], waitMs=last['rebufferMs'], endMs=last['positionMs'])

"""Correlate the Release missing-high probe with the owned two-tier DASH fixture."""
import argparse
import json
import re
from pathlib import Path


def summarize(events, requests):
    if (not events or not requests or requests[0]['asset'] != 'manifest.mpd'
            or len({r['runId'] for r in requests}) != 1):
        raise ValueError('expected a single DASH run')
    # Periods 0 and 1 both have a high tier. Period 2 removes it. The first
    # low request for Period 0 must be a return from the missing tier.
    delivered = [set(), set()]
    returning = False
    valid = events[-1].get('passed') is True
    for row in requests:
        match = re.fullmatch(r'network-period-(\d+)/chunk-([01])-\d+[.]m4s', row['asset'])
        if not match:
            continue
        period, tier = map(int, match.groups())
        if period == 0 and tier == 0:
            valid &= 2 in delivered[0]
            returning = True
        valid &= tier == int(not returning and period < 2)
        if row['outcome'] == 'complete' and row['bodyBytesWritten'] > 0:
            delivered[int(returning)].add(period)
    valid &= {0, 1, 2} <= delivered[0] and {0, 1} <= delivered[1]

    pictures = [set() for _ in range(4)]
    fallback = None
    back = False
    previous = -1
    pos = 0
    valid &= [e['command'] for e in events if 'command' in e] == ['conflict', 'cappedSeek']
    for event in events:
        if event.get('command') == 'conflict':
            valid &= event.get('rejected') == 'policy.unsupported' and previous == -1
        if event.get('command') == 'cappedSeek':
            valid &= abs(event['positionMs'] - 1000) <= 300 and fallback is not None
            back = True
        if 'phase' not in event:
            continue
        pos = event['positionMs']
        if pos < 0:
            raise ValueError('negative DASH position')
        phase = 3 if back else min(pos // 4000, 2)
        valid &= phase == event['phase'] and phase >= previous
        previous = phase
        if phase < 2:
            valid &= event['sameHigh'] and not event['automatic']
        elif phase == 2 and event['automatic']:
            valid &= event['reason'] == 'trackUnavailable'
            if fallback is None:
                fallback = pos
        if fallback is not None:
            valid &= event['automatic'] and not event['sameHigh']
        if event['status'] != 'playing':
            continue
        width, bitrate = (640, 700000) if phase < 2 else (320, 350000)
        matches = (event['width'] == width and event['selected'] == [width]
                   and event['bitrate'] == [bitrate])
        if back and pos >= 1500:
            valid &= matches
        if (matches and event['audio'] and event['picture'] is not None
                and (phase < 2 or fallback is not None)
                and (not back or 1000 <= pos < 8000)):
            pictures[phase].add(event['picture'])
    counts = [len(group) for group in pictures]
    valid &= back and min(counts) >= 2 and pos >= 7000
    return dict(passed=valid, firstAutomaticMs=fallback, pictures=counts,
                deliveredPeriods=[sorted(group) for group in delivered])


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('log', type=Path)
    parser.add_argument('requests', type=Path)
    args = parser.parse_args()
    app = [json.loads(line.split('YL_PROFILE=', 1)[1])
           for line in args.log.read_text().splitlines() if 'YL_PROFILE=' in line]
    result = summarize(app, [json.loads(line) for line in args.requests.read_text().splitlines()])
    print(json.dumps(result, sort_keys=True))
    raise SystemExit(0 if result['passed'] else 1)

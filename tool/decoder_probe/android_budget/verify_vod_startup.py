"""Correlate a six-second HLS VOD startup probe with the direct fixture."""
import argparse
import json
from pathlib import Path

from .verify_refill import repeated_bytes


def summarize(events, requests):
    marks = [event for event in events if event.get('stage') == 'vodStartup']
    if len(marks) != 1 or not requests:
        raise ValueError('expected one startup and its request log')
    mark = marks[0]
    master = 'direct-single.m3u8' if mark['scenario'].startswith('single') else 'direct-master.m3u8'
    profile = requests[0]['profile']
    allowed = {'down-and-recover-v1'}
    if mark['scenario'] == 'multiLimited':
        allowed = {'cold-wide-slow-v1'}
    elif mark['scenario'] == 'multiLow':
        allowed.update(('cold-latency-v1', 'cold-wide-v1'))
    if (requests[0]['asset'] != master or profile not in allowed or
            any(r['profile'] != profile or r['endMs'] >= 10_000 for r in requests)):
        raise ValueError('wrong master, profile or startup outside the initial bandwidth phase')
    # Both tracks must reach the media after the first discontinuity.
    assets = {r['asset'] for r in requests if r['bodyBytesWritten'] > 0}
    limited = profile == 'cold-wide-slow-v1'
    crossed = all(f'network-period-1/chunk-{track}-00001.m4s' in assets
                  for track in (0 if limited else 1, 2))
    expected = 320 if limited else 640
    tracks = mark.get('width') == expected and mark.get('selected') == [expected]
    low = {name.replace('/chunk-0-', '/chunk-') for name in assets if '/chunk-0-' in name}
    high = {name.replace('/chunk-1-', '/chunk-') for name in assets if '/chunk-1-' in name}
    overlap = low & high
    if limited:
        tracks &= not high
    elif profile == 'cold-wide-v1':
        # Non-independent HLS may switch by fetching the last queued second
        # in both variants. Detect subsequent downshifts and further overlap.
        boundary = 'network-period-1/chunk-00001.m4s'
        tracks &= ('network-period-0/chunk-00001.m4s' in low and
                   max(low) <= boundary and overlap <= {boundary})
    retries = sum('retry' in event for event in events)
    repeated = repeated_bytes(requests)
    passed = (events[-1].get('passed') is True and tracks and crossed and retries == repeated == 0
              and all(r['outcome'] == 'complete' for r in requests))
    return dict(passed=passed, crossed=crossed, retries=retries, repeatedMediaBytes=repeated,
                crossRenditionSegments=len(overlap))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('log', type=Path)
    parser.add_argument('requests', type=Path)
    args = parser.parse_args()
    events = [json.loads(line.split('YL_PROFILE=', 1)[1])
              for line in args.log.read_text().splitlines() if 'YL_PROFILE=' in line]
    result = summarize(events, [json.loads(line) for line in args.requests.read_text().splitlines()])
    print(json.dumps(result, sort_keys=True))
    raise SystemExit(0 if result['passed'] else 1)

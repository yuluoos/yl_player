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
    if (requests[0]['asset'] != master or
            any(r['profile'] != 'down-and-recover-v1' or r['endMs'] >= 10_000 for r in requests)):
        raise ValueError('wrong master, profile or startup outside the initial bandwidth phase')
    # Both tracks must reach the media after the first discontinuity.
    assets = {r['asset'] for r in requests if r['bodyBytesWritten'] > 0}
    crossed = all(f'network-period-1/chunk-{track}-00001.m4s' in assets for track in (1, 2))
    retries = sum('retry' in event for event in events)
    repeated = repeated_bytes(requests)
    passed = (events[-1].get('passed') is True and crossed and retries == repeated == 0
              and all(r['outcome'] == 'complete' for r in requests))
    return dict(passed=passed, crossed=crossed, retries=retries, repeatedMediaBytes=repeated)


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

"""Check cold HLS startup against one fresh live_fixture.py receipt."""
import argparse
import json
from pathlib import Path


def summarize(events, receipt):
    marks = [e for e in events if e.get('stage') == 'liveStartup']
    if len(marks) != 1 or receipt['protocol'] != 'hls' or not receipt['cleaned']:
        raise ValueError('expected one startup and a closed HLS fixture')
    mark = marks[0]
    stop = mark['request']
    requests = receipt['requests']
    if (not 0 < stop < len(requests) or requests[stop]['path'] != '/live.m3u8'
            or requests[stop]['bytes'] <= 0
            or any(r['id'] != i for i, r in enumerate(requests[:stop + 1]))):
        raise ValueError('missing startup playlist boundary')

    # The fixture always writes TS from offset zero, including on retries.
    # A longer retry adds only the suffix beyond the largest earlier write.
    lengths = {}
    repeated = 0
    for r in requests[:stop]:
        path, size = r['path'], r['bytes']
        if not path.endswith('.ts') or size <= 0:
            continue
        prior = lengths.get(path, 0)
        repeated += min(size, prior)
        lengths[path] = max(prior, size)
    # Platform HTTP may not expose a managed reconnect counter. Only accept
    # that gap with explicit retry observation, never for managed HTTP.
    no_reconnect = mark['reconnects'] == 0 or (
        mark.get('platformHttp') is True and mark['reconnects'] is None
        and mark.get('retryEvents') == 0)
    passed = (bool(lengths) and repeated == 0 and mark['status'] == 'playing'
              and no_reconnect and mark.get('retryEvents', 0) == 0
              and not any('retry' in e for e in events[:events.index(mark)])
              and mark['rebuffers'] == mark['rebufferMs'] == 0)
    return dict(passed=passed, segments=len(lengths), repeatedBytes=repeated,
                startup=mark)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('log', type=Path)
    parser.add_argument('receipt', type=Path)
    args = parser.parse_args()
    events = [json.loads(line.split('YL_PROFILE=', 1)[1])
              for line in args.log.read_text().splitlines() if 'YL_PROFILE=' in line]
    result = summarize(events, json.loads(args.receipt.read_text()))
    print(json.dumps(result, sort_keys=True))
    raise SystemExit(0 if result['passed'] else 1)

"""Correlate a paused HLS VOD probe with the Mi TV composition samples."""
import argparse
import json
from pathlib import Path


def summarize(events, captures):
    stages = [e for e in events if 'stage' in e and e['stage'] != 'waiting']
    targets = [6200, 1250, 3300, 0]
    expected = ['started', 'opening', 'firstPause', 'initial', 'beforeSeeks']
    expected += ['seekPaused', 'seek'] * len(targets) + ['afterSeeks', 'completed']
    if [e['stage'] for e in stages] != expected:
        raise ValueError('expected one complete HLS seek case')
    waiting = [e for e in events if e.get('stage') == 'waiting']
    if not waiting or [c['pixel'] for c in captures] != [e['rgb'] for e in waiting]:
        raise ValueError('unmatched TV samples')
    frames = [e for e in stages if e['stage'] in ('opening', 'initial', 'seek')]
    colors = [0xff0000, 0x00ff00, 0x0000ff, 0xffffff]
    markers = [0, 1, 2, 1, 3, 0]
    valid = [f['marker'] for f in frames] == markers
    last_sample = None
    for event in events:
        if event.get('stage') == 'waiting':
            last_sample = event
        elif event.get('stage') in ('opening', 'initial', 'seek'):
            valid &= last_sample is not None and last_sample['rgb'] == event['rgb']
            last_sample = None
    for frame, marker in zip(frames, markers):
        valid &= all(abs(((frame['rgb'] >> shift) & 255) -
                         ((colors[marker] >> shift) & 255)) <= 40 for shift in (0, 8, 16))
    commands = [e for e in stages if e['stage'] == 'seekPaused']
    for command, frame, target in zip(commands, frames[2:], targets):
        valid &= (command['targetMs'] == target and abs(command['positionMs'] - target) <= 300
                  and abs(frame['positionMs'] - target) <= 300 and frame['waitedMs'] <= 3000)
    first, end = stages[2], stages[-1]
    black = sum(max((c['pixel'] >> shift) & 255 for shift in (0, 8, 16)) <= 16 for c in captures)
    passed = (valid and events[-1].get('passed') is True and black == 0
              and all(e['status'] == 'paused' for e in waiting)
              and frames[0]['positionMs'] < 1000 and end['positionMs'] >= 7900
              and stages[0]['seekable'] and stages[0]['audio']
              and not any('retry' in e for e in events) and end['reconnects'] == 0
              and end['rebuffers'] == first['rebuffers'] and end['rebufferMs'] == first['rebufferMs'])
    return dict(passed=passed, blackSamples=black, samples=len(captures),
                startupWaitMs=first['rebufferMs'], maxSeekSampleMs=max(f['waitedMs'] for f in frames[2:]))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('log', type=Path)
    parser.add_argument('captures', type=Path)
    args = parser.parse_args()
    events = [json.loads(line.split('YL_PROFILE=', 1)[1])
              for line in args.log.read_text().splitlines() if 'YL_PROFILE=' in line]
    result = summarize(events, [json.loads(line) for line in args.captures.read_text().splitlines()])
    print(json.dumps(result, sort_keys=True))
    raise SystemExit(0 if result['passed'] else 1)

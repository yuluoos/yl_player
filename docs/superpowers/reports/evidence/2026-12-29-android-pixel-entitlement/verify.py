"""Offline review of the Pixel entitlement runs. No network or device access."""
from pathlib import Path
import hashlib
import json

HERE = Path(__file__).resolve().parent


def read(path):
    return json.loads(path.read_bytes())


def require(ok, message):
    if not ok:
        raise ValueError(message)


def verify_case(name):
    run = read(HERE / (name + '.json'))
    tail = name == 'tail'
    count = 3 if tail else 7
    media = run['media']
    require(media['distinctWidevineDescriptions'] and media['distinctKids'] == 6 and
            media['rotatedSamples'] == [72] * 5 and media['sampleGroups'] == 5, 'CENC rotation')
    require(run['gets'] == media['marked'] == count + 2 and media['query'] == 1, 'media input')
    rows = run['records']
    require(rows[-1]['passed'] and not rows[-2]['incomplete'] and rows[-2]['omitted'] == 0, 'trace')
    require([r['events'] for r in rows if 'events' in r] == [0] and not run['diagnostics'], 'errors')
    playback = [r for r in rows if r.get('step') in ('playing', 'observe', 'end')]
    require(playback[0]['step'] == 'playing' and playback[-1]['step'] == 'end' and
            playback[-1]['status'] == 'completed' and playback[-1]['pos'] >= 20950, 'playback')
    require(all(r['session'] == playback[0]['session'] and r['protected'] and r['mode'] == 'hardware'
                and r['decoder'].endswith('.secure') and r['error'] is None for r in playback), 'output')
    stopped, = [r for r in rows if r.get('step') == 'stopped']
    require(stopped['session'] is None and not stopped['protected'] and stopped['status'] == 'idle', 'stop')
    timings = [r['timing'] for r in rows if r.get('timing', {}).get('phase') == 'transport']
    require(len(timings) == run['upstream'] == count and
            all(t['outcome'] == 'returned' for t in timings), 'license transport')
    frames, requests, usable = [], [], []
    for line in run['counters']:
        kind, *values = line.split()
        numbers = list(map(int, values))
        if kind == 'clock':
            frames.append(numbers)
        elif kind == 'request':
            require(numbers[:2] == [596, 0], 'joined PSSH length and initial request')
            requests.append(frames[-1][0] if frames else 0)
        elif kind == 'keys':
            require(numbers[0] == numbers[1] > 0, 'system key status')
            usable.append(len(frames))
    require(len(requests) == len(usable) == count and frames[-1][2] == 4, 'system completion')
    usable = [frames[i][0] for i in usable]
    require(all(a[0] <= b[0] and a[1] <= b[1] for a, b in zip(frames, frames[1:])), 'clock')
    if tail:
        require(timings[-1]['endedUs'] - timings[-1]['startedUs'] >= 3100000, 'slow exchange')
    for start in range(12000 if tail else 0, 21000, 3000):
        interval = [count for ms, count, _ in frames if start <= ms < start + 3000]
        require(len(interval) >= 2 and interval[-1] > interval[0], 'rendered progress')
    logs = run['logs']
    require(logs['start'] and logs['end'] and logs['all']['lines'] > 0 and
            all(logs['all'][k] == 0 for k in ('markers', 'credentials', 'origin', 'buffer', 'wire')), 'logs')
    return frames, requests, usable, media['manifest']


def main():
    builds = read(HERE / 'builds.json')
    passed = [result for label, rows in builds['unit'].items() if label != 'dualbefore' for result in rows]
    require(len(set(passed)) == 7 and all(r.endswith(' PASSED') for r in passed), 'targeted tests')
    for root, group in [(HERE, 'evidence'), (HERE.parent, 'inputs')]:
        for file, digest in builds[group].items():
            require(hashlib.sha256((root / file).read_bytes()).hexdigest() == digest, file)
    old, _, _, manifest = verify_case('trial')
    interim, _, _, second = verify_case('next')
    require(interim[-1][1] == 363 and second == manifest, 'intermediate build')
    new, starts, ready, current = verify_case('fixed')
    require(manifest == current, 'same input')
    require(old[-1][1] == 377 and new[-1][1] > old[-1][1], 'frame recovery')
    require(any(ms == 17915 and state == 2 for ms, _, state in new), 'late license reproduced')
    final, requests, usable, fixture = verify_case('tail')
    require(fixture == manifest and requests[-1] < 15000 and usable[-2] < 15000 and usable[-1] < 18000, 'advanced request')
    require(final[-1][1] == 216 and new[-1][1] == 500, 'rendered counts')
    require(all(state != 2 for ms, _, state in final if ms > 12050), 'buffering')
    require(all(a[1] < b[1] for a, b in zip(final, final[1:]) if 12050 < a[0] < 20900), 'flat render samples')
    print('Pixel 21s rendered', old[-1][1], '->', new[-1][1], '9s tail', final[-1][1],
          'last sampled positions before requests', requests)



if __name__ == '__main__':
    main()

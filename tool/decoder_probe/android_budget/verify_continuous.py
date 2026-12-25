"""Validate a continuous AV1 probe against the packets in the served Matroska file."""
import argparse
from bisect import bisect_left, bisect_right
import hashlib
import json
from pathlib import Path
import re
import statistics
import subprocess


def packets(media):
    data = subprocess.check_output([
        'ffprobe', '-v', 'error', '-select_streams', 'v:0', '-show_entries',
        'packet=pts_time', '-of', 'csv=p=0', media,
    ], text=True)
    return [round(float(line) * 1_000_000) for line in data.splitlines()]


def digest(media):
    result = hashlib.sha256()
    with media.open('rb') as source:
        for block in iter(lambda: source.read(1024 * 1024), b''):
            result.update(block)
    return result.hexdigest()


def frames(log):
    return [tuple(map(int, m)) for m in re.findall(
        r'sync t=(\d+) pts=(\d+) head=(\d+)', log)]


def audio_joins(media):
    """Locate the 50-pass fixtures' joins from actual audio packet timing."""
    data = subprocess.check_output([
        'ffprobe', '-v', 'error', '-select_streams', 'a:0', '-show_entries',
        'packet=pts_time,duration_time', '-of', 'json', media,
    ], text=True)
    rows = json.loads(data)['packets']
    joins = []
    for current, following in zip(rows, rows[1:]):
        end_us = round((float(current['pts_time']) + float(current['duration_time'])) * 1_000_000)
        start_us = round(float(following['pts_time']) * 1_000_000)
        if start_us - end_us > 10_000:
            joins.append(start_us)
    if len(joins) != 49:
        raise ValueError('expected 49 audio packet gaps in the repeated fixture')
    return joins


def join_intervals(sync, joins):
    """Count both edges of each join, including a gap straddling the window."""
    pts = [v for _, v, _ in sync]
    if any(b <= a for a, b in zip(pts, pts[1:])):
        raise ValueError('join check requires increasing video PTS')
    intervals = [b[0] - a[0] for a, b in zip(sync, sync[1:])]
    windows = []
    for join in joins:
        if not pts or pts[0] > join - 300_000 or pts[-1] < join + 300_000:
            raise ValueError('incomplete join observation')
        left = max(0, bisect_left(pts, join - 300_000) - 1)
        right = bisect_right(pts, join + 300_000)
        gaps = intervals[left:right]
        windows.append(dict(ptsUs=join, maxIntervalMs=max(gaps),
                            over150ms=sum(gap > 150 for gap in gaps)))
    return windows


def summarize(log, expected):
    rows = [json.loads(line.split('YL_PROFILE=', 1)[1]) for line in log.splitlines()
            if 'YL_PROFILE=' in line]
    sync = frames(log)
    if not rows or rows[-1].get('passed') is not True or 'FATAL EXCEPTION:' in log:
        raise ValueError('probe failed or incomplete')
    if len(expected) != 18000 or [v for _, v, _ in sync] != expected:
        raise ValueError('submitted video timestamps differ from the 50-pass fixture')
    samples = [r for r in rows if 'cpuMs' in r]
    if len(samples) < 110 or samples[-1]['status'] != 'completed':
        raise ValueError('missing playback samples or natural completion')
    first, last = samples[0], samples[-1]
    elapsed = last['ms'] - first['ms']
    cpu = 100 * (last['cpuMs'] - first['cpuMs']) / elapsed
    if any(s.get('thermal') is None for s in samples):
        raise ValueError('thermal status unavailable')
    thermal = max(s['thermal'] for s in samples)
    gaps = [b[0] - a[0] for a, b in zip(sync, sync[1:])]
    skew = [abs(pts - head) / 1000 for _, pts, head in sync]
    speed = (last['positionMs'] - first['positionMs']) / elapsed
    intervals = [(b['positionMs'] - a['positionMs']) / (b['ms'] - a['ms'])
                 for a, b in zip(samples, samples[1:])
                 if a['ms'] >= 5000 and b['status'] == 'playing']
    slow = longest = 0
    for rate in intervals:
        slow = slow + 1 if rate < .9 else 0
        longest = max(slow, longest)
    if not .95 <= speed <= 1.05 or longest >= 3 or min(gaps) < 0:
        raise ValueError('invalid playback pacing')
    if cpu > 60 or thermal != 0:
        raise ValueError('process CPU or thermal limit')
    if any(s['rgb'] is None for s in samples) or len({s['rgb'] for s in samples[1:]}) < 4:
        raise ValueError('incomplete color samples')
    return dict(decoder=rows[0]['decoder'], frames=len(sync), exactPacketPts=True,
                durationMs=rows[0]['durationMs'], elapsedMs=elapsed, positionMs=last['positionMs'],
                speed=round(speed, 5), minIntervalSpeed=round(min(intervals), 4),
                longestSlowRun=longest, samples=len(samples), networkBytes=last['bytes'],
                cpuPercent=round(cpu, 2), maxThermal=thermal,
                peakPssKiB=max(s['pssKiB'] for s in samples),
                p99FrameIntervalMs=statistics.quantiles(gaps, n=100)[98],
                maxFrameIntervalMs=max(gaps), over150ms=sum(v > 150 for v in skew),
                p95AbsSkewMs=round(statistics.quantiles(skew, n=100)[94], 3),
                maxAbsSkewMs=max(skew))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('media', type=Path)
    parser.add_argument('log', type=Path)
    parser.add_argument('--check-joins', action='store_true',
                        help='reject a submission gap over 150 ms at any of the 49 joins')
    args = parser.parse_args()
    log = args.log.read_text()
    result = summarize(log, packets(args.media))
    if args.check_joins:
        windows = join_intervals(frames(log), audio_joins(args.media))
        result.update(joins=len(windows), maxJoinIntervalMs=max(w['maxIntervalMs'] for w in windows),
                      longJoinIntervals=sum(w['over150ms'] for w in windows))
    print(json.dumps(dict(result, mediaSha256=digest(args.media)), indent=2))
    if result.get('longJoinIntervals'):
        raise SystemExit('video submission stalled at audio joins')

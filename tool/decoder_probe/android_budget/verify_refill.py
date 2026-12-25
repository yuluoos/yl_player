"""Measure delivery and visible recovery for the 40 s Android refill probe."""
import argparse
from collections import defaultdict
import json
import re
from pathlib import Path


def repeated_bytes(requests):
    """Count overlapping media payload per asset, including partial responses."""
    ranges = defaultdict(list)
    for row in requests:
        if not row['bodyBytesWritten'] or '/chunk-' not in row['asset']:
            continue
        start = row['rangeStart']
        end = start + row['bodyBytesWritten']
        if not 0 <= start < end <= row['rangeEndExclusive']:
            raise ValueError('invalid media range')
        ranges[row['asset']].append((start, end))
    repeated = 0
    for spans in ranges.values():
        right = 0
        for start, end in sorted(spans):
            repeated += max(0, min(right, end) - start)
            right = max(right, end)
    return repeated


def delivery(requests):
    """Split traffic by actual byte phase, independent of request completion order."""
    # Only the frozen direct HLS / DASH fixture assigns track 0 to low
    # video and track 2 to audio. Older summaries can lack phase data.
    audio, low = [], []
    for row in requests:
        if not row['bodyBytesWritten']:
            continue
        match = re.fullmatch(r'network-period-[0-9]+/chunk-([02])-[0-9]+[.]m4s', row['asset'])
        if match:
            (audio if match[1] == '2' else low).append(row)
    result = dict(repeatedAudioBytes=repeated_bytes(audio), repeatedLowVideoBytes=repeated_bytes(low))
    if not (audio or low) or not any('phaseBytesWritten' in row for row in audio + low):
        return result

    def before(rows, cutoff):
        for row in rows:
            times = row.get('phaseBoundariesMs', [])
            sizes = row.get('phaseBytesWritten', [])
            if (len(times) != len(sizes) or cutoff not in times or times != sorted(set(times))
                    or any(size < 0 for size in sizes) or sum(sizes) != row['bodyBytesWritten']):
                raise ValueError('invalid media phase accounting')
            # A request writes consecutive bytes from its own Range start.
            yield dict(row, bodyBytesWritten=sum(sizes[:times.index(cutoff)]))

    result['repeatedAudioBeforeRecoveryBytes'] = repeated_bytes(before(audio, 24000))
    # Subtract cumulative overlaps so a retry of pre-7 s bytes counts
    # against the weak link even if the first copy arrived at full speed.
    media = [row for row in requests if row['bodyBytesWritten'] and '/chunk-' in row['asset']]
    initial = list(before(media, 7000))
    recovered = list(before(media, 24000))
    repeated = repeated_bytes(recovered) - repeated_bytes(initial)
    result['repeatedMediaDuringWeakBytes'] = repeated
    result['uniqueMediaDuringWeakBytes'] = (
        sum(row['bodyBytesWritten'] for row in recovered)
        - sum(row['bodyBytesWritten'] for row in initial) - repeated)
    for ms in (7000, 11000, 19000, 24000):
        spans = list(before(low, ms))
        result[f'uniqueLowVideoBefore{ms // 1000}Bytes'] = (
            sum(row['bodyBytesWritten'] for row in spans) - repeated_bytes(spans))
    return result


def lowest_after_high(requests):
    """Unique lower-tier refetches after full high segments in the recovery window."""
    # The refill profiles restore bandwidth 24 s after the first GET.
    # An overlapping request or a range response cannot prove a full
    # high segment was already available when the low request began.
    completed = {}
    for row in requests:
        if (row.get('startMs', 0) >= 24000 and row.get('status') == 200
                and row.get('outcome') == 'complete' and row['bodyBytesWritten']
                and re.fullmatch(r'network-period-[0-9]+/chunk-1-[0-9]+[.]m4s', row['asset'])):
            low = row['asset'].replace('/chunk-1-', '/chunk-0-')
            completed[low] = min(row['endMs'], completed.get(low, row['endMs']))
    return sorted({row['asset'] for row in requests if row['bodyBytesWritten']
                   and row['asset'] in completed and row['startMs'] >= completed[row['asset']]})


def summarize(events, requests):
    if (not requests or len({row['profileSha256'] for row in requests}) != 1
            or len({row['requestId'] for row in requests}) != len(requests)):
        raise ValueError('expected a single network run')
    samples = [row for row in events if 'width' in row]
    if not samples or samples[-1]['status'] != 'completed' or samples[-1]['positionMs'] < 39500:
        raise ValueError('incomplete playback')
    if (not isinstance(events[-1].get('passed'), bool) or sum('passed' in r for r in events) != 1
            or sum(r.get('command') == 'clear' and r['rejected'] is None for r in events) != 1):
        raise ValueError('missing probe result or cap removal')
    # Use the same bounds as the Dart probe, even if it failed the earlier
    # picture check and therefore never printed the two refill counters.
    def boundary(phase, at):
        for row in samples:
            if row['phase'] == phase and row['positionMs'] >= at:
                return row
        raise ValueError('missing refill boundary')
    start, end = boundary(1, 4000), boundary(4, 22000)
    if (end['rebuffers'] < start['rebuffers']
            or not 0 <= start['rebufferMs'] <= end['rebufferMs'] <= samples[-1]['rebufferMs']):
        raise ValueError('inconsistent refill counters')
    widths = []
    pictures = set()
    for row in samples:
        width = row['width']
        if (row['phase'] != 5 or row['status'] != 'playing' or not row['automatic']
                or width not in (320, 640) or row['selected'] != [width] or row['picture'] is None):
            continue
        if not widths or widths[-1]['width'] != width:
            widths.append(dict(positionMs=row['positionMs'], width=width))
        if row['positionMs'] >= 32000 and width == 640:
            pictures.add(row['picture'])
    drops = sum(a['width'] > b['width'] for a, b in zip(widths, widths[1:]))
    stable = len(pictures) >= 3 and drops == 0
    stalls = end['rebuffers'] - start['rebuffers']
    # The frozen 40 s fixture has ten four-second Periods. Keep actual
    # requests separate from visible samples (prefetch can run seconds ahead).
    last_video = [row for row in requests if row['bodyBytesWritten'] and
                  re.fullmatch(r'network-period-9/chunk-[01]-[0-9]+\.m4s', row['asset'])]
    return dict(entryPassed=events[-1]['passed'], stableRecovery=stable,
                passed=events[-1]['passed'] and stable and stalls == 0,
                visibleChanges=widths, dropsAfterUpgrade=drops, highPicturesAtEnd=len(pictures),
                stalls=stalls, stallMs=end['rebufferMs'] - start['rebufferMs'],
                waitUntil4Ms=start['rebufferMs'],
                lowestAfterHigh=lowest_after_high(requests),
                lastPeriodVideo=[dict(asset=r['asset'], startMs=round(r['startMs']), written=r['bodyBytesWritten'])
                                 for r in sorted(last_video, key=lambda row: row['startMs'])],
                totalWaitMs=samples[-1]['rebufferMs'], recoveryWaitMs=samples[-1]['rebufferMs'] - end['rebufferMs'],
                writtenBytes=sum(row['bodyBytesWritten'] for row in requests),
                repeatedMediaBytes=repeated_bytes(requests), **delivery(requests))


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

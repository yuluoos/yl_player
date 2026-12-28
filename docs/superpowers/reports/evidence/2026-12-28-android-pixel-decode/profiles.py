"""Derive the shipping profile matrix from prior Android device receipts."""
import json
from pathlib import Path

EVIDENCE = Path(__file__).resolve().parent.parent
DAV1D = 'c2.android.av1-dav1d.decoder'


def require(condition, stage):
    if not condition:
        raise ValueError(stage)


def receipt(path):
    return json.loads((EVIDENCE / ('2026-12-' + path)).read_bytes())


def measured():
    table = {}
    data = receipt('15-android-cph2065/decoder-profiles.json')
    require(data['sampleColumns'] == ['elapsedMs', 'mediaMs', 'seeks', 'processCpuMs', 'pssKiB', 'thermalStatus'],
            'sampling schema')
    for label, entry in [('avc', 'avc-180p24'), ('hdLong', '720p24'), ('fullLong', '1080p24')]:
        run = data['runs'][label]
        samples, terminal = run['samples'], run['terminal']
        require(len(samples) == 120 and max(row[5] for row in samples) == 0, label)
        require(terminal['endMs'] >= 600000 and terminal['code'] is None and terminal['seeks'] > 0, label)
        require(run['decoder'] == ('ffmpeg-h264' if label == 'avc' else DAV1D), label)
        table[entry] = dict(receipt='15-android-cph2065/decoder-profiles.json', case=label,
                            decoder=run['decoder'], endMs=terminal['endMs'], seeks=terminal['seeks'])
    # The initial 180p AV1 admission has short functional checks, not a ten-minute report.
    rows = receipt('15-android-cph2065/playback.json')['av1']['rows']
    by_input = {r['input']: r for r in rows}
    for control in ('required', 'unsupported'):
        require(not by_input[control]['firstFrame'] and by_input[control]['code'] == 'decoder.unavailable', control)
    require(by_input['avc']['mode'] == 'hardware' and by_input['avc']['completed'], 'AVC control')
    rows = [by_input[k] for k in ('file', 'http', 'renamed-file')]
    require(len(rows) == 3 and all(r['decoder'] == DAV1D and r['firstFrame'] and r['completed']
                                   and r['mode'] == 'software' and r['audioSelected'] for r in rows), '180p')
    table['180p24'] = dict(receipt='15-android-cph2065/playback.json', decoder=DAV1D,
                           inputs=[r['input'] for r in rows])
    # A successful film or SD run must match the exact rational rate and matrix under review.
    for study, group, prefix, profiles in [
        ('22-android-av1-720p30', 'timed', 'public', ['720p30']),
        ('23-android-av1-25', 'pal', 'public', ['720p25', '1080p25']),
        ('23-android-av1-fps', 'film-soak', 'public', ['1080p23976']),
        ('23-android-av1-720-fractional', 'soak', 'public', ['720p23976', '720p2997']),
        ('23-android-av1-cpu', 'soak', 'public', ['1080p2997', '1080p30']),
        ('24-android-av1-sd', 'soak', 'managedcap', ['360p30bt601', '480p30bt601']),
        ('24-android-av1-bt709', 'filmtest', 'managedcap', ['360p24bt709', '480p24bt709']),
        ('24-android-av1-sd30', 'soak', 'managedcap', ['360p30bt709', '480p30bt709']),
    ]:
        path = study + '/results.json'
        data = receipt(path)
        cases = (data.get('runs') or data['stages'])[group]['cases']
        for profile in profiles:
            name = prefix + '-' + profile + '-soak'
            result = cases[name]
            end = result.get('final', result)
            require(result['passed'] and end['endMs'] >= 600000 and end['seeks'] > 0, name)
            if 'final' not in result:
                require(result['thermalMax'] == 0 and result['decoder'] == DAV1D, name)
            table[profile] = dict(receipt=path, stage=group, case=name, endMs=end['endMs'], seeks=end['seeks'])
    require(len(table) == 18, 'profile count')
    continuous = receipt('24-android-av1-joins/results.json')['continuous']
    for name in ('fixed-720', 'candidate-1080'):
        trial = continuous[name]
        require(trial['decoder'] == DAV1D and trial['frames'] == 18000 and trial['exactPacketPts']
                and trial['maxThermal'] == 0, name)
    return table


if __name__ == '__main__':
    table = measured()
    require(table == json.loads(Path(__file__).with_name('profiles.json').read_bytes()), 'archive mismatch')
    print('Reviewed', len(table), 'shipping profiles and both continuous AV1 records.')

"""Issue an exact iOS DVD decoder record from two physical-device captures."""
import argparse
import hashlib
import json
import math
import re
import subprocess
from pathlib import Path
from uuid import UUID

FIELDS = ('maxOwnedBytes', 'maxFrames', 'maxPacketBytes', 'maxCpuNs', 'maxDecodeWallNs')
EXPECTED_VIDEO = dict(codec=13, profile=4, bitDepth=8, chroma=420, width=352,
                      height=240, fpsNumerator=30000, fpsDenominator=1001, threads=2,
                      outputPixelFormat=875704438)


def require(value, reason):
    if not value:
        raise ValueError(reason)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def decoder_build(app):
    subprocess.run(['codesign', '--verify', '--deep', '--strict', str(app)], check=True)
    images = [app / 'Frameworks' / (name + '.framework') / name
              for name in ('yl-player-apple', 'YlFFmpegBridge')]
    for image in images:
        platform = subprocess.check_output(['xcrun', 'vtool', '-show-build', str(image)], text=True)
        require(re.search(r'^\s*platform IOS\s*$', platform, re.M), 'expected a physical iOS build')
    return ':'.join(digest(i.read_bytes()) for i in images)


def capture(path, phase, build, expected_limits, protocol):
    raw = path.read_bytes()
    lines = raw.decode().splitlines()

    def records(prefix):
        return [line.split(prefix, 1)[1].strip() for line in lines if prefix in line]

    sessions = records('DVD_SESSION ')
    require(len(sessions) == 1 and sessions[0].startswith(phase + ' '), 'missing fresh ' + phase)
    run = UUID(sessions[0].split()[1])
    keys = [json.loads(row) for row in records('DVD_KEY ')]
    limits = [json.loads(row) for row in records('DVD_LIMITS ')]
    require(len(keys) == 3 and all(k == keys[0] for k in keys), 'decoder identity changed')
    require(len(limits) == 3 and all(v == expected_limits for v in limits), 'unexpected trial limits')
    key = keys[0]
    require(key['decoderBuild'] == build and key['model'] and key['osBuild'], 'unmatched device/build')
    require(all(key[k] == v for k, v in EXPECTED_VIDEO.items()), 'unmeasured video configuration')
    result = records('DVD_TEST_RESULTS ')
    require(len(result) == 1 and result[0].endswith('passed=true') and
            all(s + ': success' in result[0] for s in [
                'DVD ISO local file plays across clips and seeks',
                'DVD ISO HTTP ranges plays across clips and seeks',
                'sustained original MPEG-2 title']), 'public DVD workload failed')
    require(not records('DVD_SOAK_ERROR ') and 'The app terminated with the exit code 0.' in lines,
            'incomplete device capture')

    samples = [s.split() for s in records('DVD_SAMPLE ')]
    require(samples and all(len(s) == 9 and s[-2:] == ['0', 'false'] for s in samples),
            'missing thermal or power evidence')
    rows = [list(map(int, s[:-2])) for s in samples]
    for previous, current in zip(rows, rows[1:]):
        require(0 < current[0] - previous[0] <= 3_000_000_000, 'interrupted device sampling')
        require(all(a <= b for a, b in zip(previous[1:], current[1:])), 'measurement pool changed')
    require(rows[-1][0] - rows[0][0] >= protocol['minimumSeconds'] * 1_000_000_000
            and rows[-1][1] >= protocol['minimumDecodedFrames'], 'missing sustained decode')
    peaks = dict(zip(FIELDS, rows[-1][2:]))
    require(all(0 < peaks[k] <= expected_limits[k] for k in FIELDS), 'resource limit exceeded')

    cycles = [s.split() for s in records('DVD_CYCLE ')]
    require(len(cycles) >= protocol['minimumCycles'] and
            all(int(c[0]) == i and int(c[2]) >= 12000 and c[3:5] == ['FFmpeg', 'MPEG-2']
                for i, c in enumerate(cycles, 1)), 'incomplete DVD title cycles')
    require(int(cycles[-1][1]) >= protocol['minimumSeconds'] * 1000, 'shortened playback')
    return key, peaks, run, digest(raw)


def freeze(peaks, protocol):
    limits = dict(protocol['trialLimits'])
    for field, unit in zip(FIELDS, (65536, 1, 4096, 1000000)):
        limits[field] = min(limits[field], math.ceil(peaks[field] * 1.25 / unit) * unit)
    return limits


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('app', type=Path)
    parser.add_argument('baseline', type=Path)
    parser.add_argument('verification', nargs='?', type=Path,
                        help='omit to print the baseline limits for the independent verification process')
    args = parser.parse_args()
    protocol = json.loads(Path(__file__).with_name('protocol.json').read_text())
    fixture = args.app / 'Frameworks/App.framework/flutter_assets/assets/test_media' / protocol['fixture']
    require(digest(fixture.read_bytes()) == protocol['fixtureSHA256'], 'changed DVD image')
    build = decoder_build(args.app)
    key, peaks, run, baseline_hash = capture(args.baseline, 'baseline', build, protocol['trialLimits'], protocol)
    result = freeze(peaks, protocol)
    if args.verification:
        other, _, independent, verification_hash = capture(args.verification, 'verification', build, result, protocol)
        require(key == other and run != independent and baseline_hash != verification_hash,
                'independent verification required')
        result = dict(schemaVersion=1, key=key, limits=result,
                      baselineSHA256=baseline_hash, verificationSHA256=verification_hash)
    print(json.dumps(result, indent=2, sort_keys=True))


if __name__ == '__main__':
    main()

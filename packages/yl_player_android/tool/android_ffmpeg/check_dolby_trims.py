"""Offline trim tests. Optionally supply the pinned local Sol Levante P5 MP4."""
import argparse
from fractions import Fraction
import gzip
import hashlib
from itertools import islice
import json
from pathlib import Path
import shlex
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
EVIDENCE = ROOT / 'docs/superpowers/reports/evidence'
CM4 = EVIDENCE / '2026-10-29-p07-compressed-cm4'
CM29 = EVIDENCE / '2026-10-29-p07-cm-frame-provenance'
COMMON = ('trim_slope', 'trim_offset', 'trim_power', 'trim_chroma_weight',
          'trim_saturation_gain', 'ms_weight')
SANITIZE = ['-fsanitize=address,undefined', '-fno-sanitize-recover=all', '-fno-omit-frame-pointer']


def run(*args, stdin=None):
    return subprocess.run(args, input=stdin, text=True, stdout=subprocess.PIPE,
                          check=True, timeout=120).stdout


def verify(path, digest):
    hasher = hashlib.sha256()
    with path.open('rb') as f:
        for chunk in iter(lambda: f.read(1048576), b''):
            hasher.update(chunk)
    if hasher.hexdigest() != digest:
        raise ValueError(f'fixture hash mismatch: {path.name}')


def trace(path, limit):
    with gzip.open(path) as f:
        for line in islice(f, limit):
            row = json.loads(line)
            yield row['pts'], [b for b in row['dm_block_state']['blocks'] if b['level'] in (2, 8)]


def compare(output, rows):
    lines = iter(output.splitlines())
    count = absent = blocks = values = 0
    for pts, trims in rows:
        count += 1
        if not trims:
            if next(lines) != f'{pts} absent':
                raise ValueError(f'expected empty controls at {pts}')
            absent += 1
        for block in sorted(trims, key=lambda b: (b['level'], b['target'])):
            payload = block['payload']
            length = payload.get('length', 0)
            codes = [payload[k] for k in COMMON]
            if length >= 12:
                codes.append(payload['target_mid_contrast'])
            if length >= 13:
                codes.append(payload['clip_trim'])
            for minimum, vector in ((19, 'saturation'), (25, 'hue')):
                if length >= minimum:
                    codes.extend(payload[f'{vector}_vector_field{i}'] for i in range(6))
            time, level, key, *fields = next(lines).split()
            if ((int(time), int(level), int(key)) != (pts, block['level'], block['target'])
                    or len(codes) != len(fields)):
                raise ValueError(f'wrong frame, target or optional fields at {pts}')
            # Exact inverse of the centered code transformation. No epsilon.
            for i, field in enumerate(fields):
                code = -1 if field == 'none' else (Fraction(field) + 1) * (2048 if i < 8 else 128)
                if code != codes[i]:
                    raise ValueError(f'wrong code at {pts}, target {key}, field {i}')
            blocks += 1
            values += len(codes)
    if next(lines, None) is not None:
        raise ValueError('extra output')
    return dict(frames=count, absent=absent, targets=blocks, codes=values)


def round_trip(unit, rows):
    distinct = sorted({tuple(b['payload'][k] for k in ('target_max_pq', *COMMON))
                       for _, trims in rows for b in trims if b['level'] == 2})
    if len(distinct) != 154:
        raise ValueError('incomplete Sol Levante code set')
    data = ''.join(' '.join(map(str, row)) + '\n' for row in distinct)
    lines = run(unit, '--l2', stdin=data).splitlines()
    if len(lines) != len(distinct):
        raise ValueError('missing estimates')
    for original, line in zip(distinct, lines):
        lift, gain, gamma, chroma, sat, ms = map(Fraction, line.split())
        offset = lift * (1 + gain / 2)
        controls = (gain - offset, offset, 2 / (1 + gamma / 2) - 2, chroma, sat, ms)
        if tuple(round(2048 * (1 + v)) for v in controls) != original[1:]:
            raise ValueError('trim codes changed on re-encoding')
    return len(lines)


def synthetic(work, flags, transform=None):
    raw = CM4 / 'raw-rpus.bin.gz'
    verify(raw, json.loads((CM4 / 'manifest.json').read_text())[raw.name])
    records = gzip.decompress(raw.read_bytes())
    (work / 'sample.rpus').write_bytes(transform(records) if transform else records)
    run('cc', '-std=c11', '-O2', ROOT / 'tool/dolby_reference/probes/mux_rpu_fixture.c',
        *flags, '-o', work / 'mux')
    run('ffmpeg', '-v', 'error', '-nostdin', '-f', 'lavfi', '-i', 'testsrc2=size=64x48:rate=6',
        '-frames:v', '12', '-an', '-c:v', 'libx265', '-pix_fmt', 'yuv420p10le', '-x265-params',
        'log-level=error:pools=1:frame-threads=1:keyint=6:min-keyint=6:scenecut=0:open-gop=0:bframes=3',
        work / 'base.mp4')
    run(work / 'mux', work / 'base.mp4', work / 'sample.rpus', work / 'cm4.mp4')
    return work / 'cm4.mp4'


def main(work, sol):
    flags = shlex.split(run('pkg-config', '--cflags', '--libs', 'libavformat', 'libavcodec', 'libavutil'))
    unit, probe = work / 'unit', work / 'probe'
    for binary, name in ((unit, 'test'), (probe, 'probe')):
        run('c++', '-std=c++17', '-O1', '-Wall', '-Wextra', '-Werror', *SANITIZE,
            HERE / f'{name}_dolby_trims.cpp', *flags, '-o', binary)
    print(run(unit).strip())
    cm4 = CM4 / 'decoded-trace.jsonl.gz'
    verify(cm4, json.loads((CM4 / 'manifest.json').read_text())[cm4.name])
    print('CM4', compare(run(probe, synthetic(work, flags)), trace(cm4, 12)))
    p5 = CM29 / 'p5-decoded.jsonl.gz'
    verify(p5, next(line.split()[0] for line in (CM29 / 'SHA256SUMS').read_text().splitlines()
                    if line.split()[-1] == p5.name))
    print('Distinct L2 round trips', round_trip(unit, trace(p5, 6314)))
    if sol:
        sources = EVIDENCE / '2026-12-30-android-dv-reference/sources.json'
        verify(sol, json.loads(sources.read_text())['files']['p5.mp4']['sha256'])
        print('P5', compare(run(probe, sol), trace(p5, 121)))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--sol-levante', type=Path)
    with tempfile.TemporaryDirectory() as directory:
        main(Path(directory), parser.parse_args().sol_levante)

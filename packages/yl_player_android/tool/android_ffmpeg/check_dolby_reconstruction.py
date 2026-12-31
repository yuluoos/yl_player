"""Compare the native probe to ffprobe coefficients + planar 10-bit FFmpeg dumps.

Checks arithmetic only. Both sides share the FFmpeg decoder and color model.
The comparison does not provide independent target display feedback.
"""
import json
import math
from bisect import bisect_right
from fractions import Fraction
from pathlib import Path
import struct
import sys

# Float32 rounding and nine significant decimal output digits. Source-linear units.
ABSOLUTE = 1e-8
RELATIVE = 1e-7
FRAMES = (718, 719, 1069, 1070)
HPE_INVERSE = (
    (3.064396767855625, -2.165961226711146, 0.1015574148869036),
    (-0.65613130540261551, 1.7855694129834121, -0.12943951030147041),
    (0.017360633500538487, -0.047244531564539943, 1.0298894699757705),
)


def sample(raw, x, y, location):
    if len(raw) != 1920 * 1080 * 3 or location not in ('left', 'topleft'):
        raise ValueError('expected 1080p planar 4:2:0 and known chroma siting')

    def read(index):
        return struct.unpack_from('<H', raw, 2 * index)[0] / 1024

    def chroma(start):
        u = x / 2
        v = (y - (0.5 if location == 'left' else 0)) / 2
        return sum((1 - abs(u - i)) * (1 - abs(v - j)) *
                   read(start + min(959, i) + 960 * max(0, min(539, j)))
                   for i in (math.floor(u), math.floor(u) + 1)
                   for j in (math.floor(v), math.floor(v) + 1))

    return read(x + 1920 * y), chroma(2073600), chroma(2592000)


def reference(signal, dm):
    limits = [list(map(int, c['pivots'].split())) for c in dm['components']]
    signal = [min(p[-1], max(p[0], code * 1024)) / 1024 for p, code in zip(limits, signal)]

    def curve(channel):
        spec = dm['components'][channel]
        edges = list(map(int, spec['pivots'].split()))[1:-1]
        x = signal[channel]
        piece = spec['pieces'][bisect_right(edges, x * 1024)]
        if piece['mapping_idc'] == 0:
            value = sum(int(coef) * x ** n for n, coef in enumerate(piece['poly_coef'].split()))
        elif piece['mapping_idc'] == 1:
            a, b, c = signal
            terms = (a, b, c, a*b, a*c, b*c, a*b*c)
            coefs = list(map(int, piece['mmr_coef'].split()))
            if len(coefs) != piece['mmr_order'] * 7:
                raise ValueError('invalid MMR length')
            value = piece['mmr_constant'] + sum(
                coef * terms[i % 7] ** (1 + i // 7) for i, coef in enumerate(coefs))
        else:
            raise ValueError('unexpected mapping')
        return min(1, max(0, value / 2 ** dm['coef_log2_denom']))

    def matrix(name):
        values = [float(Fraction(q)) for q in dm[name].split()]
        return [values[i:i+3] for i in (0, 3, 6)]

    def inverse_pq(code):
        p = min(1, max(0, code)) ** (1 / 78.84375)
        return (max(0, p - 0.8359375) / (18.8515625 - 18.6875 * p)) ** (1 / 0.1593017578125)

    adj = [curve(i) - float(Fraction(q)) for i, q in enumerate(dm['ycc_to_rgb_offset'].split())]
    pq = [inverse_pq(sum(a*b for a, b in zip(row, adj))) for row in matrix('ycc_to_rgb_matrix')]
    linear = matrix('rgb_to_lms_matrix')
    return [100 * math.fsum(row[i] * linear[i][j] * pq[j] for i in range(3) for j in range(3))
            for row in HPE_INVERSE]


def check(name, raw_dir, results):
    frames = json.loads((results / f'{name}.json').read_text())['frames']
    lines = iter((results / f'{name}.txt').read_text().splitlines())
    for number in FRAMES:
        frame = frames[number]
        dm, = (s for s in frame['side_data_list'] if s['side_data_type'] == 'Dolby Vision Metadata')
        pts, refresh, blocks, low, high = next(lines).split()
        if (int(pts) != number * 1000 or int(pts) != frame['pts'] or int(blocks) < 2 or
                int(refresh) != dm['scene_refresh_flag'] or not float(low) < float(high)):
            raise ValueError('mismatched frame or metadata')
        raw = (raw_dir / f'{name}-{number}.raw').read_bytes()
        errors, points = [], set()
        peak = name == 'p84' and number == 718
        for _ in range(196 + int(peak)):
            sx, sy, *channels = next(lines).split()
            x, y = int(sx), int(sy)
            if not (0 <= x < 1920 and 0 <= y < 1080) or (x, y) in points or len(channels) != 3:
                raise ValueError('invalid sample grid')
            points.add((x, y))
            expected = reference(sample(raw, x, y, frame['chroma_location']), dm)
            for i, actual in enumerate(map(float, channels)):
                if not math.isclose(actual, expected[i], rel_tol=RELATIVE, abs_tol=ABSOLUTE):
                    raise ValueError((name, number, x, y, i, actual, expected[i]))
                errors.append(abs(actual - expected[i]))
        if peak and (672, 247) not in points:
            raise ValueError('missing out-of-range MMR regression sample')
        print(name, number, refresh, blocks, low, high, f'{max(errors):.4g}',
              f'{math.sqrt(math.fsum(v*v for v in errors) / len(errors)):.4g}')
    if next(lines, None) is not None:
        raise ValueError('unexpected trailing samples')


if __name__ == '__main__':
    print('profile frame refresh dm_blocks min_rgb max_rgb max_abs_error rmse')
    for profile in ('p5', 'p81', 'p84'):
        check(profile, Path(sys.argv[1]), Path(sys.argv[2]))

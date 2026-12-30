"""Recompute candidate timing only from the pinned local files. No network."""
import gzip
import hashlib
import json
import math
from pathlib import Path
import struct
import subprocess
import sys

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[4] / 'tool/dolby_reference'))
from cm29_alignment import TRACE
from reference_timeline import locate_frame, parse_mdf, require, verify_publisher_asset

FILES = json.loads((HERE / 'sources.json').read_bytes())['files']
SOL = [718, 719, 1069, 1070]
SPARKS = [916, 917, 1483, 1484]


def digest(data):
    return hashlib.sha256(data).hexdigest()


def mov_index(folder, key, frames, timescale, delta):
    # Only for the two pinned GPAC MOVs. Video is the first track, no edits.
    tail = (folder / (key + '.tail')).read_bytes()
    header = (folder / (key + '.header')).read_bytes()
    end = 20 + int.from_bytes(header[28:36], 'big')
    require(end == FILES[key + '.tail']['range'][0])
    require(b'elst' not in tail and b'ctts' not in tail)

    def payload(kind):
        i = tail.index(kind)
        return tail[i+4:i-4+struct.unpack_from('>I', tail, i-4)[0]]

    def table(kind, fmt):
        data = payload(kind)
        rows = list(struct.iter_unpack(fmt, data[8:]))
        require(len(rows) == int.from_bytes(data[4:8], 'big'))
        return rows

    require(payload(b'hdlr')[8:12] == b'vide' and payload(b'stsd')[12:16] == b'apch')
    require(payload(b'colr') == b'nclc\x00\x01\x00\x01\x00\x01')
    require(struct.unpack_from('>II', payload(b'mdhd'), 12) == (timescale, frames * delta))
    require(table(b'stts', '>II') == [(frames, delta)])
    chunks = table(b'stsc', '>III')
    sizes = list(struct.iter_unpack('>I', payload(b'stsz')[12:]))
    ranges = []
    k = 0
    for i, (start,) in enumerate(table(b'co64', '>Q'), 1):
        if k+1 < len(chunks) and i == chunks[k+1][0]:
            k += 1
        for _ in range(chunks[k][1]):
            stop = start + sizes[len(ranges)][0]
            require(36 <= start < stop <= end)
            ranges.append([start, stop-1])
            start = stop
    require(len(ranges) == len(sizes) == frames)
    return ranges


def decode(args, data=None):
    return subprocess.check_output(['ffmpeg', '-v', 'error', '-nostdin', '-threads', '3',
                                    *args, '-f', 'rawvideo', '-'], input=data, timeout=150)


def edges(source):
    if isinstance(source, bytes):
        args = ['-f', 'rawvideo', '-pix_fmt', 'yuv420p10le', '-s', '1920x1080', '-i', '-']
        raw = source
    else:
        args = ['-f', 'image2', '-c:v', 'prores'] if source.suffix == '.prores' else []
        args += ['-i', str(source)]
        raw = None
    data = decode([*args, '-filter_threads', '1', '-vf', 'scale=256:135:flags=area,format=gray',
                   '-frames:v', '1'], raw)
    require(len(data) == 256*135)
    return [data[i+n]-data[i] for y in range(1, 134)
            for i in range(256*y+1, 256*y+255) for n in (1, 256)]


def cosine(a, b):
    norm = math.sqrt(sum(x*x for x in a) * sum(y*y for y in b))
    require(norm > 0 and len(a) == len(b))
    return round(sum(x*y for x, y in zip(a, b)) / norm, 7)


def selected(folder, profile):
    select = 'select=' + '+'.join(f'eq(pts\\,{i*1000})' for i in SOL)
    raw = decode(['-i', str(folder / (profile + '.mp4')), '-map', '0:v:0', '-vf', select,
                  '-fps_mode', 'passthrough', '-frames:v', '4', '-pix_fmt', 'yuv420p10le'])
    size = 1920 * 1080 * 3
    require(len(raw) == len(SOL) * size)
    return {i: raw[j*size:(j+1)*size] for j, i in enumerate(SOL)}


def compare(folder):
    for name, item in FILES.items():
        path = folder / name
        require(path.stat().st_size == item['bytes'] and digest(path.read_bytes()) == item['sha256'])
    trace = {r['pts']: r for r in map(json.loads, gzip.open(TRACE)) if r['pts'] in [i*1000 for i in SOL]}
    results = []
    for key, frames, xml, count, scale, delta in [
        ('sol', SOL, 'sol.xml', 6314, 2400, 100),
        ('sdr', SPARKS, 'mdf.xml', 13777, 60000, 1001),
    ]:
        ranges = mov_index(folder, key, count, scale, delta)
        timeline = parse_mdf((folder / xml).read_bytes())
        require(timeline['frame_count'] == count and timeline['rate'][0]*delta == scale*timeline['rate'][1])
        refs = {}
        for i in sorted({j for f in frames for j in (f-1, f, f+1)}):
            name = f'{key}-{i:05}.prores'
            require(FILES[name]['range'] == ranges[i])
            refs[i] = edges(folder / name)
        decoded = {p: selected(folder, p) for p in ('p5', 'p81', 'p84')} if key == 'sol' else {}
        for i in frames:
            row = locate_frame(timeline, i)
            row['title'] = 'Sol Levante' if key == 'sol' else 'Sparks'
            if key == 'sol':
                row['base_sha256'] = {p: digest(batch[i]) for p, batch in decoded.items()}
                require(row['base_sha256']['p5'] == trace[i*1000]['base']['pixels_sha256'])
                row['p5_rpu_sha256'] = trace[i*1000]['rpu_sha256']
                probes = {p: edges(batch[i]) for p, batch in decoded.items()}
            else:
                name = f'sparks-input-{i:05}.exr'
                receipt = verify_publisher_asset(
                    folder / name, FILES[name]['sha256'], (folder / 'checksum.txt').read_bytes(),
                    FILES['checksum.txt']['sha256'],
                    f'sparks_vdm_hdr_p3d65_pq_20161026_01_4096x2160_dovi_4000nit_{i:07}.exr')
                row['publisher_md5'] = receipt['publisher_md5']
                probes = {'exr': edges(folder / name), 'tiff': edges(folder / f'sparks-target-{i:05}.tif')}
                row['exr_tiff'] = cosine(probes['exr'], probes['tiff'])
            row['sdr_neighbors'] = {p: [cosine(v, refs[n]) for n in (i-1, i, i+1)]
                                    for p, v in probes.items()}
            results.append(row)
    return dict(ffmpeg=subprocess.check_output(['ffmpeg', '-version'], text=True).splitlines()[0],
                sources_sha256=digest((HERE / 'sources.json').read_bytes()), frames=results,
                mapping_quality='external_missing', target_generation_verified=False,
                android_capture=False, frozen_tolerance=None)


if __name__ == '__main__':
    print(json.dumps(compare(Path(sys.argv[1]).resolve()), indent=2))

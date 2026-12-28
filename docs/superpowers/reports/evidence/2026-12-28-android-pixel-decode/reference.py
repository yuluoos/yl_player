"""Check BT.709 center markers against the two original, hash-matched input files."""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess

HERE = Path(__file__).resolve().parent


def probe(path):
    metadata = subprocess.check_output([
        'ffprobe', '-v', 'error', '-select_streams', 'v:0', '-show_entries',
        'stream=color_range,color_space,color_primaries,color_transfer,width,height,r_frame_rate,codec_name',
        '-of', 'json', path,
    ])
    stream, = json.loads(metadata)['streams']
    rgb = subprocess.check_output([
        'ffmpeg', '-loglevel', 'error', '-nostdin', '-i', path, '-an', '-vf',
        'fps=1,crop=16:16:(iw-16)/2:(ih-16)/2,scale=in_color_matrix=bt709:in_range=tv:out_range=pc,format=rgb24',
        '-f', 'rawvideo', '-',
    ])
    stride = 16 * 16 * 3
    center = (8 * 16 + 8) * 3
    stream['rgb'] = [rgb[offset:offset+3].hex() for offset in range(center, len(rgb), stride)]
    return stream


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('format_matrix', type=Path)
    args = parser.parse_args()
    files = json.loads((HERE / 'builds.json').read_bytes())['inputs']
    for name, reference in json.loads((HERE / 'colors.json').read_bytes()).items():
        path = args.format_matrix / ('av1-' + name + '.mkv')
        if hashlib.sha256(path.read_bytes()).hexdigest() != files[path.name]:
            raise ValueError('Fixture hash mismatch')
        if probe(path) != reference:
            raise ValueError('Reference mismatch')
        print(name, reference['rgb'])

"""Recheck the exact APK fixtures with FFmpeg, including the two independent tones."""
import argparse
import array
import hashlib
import json
from pathlib import Path
import subprocess
import sys


def measure(path, output):
    metadata = subprocess.check_output([
        'ffprobe', '-v', 'error', '-show_entries',
        'stream=codec_name,profile,width,height,channels,channel_layout,sample_rate,'
        'color_space,pix_fmt,r_frame_rate:format=duration', '-of', 'json', path,
    ])
    data = json.loads(metadata)
    rgb = subprocess.check_output([
        'ffmpeg', '-nostdin', '-threads', '2', '-v', 'error', '-i', path, '-an',
        '-vf', 'fps=1,crop=16:16:(iw-16)/2:(ih-16)/2,format=rgb24', '-f', 'rawvideo', '-',
    ])
    data['rgb'] = [rgb[k:k+3].hex() for k in range((8*16+8)*3, len(rgb), 16*16*3)]
    data['sha256'] = hashlib.sha256(path.read_bytes()).hexdigest()
    if output:
        for index in range(2):
            pcm = array.array('h', subprocess.check_output([
                'ffmpeg', '-v', 'error', '-nostdin', '-i', path, '-map', f'0:a:{index}',
                '-ac', '1', '-ar', '48000', '-f', 's16le', '-',
            ]))
            if sys.byteorder != 'little':
                pcm.byteswap()
            crossings = []
            for segment in range(4):
                start = (segment*4 + 2)*48000
                window = pcm[start:start+48000]
                crossings.append(sum(a <= 0 < b for a, b in zip(window, window[1:])))
            data['streams'][index+1]['positiveZeroCrossings'] = crossings
    return data


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('format_matrix', type=Path)
    folder = parser.parse_args().format_matrix
    for filename, expected in json.loads(Path(__file__).with_name('media.json').read_bytes()).items():
        if measure(folder / filename, filename == 'output.mkv') != expected:
            raise ValueError(filename)
        print(filename, 'OK')

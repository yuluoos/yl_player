"""Remux two passes of the owned RGBW markers into eight-second HLS VOD."""
import argparse
import hashlib
from pathlib import Path
import subprocess

MEDIA = Path(__file__).resolve().parents[2] / 'packages/yl_player/example/assets/test_media/format_matrix'


def prepare(output):
    expected = {name: digest for digest, name in
                (line.split('  ', 1) for line in (MEDIA / 'SHA256SUMS').read_text().splitlines())}
    output.mkdir(parents=True, exist_ok=False)
    for codec, name in [('avc', 'mp4-avc-aac.mp4'), ('hevc', 'mov-hevc-aac.mov')]:
        if hashlib.sha256((MEDIA / name).read_bytes()).hexdigest() != expected[name]:
            raise ValueError(f'unexpected RGBW fixture: {name}')
        subprocess.run([
            'ffmpeg', '-nostdin', '-v', 'error', '-n', '-stream_loop', '1',
            '-i', MEDIA / name, '-map', '0:v:0', '-map', '0:a:0', '-c', 'copy',
            '-f', 'hls', '-hls_time', '1', '-hls_playlist_type', 'vod',
            '-hls_segment_type', 'fmp4', '-hls_fmp4_init_filename', f'{codec}-init.mp4',
            '-hls_segment_filename', f'{codec}-%d.m4s', f'{codec}.m3u8',
        ], check=True, cwd=output)
        manifest = (output / f'{codec}.m3u8').read_text()
        if manifest.count('#EXTINF:') != 8 or '#EXT-X-ENDLIST' not in manifest:
            raise ValueError('expected two four-second RGBW sequences')
    (output / 'SHA256SUMS').write_text(''.join(
        f'{hashlib.sha256(p.read_bytes()).hexdigest()}  ./{p.name}\n'
        for p in sorted(output.iterdir())))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    prepare(parser.parse_args().output)

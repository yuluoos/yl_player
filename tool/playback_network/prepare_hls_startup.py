"""Prepare a separate wide-ladder HLS cold-start diagnostic from owned media."""
import argparse
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
from tempfile import TemporaryDirectory

from prepare_fixture import create


def prepare(output):
    with TemporaryDirectory() as folder:
        root = Path(folder) / 'media'
        receipt = create(root, direct_hls_control=True, single_hls_control=True)
        # Each four-second period repeats with the same parity. Re-encode only
        # the high video, preserving the lower rendition and separate audio.
        for index in range(2):
            period = root / f'network-period-{index}'
            init = period / 'init-1.m4s'
            chunks = sorted(period.glob('chunk-1-*.m4s'))
            source = b''.join(path.read_bytes() for path in [init, *chunks])
            with TemporaryDirectory() as encoded:
                subprocess.run([
                    'ffmpeg', '-nostdin', '-v', 'error', '-i', 'pipe:0', '-an',
                    '-c:v', 'libx264', '-threads', '1', '-preset', 'veryfast',
                    '-profile:v', 'baseline', '-level:v', '3.0', '-b:v', '3400k',
                    '-minrate', '3400k', '-maxrate', '3400k', '-bufsize', '3400k',
                    '-x264-params', 'nal-hrd=cbr:force-cfr=1:scenecut=0:keyint=24:min-keyint=24',
                    '-f', 'dash', '-seg_duration', '1', '-init_seg_name', init.name,
                    '-media_seg_name', 'chunk-1-$Number%05d$.m4s', 'temp.mpd',
                ], cwd=encoded, check=True, input=source)
                files = sorted(Path(encoded).glob('*.m4s'))
                if ([p.name for p in files] != [p.name for p in [*chunks, init]] or
                        'codecs="avc1.42c01e"' not in (Path(encoded) / 'temp.mpd').read_text()):
                    raise ValueError('unexpected high rendition segments or codec')
                for n in range(index, receipt['periodCount'], 2):
                    for path in files:
                        shutil.copyfile(path, root / f'network-period-{n}' / path.name)
        for name in ('direct-master.m3u8', 'direct-single.m3u8', 'manifest.mpd'):
            path = root / name
            original = path.read_bytes()
            updated = original.replace(b'BANDWIDTH=764000', b'BANDWIDTH=3464000').replace(
                b'bandwidth="700000"', b'bandwidth="3400000"')
            if updated == original:
                raise ValueError('unexpected source bandwidth declaration')
            path.write_bytes(updated)
        sums = root / 'SHA256SUMS'
        sums.write_text(''.join(
            f'{hashlib.sha256(p.read_bytes()).hexdigest()}  ./{p.relative_to(root)}\n'
            for p in sorted(root.rglob('*')) if p.is_file() and p != sums))
        shutil.copytree(root, output)
        return dict(receipt, inventorySha256=hashlib.sha256(sums.read_bytes()).hexdigest(),
                    manifestSha256=hashlib.sha256((root / 'manifest.mpd').read_bytes()).hexdigest())


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    print(json.dumps(prepare(parser.parse_args().output), sort_keys=True))

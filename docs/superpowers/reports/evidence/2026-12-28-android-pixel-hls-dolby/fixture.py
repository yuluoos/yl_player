"""Build the HEVC Main10 PQ ladder from the existing local deterministic ABR fixture."""
import hashlib
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def build(original, root):
    root.mkdir()
    for name in ('direct-0.m3u8', 'direct-1.m3u8', 'direct-2.m3u8'):
        shutil.copyfile(original / name, root / name)
    for i in range(10):
        period = root / f'network-period-{i}'
        period.mkdir()
        for path in (original / period.name).glob('*-2*.m4s'):
            shutil.copyfile(path, period / path.name)
    with tempfile.TemporaryDirectory() as tmp:
        for tier, (size, rate) in enumerate([('320x180', 240), ('640x360', 485)]):
            subprocess.run([
                'ffmpeg', '-v', 'error', '-f', 'lavfi', '-i', f'testsrc2=s={size}:r=24:d=4',
                '-vf', 'format=yuv420p10le,setparams=color_primaries=bt2020:color_trc=smpte2084:colorspace=bt2020nc', '-pix_fmt', 'yuv420p10le', '-color_primaries', 'bt2020', '-color_trc', 'smpte2084',
                '-colorspace', 'bt2020nc', '-c:v', 'libx265', '-tag:v', 'hvc1', '-preset', 'fast',
                '-x265-params', 'colorprim=9:transfer=16:colormatrix=9:pools=none:frame-threads=1:wpp=0:log-level=error:keyint=24:min-keyint=24:'
                'scenecut=0:open-gop=0:bframes=0:info=0', '-b:v', f'{rate}k', '-maxrate', f'{rate}k',
                '-bufsize', f'{rate}k', '-f', 'dash', '-seg_duration', '1',
                '-init_seg_name', f'init-{tier}.m4s', '-media_seg_name', f'chunk-{tier}-$Number%05d$.m4s',
                f'tier{tier}.mpd'], cwd=tmp, check=True)
        for i in range(10):
            for path in Path(tmp).glob('*.m4s'):
                shutil.copyfile(path, root / f'network-period-{i}' / path.name)
    # Negative controls use a copy, not a licensed Dolby stream. Even requesting
    # one of these playlists is a failure, regardless of the decoder outcome.
    for name in ('dv5', 'dv8'):
        shutil.copyfile(root / 'direct-0.m3u8', root / f'{name}.m3u8')
    master = (Path(__file__).parent / 'master.m3u8').read_bytes()
    (root / 'direct-master.m3u8').write_bytes(master)
    inventory = ''.join(f'{digest(p)}  ./{p.relative_to(root)}\n'
                        for p in sorted(root.rglob('*')) if p.is_file())
    (root / 'SHA256SUMS').write_text(inventory)


if __name__ == '__main__':
    build(*map(Path, sys.argv[1:]))

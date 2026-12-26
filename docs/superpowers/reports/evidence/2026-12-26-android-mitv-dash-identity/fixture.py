"""Build four static DASH Periods with the same video ID and resolution."""
import hashlib
from pathlib import Path
import subprocess
import sys
import xml.etree.ElementTree as ET

NS = 'urn:mpeg:dash:schema:mpd:2011'
ET.register_namespace('', NS)
ET.register_namespace('xsi', 'http://www.w3.org/2001/XMLSchema-instance')


def build(root):
    root.mkdir()
    mpd = None
    for i, (codec, rate) in enumerate([('avc', 700), ('hevc', 700), ('hevc', 520), ('avc', 700)]):
        folder = root / f'part-{i}'
        folder.mkdir()
        args = ['-c:v', 'libx264', '-profile:v', 'baseline'] if codec == 'avc' else [
            '-c:v', 'libx265', '-tag:v', 'hvc1', '-x265-params', 'pools=2:log-level=error:scenecut=0']
        subprocess.run(['ffmpeg', '-hide_banner', '-loglevel', 'error', '-f', 'lavfi', '-i',
                        'testsrc2=size=640x360:rate=24', '-f', 'lavfi', '-i', 'anullsrc=r=48000:cl=mono',
                        '-t', '4', '-map', '0:v', '-map', '1:a', *args, '-preset', 'fast', '-threads', '2',
                        '-b:v', f'{rate}k', '-g', '24', '-bf', '0', '-sc_threshold', '0', '-pix_fmt', 'yuv420p',
                        '-c:a', 'aac', '-b:a', '64k', '-f', 'dash', '-seg_duration', '1', '-use_template', '1',
                        '-use_timeline', '1', '-init_seg_name', 'init-$RepresentationID$.m4s',
                        '-media_seg_name', 'chunk-$RepresentationID$-$Number%05d$.m4s', 'index.mpd'],
                       cwd=folder, check=True)
        doc = ET.parse(folder / 'index.mpd').getroot()
        period = doc.find(f'{{{NS}}}Period')
        period.attrib.update(id=str(i), start=f'PT{4*i}S', duration='PT4S')
        base = ET.Element(f'{{{NS}}}BaseURL')
        base.text = folder.name + '/'
        period.insert(0, base)
        if mpd is None:
            mpd = doc
            mpd.set('mediaPresentationDuration', 'PT16S')
        else:
            mpd.append(period)
        (folder / 'index.mpd').unlink()
    ET.indent(mpd)
    ET.ElementTree(mpd).write(root / 'manifest.mpd', encoding='utf-8', xml_declaration=True)
    rows = [f'{hashlib.sha256(p.read_bytes()).hexdigest()}  ./{p.relative_to(root)}\n'
            for p in sorted(root.rglob('*')) if p.is_file()]
    (root / 'SHA256SUMS').write_text(''.join(rows))


if __name__ == '__main__':
    build(Path(sys.argv[1]).resolve())

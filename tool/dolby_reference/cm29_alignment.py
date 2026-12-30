"""Offline MDF 2.0.5 to decoded P5 RPU comparison for the Sol Levante 100-nit trim.

Only the observed CM 2.9 input subset is accepted. These are metadata codes,
not rendered pixels. Never promote this result to a target-display reference.
"""
from collections import Counter
from fractions import Fraction
import gzip
import hashlib
import json
from pathlib import Path
import sys
import xml.etree.ElementTree as ET

from reference_timeline import ReferenceError, one, parse_mdf, require, uint

HERE = Path(__file__).resolve().parent
TRACE = (HERE.parents[1] / 'docs/superpowers/reports/evidence' /
         '2026-10-29-p07-cm-frame-provenance/p5-decoded.jsonl.gz')
FIELDS = ('trim_slope', 'trim_offset', 'trim_power', 'trim_chroma_weight',
          'trim_saturation_gain', 'ms_weight')


def codes(node):
    # Exact decimal arithmetic for the published normalized XML values.
    # See dovi_tool dolby_vision/src/xml/parser.rs and blocks/level1.rs.
    low, high = node.findall('./PluginNode/DolbyEDR')
    require(low.get('level') == '1' and high.get('level') == '2')
    require(one(high, 'TID').text == '1')
    l1 = list(map(Fraction, one(low, 'ImageCharacter').text.split(',')))
    require(len(l1) == 3 and all(0 <= v <= 1 for v in l1))
    dark, avg, peak = [int(v * 4095 + Fraction(1, 2)) for v in l1]
    peak = max(2081, peak)
    trim = list(map(Fraction, one(high, 'Trim').text.split(',')))
    require(len(trim) == 9 and not any(trim[:3]) and all(-1 <= x <= 1 for x in trim))
    lift, gain, gamma, chroma, saturation, ms = trim[3:]
    offset = lift * (1 + gain / 2)
    values = (gain - offset, offset, -gamma / (1 + gamma / 2), chroma, saturation, ms)
    require(all(-1 <= x <= 1 for x in values))
    quantized = [min(4095, int((1 + x) * 2048 + Fraction(1, 2))) for x in values]
    return {
        1: dict(min_pq=min(12, dark), avg_pq=max(819, min(peak - 1, avg)), max_pq=peak),
        2: dict(zip(FIELDS, quantized), target_max_pq=2081),
    }


def expected(xml):
    timeline = parse_mdf(xml)
    require(timeline['rate'] == [24, 1] and len(timeline['targets']) == 1)
    target, = timeline['targets']
    require(target['id'] == '1' and target['peak_brightness'] == '100')
    shots = ET.fromstring(xml).findall('./Outputs/Output/Video/Track/Shot')
    for shot, span in zip(shots, timeline['shots']):
        length = span['end'] - span['start']
        default = codes(shot)
        frames = {}
        for child in shot.findall('Frame'):
            offset = uint(one(child, 'EditOffset').text)
            require(offset < length and offset not in frames)
            frames[offset] = codes(child)
        # No guess about inheritance for sparse frame records.
        require(not frames or len(frames) == length)
        for offset in range(length):
            yield span['start'] + offset, offset == 0, bool(frames), frames.get(offset, default)


def compare(xml, records):
    """Use presentation timestamps, never decode indices, including at cuts."""
    entries = iter(records)
    counts = Counter()
    trims = set()
    for frame, cut, override, wanted in expected(xml):
        row = next(entries, None)
        require(row is not None and row['pts'] == row['base']['pts'] == frame * 1000)
        require(row['profile'] == 5 and row['cm'] == ['2.9'])
        blocks = [b for b in row['dm_block_state']['blocks'] if b['level'] in (1, 2)]
        require(sorted(b['level'] for b in blocks) == [1, 2])
        got = {b['level']: b['payload'] for b in blocks}
        counts['frames'] += 1
        counts['frame_overrides'] += int(override)
        counts['shot_starts'] += int(cut)
        counts['scene_mismatches'] += int(row['dm_color_state']['scene_refresh_flag'] != int(cut))
        for level in (1, 2):
            counts[f'l{level}_mismatches'] += int(got[level] != wanted[level])
        trims.add(tuple(wanted[2].values()))
    require(next(entries, None) is None)
    return dict(counts, distinct_l2_codes=len(trims), mapping_quality='external_missing')


def audit(path):
    assets = json.loads((HERE / 'public-resources.json').read_bytes())['assets']
    asset, = [a for a in assets if a['file'] == 'sollevante-metadata.xml']
    require(path.stat().st_size == asset['bytes'])
    xml = path.read_bytes()
    require(hashlib.sha256(xml).hexdigest() == asset['sha256'])
    trace = TRACE.with_suffix('').with_suffix('.json')
    info = json.loads(trace.read_bytes())
    require(info['time_base'] == '1/24000')
    require(info['media_sha256'] == json.loads((HERE / 'sample-observation.json').read_bytes())['sha256'])
    raw = gzip.decompress(TRACE.read_bytes())
    require(hashlib.sha256(raw).hexdigest() == info['trace_sha256'])
    return dict(compare(xml, map(json.loads, raw.splitlines())), xml_sha256=asset['sha256'],
                video_sha256=info['media_sha256'], trace_sha256=info['trace_sha256'])


if __name__ == '__main__':
    try:
        result = audit(Path(sys.argv[1]))
    except (OSError, ValueError, KeyError, IndexError, TypeError, ReferenceError):
        sys.exit('Invalid CM 2.9 source or trace')
    print(json.dumps(result, indent=2))
    sys.exit(int(any(v for k, v in result.items() if k.endswith('_mismatches'))))

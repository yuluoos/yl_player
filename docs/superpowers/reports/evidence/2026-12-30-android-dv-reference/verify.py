"""Offline receipt checks without raw media or a device. Does not grade pixels."""
import gzip
import json
from fractions import Fraction
from compare_cuts import HERE, FILES, TRACE, SPARKS, SOL, digest
from reference_timeline import require


def verify():
    cuts = json.loads((HERE / 'cuts.json').read_bytes())
    codes = json.loads((HERE / 'cm29.json').read_bytes())
    require(cuts['sources_sha256'] == digest((HERE / 'sources.json').read_bytes()))
    require(cuts['mapping_quality'] == codes['mapping_quality'] == 'external_missing')
    require(cuts['target_generation_verified'] is False and cuts['android_capture'] is False)
    require(cuts['frozen_tolerance'] is None)
    require(codes['xml_sha256'] == FILES['sol.xml']['sha256'])
    require(codes['video_sha256'] == FILES['p5.mp4']['sha256'])
    require(codes['distinct_l2_codes'] == 154 and codes['frame_overrides'] == 338)
    require(all(codes[k + '_mismatches'] == 0 for k in ('scene', 'l1', 'l2')))
    raw = gzip.decompress(TRACE.read_bytes())
    require(codes['trace_sha256'] == digest(raw))
    decoded = list(map(json.loads, raw.splitlines()))
    require(codes['frames'] == len(decoded) == 6314)
    require(codes['shot_starts'] == sum(r['dm_color_state']['scene_refresh_flag'] for r in decoded) == 72)
    rows = cuts['frames']
    require([row['frame_index'] for row in rows] == SOL + SPARKS)
    margins = []
    for j, row in enumerate(rows):
        i = row['frame_index']
        sol = j < len(SOL)
        require(row['cross_sequence_alignment_verified'] is False)
        require(Fraction(*row['time']) == i * (Fraction(1, 24) if sol else Fraction(1001, 60000)))
        if j % 2:
            require(row['shot_index'] == rows[j-1]['shot_index']+1 and row['shot_frame_offset'] == 0)
        if sol:
            require(row['title'] == 'Sol Levante' and decoded[i]['pts'] == i*1000)
            require(row['p5_rpu_sha256'] == decoded[i]['rpu_sha256'])
            require(row['base_sha256']['p5'] == decoded[i]['base']['pixels_sha256'])
            require(set(row['sdr_neighbors']) == {'p5', 'p81', 'p84'})
        else:
            require(row['title'] == 'Sparks' and set(row['sdr_neighbors']) == {'exr', 'tiff'})
            require(row['signalled_trim_targets'] == ['1', '27', '48'])
        for previous, same, following in row['sdr_neighbors'].values():
            require(-1 <= min(previous, following) <= max(previous, following) < same <= 1)
            margins.append(same - max(previous, following))
    require(len(margins) == 20)
    print('P5 L1/L2 and shot record verified. 20 local maxima, minimum margin', round(min(margins), 7))
    print('CAP-DV-MAP remains external_missing.')


if __name__ == '__main__':
    verify()

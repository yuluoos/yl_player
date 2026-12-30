"""Focused tests for the CM 2.9 source comparison, without media or network."""
import unittest

from cm29_alignment import ReferenceError, compare


def metadata(lift='0', gain='0', gamma='0'):
    return f'''<PluginNode>
      <DolbyEDR level="1"><ImageCharacter>0.4,0.5,0.8</ImageCharacter></DolbyEDR>
      <DolbyEDR level="2"><TID>1</TID><Trim>0,0,0,{lift},{gain},{gamma},0,0,0</Trim></DolbyEDR>
    </PluginNode>'''


def fixture():
    return f'''<DolbyLabsMDF version="2.0.5"><Outputs><Output><Video><Track>
      <Rate><n>24</n><d>1</d></Rate>
      <PluginNode><DolbyEDR><Characteristics><TargetDisplay><ID>1</ID>
      <PeakBrightness>100</PeakBrightness></TargetDisplay></Characteristics></DolbyEDR></PluginNode>
      <Shot><Record><In>0</In><Duration>2</Duration></Record>{metadata()}
      <Frame><EditOffset>1</EditOffset>{metadata('0.5','0.25','0.5')}</Frame>
      <Frame><EditOffset>0</EditOffset>{metadata()}</Frame></Shot>
    </Track></Video></Output></Outputs></DolbyLabsMDF>'''.encode()


def samples():
    result = []
    for i in range(2):
        trim = dict(trim_slope=[2048, 1408][i], trim_offset=[2048, 3200][i],
                    trim_power=[2048, 1229][i], trim_chroma_weight=2048,
                    trim_saturation_gain=2048, ms_weight=2048, target_max_pq=2081)
        result.append(dict(pts=i*1000, base=dict(pts=i*1000), profile=5, cm=['2.9'],
                           dm_color_state=dict(scene_refresh_flag=1-i),
                           dm_block_state=dict(blocks=[
                               dict(level=1, payload=dict(min_pq=12, avg_pq=2048, max_pq=3276)),
                               dict(level=2, payload=trim)])))
    return result


class Cm29AlignmentTests(unittest.TestCase):
    def test_override_by_edit_offset_and_clamping(self):
        self.assertEqual(compare(fixture(), samples()), dict(
            frames=2, shot_starts=1, frame_overrides=2, distinct_l2_codes=2,
            l1_mismatches=0, l2_mismatches=0, scene_mismatches=0,
            mapping_quality='external_missing'))

    def test_preserves_each_kind_of_mismatch(self):
        rows = samples()
        rows[0]['dm_color_state']['scene_refresh_flag'] = 0
        rows[1]['dm_block_state']['blocks'][0]['payload']['avg_pq'] += 1
        rows[0]['dm_block_state']['blocks'][1]['payload']['trim_offset'] -= 1
        result = compare(fixture(), rows)
        for kind in ('l1', 'l2', 'scene'):
            self.assertEqual(result[kind + '_mismatches'], 1)

    def test_incomplete_duplicate_or_nonmatching_trace(self):
        rows = samples()
        for invalid in (rows[:1], rows + rows, rows[::-1]):
            with self.assertRaises(ReferenceError):
                compare(fixture(), invalid)
        rows[0]['base']['pts'] += 1
        with self.assertRaises(ReferenceError):
            compare(fixture(), rows)
        rows = samples()
        rows[0]['dm_block_state']['blocks'].append(rows[0]['dm_block_state']['blocks'][0])
        with self.assertRaises(ReferenceError):
            compare(fixture(), rows)

    def test_ambiguous_xml_or_target_cannot_be_imputed(self):
        for xml in (fixture().replace(b'Offset>1', b'Offset>0'),
                    fixture().replace(b'<TID>1', b'<TID>2'),
                    fixture().replace(b'<Duration>2', b'<Duration>3')):
            with self.assertRaises(ReferenceError):
                compare(xml, samples())

import struct
import unittest

from android_budget.tv_composition import HEIGHT, STRIDE, WIDTH, measure


class TvCompositionTest(unittest.TestCase):
    @staticmethod
    def sample():
        header = struct.pack('<4I', WIDTH, HEIGHT, 1, 0)
        return bytearray(header + bytes(2 * STRIDE) + b'FOCUSED')

    def test_center_pixel_and_motion_have_distinct_meanings(self):
        data = self.sample()
        center = 16 + STRIDE + STRIDE // 2
        data[center:center + 4] = bytes.fromhex('12abcdef')
        result = measure(data)
        self.assertEqual(result['pixel'], 0x12abcd)
        data[16 + STRIDE] = 1
        self.assertEqual(measure(data), result)
        data[center - 4] = 1
        self.assertNotEqual(measure(data)['picture'], result['picture'])
        self.assertEqual(measure(data)['pixel'], result['pixel'])

    def test_focus_layout_and_incomplete_header_fail_closed(self):
        data = self.sample()
        for sample in (data[:-7], data[:-7] + b'INVALID', data[:8] + data[16:],
                       bytes(12) + data[12:], data[:8] + bytes(4) + data[12:]):
            with self.assertRaisesRegex(ValueError, 'layout or focus'):
                measure(sample)

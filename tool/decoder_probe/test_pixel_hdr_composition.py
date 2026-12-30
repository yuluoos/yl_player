import struct
import unittest

from android_budget.pixel_hdr_composition import (
    HEIGHT, STRIDE, TEXT_ROWS, WIDTH, classify, decode,
)


def capture(frame, wide):
    data = bytearray(b'1798605446459000000\n' + struct.pack('<4I', WIDTH, HEIGHT, 1, 0))
    data.extend(bytes(STRIDE * (TEXT_ROWS + 1)))
    code = 0xA000 | frame
    for i in range(16):
        base = 36 + 4 * (22 + i * 45) + 1
        data[base] = 200 if code & (1 << (15 - i)) else 0
        data[base + 4 * 720] = 200 - data[base]
    for x in (530, 910) if wide else (706, 733):
        data[36 + 2 * STRIDE + 4 * x + 2] = 255
    data.extend(b'1798605446659000000\nFOCUSED')
    return data


class PixelHdrTest(unittest.TestCase):
    def test_first_read_is_checked_and_never_sorted_or_skipped(self):
        with self.assertRaisesRegex(ValueError, '37 -> 29'):
            classify([decode(capture(37, True)), decode(capture(29, False))])

    def test_late_first_frame_and_early_last_frame_are_distinct(self):
        rows = [decode(capture(n, wide)) for n, wide in [
            (25, True), (26, True), (31, True), (32, True),
        ]]
        result = classify(rows)
        self.assertEqual(result[0], [1, 1])
        self.assertEqual(result[5], [1, 1])

    def test_incomplete_capture_lost_focus_and_damaged_marker(self):
        data = capture(32, True)
        for bad in (data[:-1], data[:-7] + b'INVALID', data[:20] + bytes(16) + data[36:]):
            with self.assertRaises(ValueError):
                decode(bad)
        data[36:36 + STRIDE] = bytes(STRIDE)
        with self.assertRaisesRegex(ValueError, 'marker'):
            decode(data)

import json
import unittest
from unittest.mock import patch

from android_budget.verify_continuous import audio_joins, join_intervals, summarize


class ContinuousTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.pts = [round(i * 1_000_000 / 30) for i in range(18000)]
        cls.sync = '\n'.join(f'sync t={v // 1000} pts={v} head={v}' for v in cls.pts)

    @staticmethod
    def samples():
        return [dict(ms=i * 5000, positionMs=i * 5000, cpuMs=i * 2500,
                     status='playing' if i < 120 else 'completed',
                     rgb=i % 4, thermal=0, pssKiB=1000, bytes=i)
                for i in range(121)]

    def log(self, samples, sync=None):
        rows = [dict(durationMs=600000, decoder='test'), *samples, dict(passed=True)]
        return (self.sync if sync is None else sync) + '\n' + '\n'.join(
            'YL_PROFILE=' + json.dumps(row) for row in rows)

    def test_exact_pts_and_cpu(self):
        result = summarize(self.log(self.samples()), self.pts)
        self.assertEqual(result['cpuPercent'], 50)
        self.assertEqual(result['frames'], 18000)
        self.assertEqual(result['p95AbsSkewMs'], 0)

    def test_replaced_packet_fails_even_if_total_is_correct(self):
        log = self.log(self.samples(), self.sync.replace('pts=0 ', 'pts=1 ', 1))
        with self.assertRaisesRegex(ValueError, 'timestamps'):
            summarize(log, self.pts)

    def test_sustained_slowdown_even_if_end_catches_up(self):
        samples = self.samples()
        for i in range(3):
            samples[i + 2]['positionMs'] -= 1000 * (i + 1)
        with self.assertRaisesRegex(ValueError, 'pacing'):
            summarize(self.log(samples), self.pts)

    def test_cpu_and_thermal(self):
        for field, value in [('cpuMs', 361000), ('thermal', 1)]:
            with self.subTest(field=field):
                samples = self.samples()
                samples[-1][field] = value
                with self.assertRaisesRegex(ValueError, 'limit'):
                    summarize(self.log(samples), self.pts)

    def test_missing_completion(self):
        with self.assertRaisesRegex(ValueError, 'completion'):
            summarize(self.log(self.samples()[:-1]), self.pts)

    def test_unknown_thermal_status_cannot_qualify_a_decoder(self):
        samples = self.samples()
        samples[10]['thermal'] = None
        with self.assertRaisesRegex(ValueError, 'thermal'):
            summarize(self.log(samples), self.pts)

    def test_join_counts_stalls_on_both_sides_and_keeps_150ms_boundary(self):
        # Wall time freezes can be invisible in a complete PTS sequence.
        sync = [(0, 0, 0), (151, 220000, 0), (301, 500000, 0),
                (401, 790000, 0), (825, 830000, 0), (1250, 900000, 0)]
        self.assertEqual(join_intervals(sync, [500000]), [
            dict(ptsUs=500000, maxIntervalMs=424, over150ms=2)])

    def test_join_cannot_pass_without_both_sides_of_window(self):
        with self.assertRaisesRegex(ValueError, 'incomplete join'):
            join_intervals([(0, 0, 0), (35, 33000, 0)], [300000])

    @patch('android_budget.verify_continuous.subprocess.check_output')
    def test_audio_joins_ignore_10ms_gaps_and_require_all_49(self, probe):
        packets = [dict(pts_time=str(i + offset), duration_time='0.020')
                   for i in range(50) for offset in (0, .030)]
        probe.return_value = json.dumps(dict(packets=packets))
        self.assertEqual(audio_joins('test.mkv'), [i * 1_000_000 for i in range(1, 50)])
        probe.return_value = json.dumps(dict(packets=packets[:-2]))
        with self.assertRaisesRegex(ValueError, '49 audio'):
            audio_joins('test.mkv')

    def test_join_rejects_a_pts_reset(self):
        with self.assertRaisesRegex(ValueError, 'increasing'):
            join_intervals([(0, 0, 0), (50, 500000, 0), (70, 0, 0), (90, 990000, 0)], [500000])

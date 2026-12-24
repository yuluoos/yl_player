import json
import unittest

from android_budget.verify_continuous import summarize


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

import unittest

from android_budget.verify_refill import repeated_bytes, summarize


class RefillTest(unittest.TestCase):
    def setUp(self):
        self.rows = [
            dict(width=320, positionMs=4100, phase=1, rebuffers=1, rebufferMs=900),
            dict(width=320, positionMs=22030, phase=4, rebuffers=1, rebufferMs=900),
            dict(command='clear', rejected=None),
        ]
        for index in range(3):
            self.rows.append(dict(width=640, positionMs=32000 + index * 200, phase=5,
                                  status='playing', automatic=True, selected=[640], picture=index))
        self.rows += [dict(width=640, phase=5, status='completed', positionMs=40000, rebufferMs=1200),
                      dict(passed=True)]
        self.requests = [dict(asset='p/chunk-1-1.m4s', profileSha256='one', requestId=1,
                              bodyBytesWritten=100, rangeStart=0, rangeEndExclusive=100)]

    def test_partial_resume_overlaps_and_other_renditions(self):
        def span(start, count, asset='p/chunk-1-1.m4s'):
            return dict(asset=asset, rangeStart=start, bodyBytesWritten=count, rangeEndExclusive=100)
        self.assertEqual(0, repeated_bytes([span(0, 40), span(40, 60), span(0, 100, 'p/chunk-0-1.m4s')]))
        self.assertEqual(120, repeated_bytes([span(25, 75), span(0, 100), span(0, 40), span(15, 5)]))

    def test_stable_and_no_underrun(self):
        result = summarize(self.rows, self.requests)
        self.assertTrue(result['passed'])
        self.assertEqual(300, result['recoveryWaitMs'])
        self.assertEqual(100, result['writtenBytes'])

    def test_final_low_fails_even_after_three_distinct_high_frames(self):
        self.rows.insert(-2, dict(self.rows[-3], positionMs=38000, width=320, selected=[320]))
        result = summarize(self.rows, self.requests)
        self.assertEqual(1, result['dropsAfterUpgrade'])
        self.assertFalse(result['passed'])

    def test_selection_mismatch_cannot_prove_recovery(self):
        self.rows[-3]['selected'] = [320]
        self.assertFalse(summarize(self.rows, self.requests)['stableRecovery'])

    def test_no_override_of_failed_entry_or_missing_completion(self):
        self.rows[-1]['passed'] = False
        self.rows[1].update(rebuffers=2, rebufferMs=1100)
        result = summarize(self.rows, self.requests)
        self.assertEqual(1, result['stalls'])
        self.assertEqual(200, result['stallMs'])
        self.assertFalse(result['passed'])
        del self.rows[-2]
        with self.assertRaisesRegex(ValueError, 'incomplete'):
            summarize(self.rows, self.requests)

    def test_multiple_runs_and_invalid_metrics_are_rejected(self):
        with self.assertRaisesRegex(ValueError, 'single network run'):
            summarize(self.rows, self.requests * 2)
        with self.assertRaisesRegex(ValueError, 'probe result'):
            summarize(self.rows * 2, self.requests)
        self.rows[1]['rebufferMs'] = 1400
        with self.assertRaisesRegex(ValueError, 'counters'):
            summarize(self.rows, self.requests)

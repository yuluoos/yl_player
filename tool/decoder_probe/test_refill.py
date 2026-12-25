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

    def test_delivery_counts_only_new_bytes_across_disconnects_and_track_changes(self):
        def chunk(i, track, start, sizes):
            return dict(self.requests[0], asset=f'network-period-1/chunk-{track}-00001.m4s',
                        requestId=i, rangeStart=start, bodyBytesWritten=sum(sizes),
                        phaseBoundariesMs=[0, 7000, 11000, 19000, 24000], phaseBytesWritten=sizes)
        requests = [chunk(1, 0, 0, [20, 30, 0, 0, 0]), chunk(2, 0, 40, [0, 0, 20, 40, 0]),
                    chunk(3, 2, 0, [100, 0, 0, 0, 0]), chunk(4, 2, 0, [0, 0, 0, 30, 70]),
                    chunk(5, 1, 0, [100, 0, 0, 0, 0])]
        result = summarize(self.rows, requests[::-1])
        self.assertEqual([20, 50, 60, 100], [result[f'uniqueLowVideoBefore{t}Bytes'] for t in (7, 11, 19, 24)])
        self.assertEqual(30, result['repeatedAudioBeforeRecoveryBytes'])
        self.assertEqual(40, result['repeatedMediaDuringWeakBytes'])
        self.assertEqual(80, result['uniqueMediaDuringWeakBytes'])
        self.assertEqual(100, result['repeatedAudioBytes'])
        self.assertEqual(10, result['repeatedLowVideoBytes'])
        self.assertEqual(110, result['repeatedMediaBytes'])
        requests[0]['phaseBytesWritten'][0] -= 1
        with self.assertRaisesRegex(ValueError, 'phase accounting'):
            summarize(self.rows, requests)

    def test_stable_and_no_underrun(self):
        result = summarize(self.rows, self.requests)
        self.assertTrue(result['passed'])
        self.assertEqual(300, result['recoveryWaitMs'])
        self.assertEqual(100, result['writtenBytes'])
        self.assertNotIn('uniqueMediaDuringWeakBytes', result)

    def test_wait_breakdown_and_final_period_requests_are_independent_of_rendering(self):
        self.rows[1].update(rebuffers=2, rebufferMs=1100)
        for i, (track, start) in enumerate([(0, 35), (2, 32), (1, 33)], 2):
            self.requests.append(dict(self.requests[0], asset=f'network-period-9/chunk-{track}-00001.m4s',
                                      startMs=start, requestId=i))
        result = summarize(self.rows, self.requests)
        self.assertEqual([900, 200, 100], [result[k] for k in ('waitUntil4Ms', 'stallMs', 'recoveryWaitMs')])
        self.assertEqual([33, 35], [r['startMs'] for r in result['lastPeriodVideo']])
        self.assertTrue(result['stableRecovery'])
        self.assertFalse(result['passed'])

    def test_low_request_after_completed_high_is_separate_from_a_visible_drop(self):
        def request(number, track, start, **kwargs):
            row = dict(self.requests[0], asset=f'network-period-6/chunk-{track}-00001.m4s',
                       startMs=start, endMs=start + 100, requestId=number, status=200, outcome='complete')
            row.update(kwargs)
            return row

        high = request(1, 1, 28000)
        low = request(2, 0, 28200)
        others = [request(3, 0, 28050), request(4, 2, 28200), request(5, 0, 28200, bodyBytesWritten=0),
                  request(6, 0, 28200, asset='network-period-5/chunk-0-00001.m4s')]
        # Server logs are in completion order. Repeated requests for the same
        # segment should count once even if the lower rendition is retried.
        result = summarize(self.rows, [low, high, request(7, 0, 28300)] + others)
        self.assertEqual([low['asset']], result['lowestAfterHigh'])
        self.assertTrue(result['passed'])
        self.assertEqual([], summarize(self.rows, [high] + others)['lowestAfterHigh'])
        for excluded in (dict(high, status=206), dict(high, outcome='disconnected'),
                         request(1, 1, 22000)):
            self.assertEqual([], summarize(self.rows, [excluded, low])['lowestAfterHigh'])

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

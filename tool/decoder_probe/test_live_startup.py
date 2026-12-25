import unittest

from android_budget.verify_live_startup import summarize


class LiveStartupTest(unittest.TestCase):
    def setUp(self):
        self.start = dict(stage='liveStartup', status='playing', request=4,
                          reconnects=0, rebuffers=0, rebufferMs=0)
        self.receipt = dict(protocol='hls', cleaned=True, requests=[
            dict(id=i, path=path, bytes=100) for i, path in enumerate([
                '/live.m3u8', '/segment0.ts', '/live.m3u8', '/segment1.ts',
                '/live.m3u8', '/segment0.ts',
            ])
        ])

    def test_ignores_playlist_refreshes_and_later_seeks(self):
        result = summarize([self.start], self.receipt)
        self.assertTrue(result['passed'])
        self.assertEqual(2, result['segments'])
        self.assertEqual(0, result['repeatedBytes'])

    def test_partial_retry_counts_only_overlapping_bytes(self):
        requests = self.receipt['requests']
        requests[1]['bytes'] = 40
        requests[3]['path'] = '/segment0.ts'
        result = summarize([self.start], self.receipt)
        self.assertFalse(result['passed'])
        self.assertEqual(40, result['repeatedBytes'])

    def test_platform_unknown_count_needs_explicit_retry_observation(self):
        mark = dict(self.start, platformHttp=True, reconnects=None, retryEvents=0)
        self.assertTrue(summarize([mark, dict(retry=1)], self.receipt)['passed'])
        self.assertFalse(summarize([dict(retry=1), mark], self.receipt)['passed'])
        for change in [dict(retryEvents=1), dict(reconnects=1), dict(platformHttp=False)]:
            self.assertFalse(summarize([{**mark, **change}], self.receipt)['passed'])
        del mark['retryEvents']
        self.assertFalse(summarize([mark], self.receipt)['passed'])

    def test_requires_media_and_uninterrupted_playback(self):
        for field in ['rebuffers', 'rebufferMs', 'reconnects']:
            self.assertFalse(summarize([{**self.start, field: 1}], self.receipt)['passed'])
        self.receipt['requests'][1]['bytes'] = self.receipt['requests'][3]['bytes'] = 0
        self.assertFalse(summarize([self.start], self.receipt)['passed'])

    def test_rejects_missing_or_ambiguous_boundary(self):
        for marks in ([], [self.start, self.start], [dict(self.start, request=3)]):
            with self.assertRaises(ValueError):
                summarize(marks, self.receipt)
        self.receipt['requests'][2]['id'] = 3
        with self.assertRaises(ValueError):
            summarize([self.start], self.receipt)

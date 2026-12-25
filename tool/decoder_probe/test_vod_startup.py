import unittest

from android_budget.verify_vod_startup import summarize


class VodStartupTest(unittest.TestCase):
    def setUp(self):
        self.events = [dict(stage='vodStartup', scenario='singlePlatform'), dict(passed=True)]
        self.requests = [
            dict(asset=name, profile='down-and-recover-v1', endMs=4200, outcome='complete',
                 bodyBytesWritten=100, rangeStart=0, rangeEndExclusive=100)
            for name in ['direct-single.m3u8', 'network-period-1/chunk-1-00001.m4s',
                         'network-period-1/chunk-2-00001.m4s']
        ]

    def test_requires_both_tracks_without_retries_or_repeated_bytes(self):
        self.assertTrue(summarize(self.events, self.requests)['passed'])
        self.assertFalse(summarize(self.events, self.requests[:-1])['passed'])
        self.assertFalse(summarize([dict(retry=1)] + self.events, self.requests)['passed'])
        result = summarize(self.events, self.requests + [self.requests[1]])
        self.assertFalse(result['passed'])
        self.assertEqual(100, result['repeatedMediaBytes'])

    def test_rejects_wrong_master_or_late_requests(self):
        for change in (dict(asset='direct-master.m3u8'), dict(endMs=10_000)):
            with self.assertRaises(ValueError):
                summarize(self.events, [{**self.requests[0], **change}] + self.requests[1:])

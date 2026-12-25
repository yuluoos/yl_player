import unittest

from android_budget.verify_vod_startup import summarize


class VodStartupTest(unittest.TestCase):
    def setUp(self):
        self.events = [dict(stage='vodStartup', scenario='singlePlatform', width=640, selected=[640]), dict(passed=True)]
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

    def test_wide_startup_must_move_from_low_to_high(self):
        self.events[0]['scenario'] = 'multiLow'
        self.requests[0]['asset'] = 'direct-master.m3u8'
        for r in self.requests:
            r['profile'] = 'cold-wide-v1'
        self.assertFalse(summarize(self.events, self.requests)['passed'])
        self.requests.insert(1, dict(self.requests[1], asset='network-period-0/chunk-0-00001.m4s'))
        self.assertTrue(summarize(self.events, self.requests)['passed'])
        self.events[0]['selected'] = [320]
        self.assertFalse(summarize(self.events, self.requests)['passed'])

    def test_slow_control_must_never_download_high_and_cannot_substitute_for_wide(self):
        self.requests[0]['asset'] = 'direct-master.m3u8'
        self.requests[1]['asset'] = 'network-period-1/chunk-0-00001.m4s'
        self.events[0].update(scenario='multiLimited', width=320, selected=[320])
        for r in self.requests:
            r['profile'] = 'cold-wide-slow-v1'
        self.assertTrue(summarize(self.events, self.requests)['passed'])
        self.requests.append(dict(self.requests[1], asset='network-period-0/chunk-1-00001.m4s'))
        self.assertFalse(summarize(self.events, self.requests)['passed'])
        self.events[0]['scenario'] = 'multiLow'
        with self.assertRaises(ValueError):
            summarize(self.events, self.requests)

    def test_wide_hls_can_overlap_only_at_the_upgrade_boundary(self):
        self.events[0]['scenario'] = 'multiLow'
        self.requests[0]['asset'] = 'direct-master.m3u8'
        for r in self.requests:
            r['profile'] = 'cold-wide-v1'
        for period in (0, 1):
            self.requests.append(dict(self.requests[1], asset=f'network-period-{period}/chunk-0-00001.m4s'))
        result = summarize(self.events, self.requests)
        self.assertTrue(result['passed'])
        self.assertEqual(1, result['crossRenditionSegments'])
        self.requests.append(dict(self.requests[1], asset='network-period-1/chunk-0-00002.m4s'))
        self.assertFalse(summarize(self.events, self.requests)['passed'])

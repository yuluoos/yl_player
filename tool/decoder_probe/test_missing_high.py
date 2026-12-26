import unittest

from android_budget.verify_missing_high import summarize


class MissingHighTest(unittest.TestCase):
    def setUp(self):
        self.events = [dict(command='conflict', rejected='policy.unsupported')]
        for phase, start in enumerate([500, 4600, 8500, 6500]):
            high = phase < 2
            if phase == 3:
                self.events.append(dict(command='cappedSeek', positionMs=1000))
            for n in (0, 500):
                self.events.append(dict(
                    phase=phase, positionMs=start+n, status='playing', picture=n,
                    sameHigh=high, automatic=not high, audio=True,
                    reason='user' if high else 'trackUnavailable',
                    width=640 if high else 320, selected=[640 if high else 320],
                    bitrate=[700000 if high else 350000]))
        self.events.append(dict(passed=True))
        self.requests = [dict(runId='dash', asset='manifest.mpd', outcome='complete', bodyBytesWritten=10)]
        for period, track in [(0, 1), (1, 1), (2, 0), (0, 0), (1, 0)]:
            self.requests.append(dict(self.requests[0],
                asset=f'network-period-{period}/chunk-{track}-00001.m4s'))

    def test_requires_both_existing_periods_and_capped_return(self):
        self.assertTrue(summarize(self.events, self.requests)['passed'])
        for i in range(1, len(self.requests)):
            rows = self.requests.copy()
            rows.pop(i)
            self.assertFalse(summarize(self.events, rows)['passed'])

    def test_rejects_early_downgrade_or_high_request_after_seek(self):
        for i, wrong in [(1, self.requests[4]), (3, dict(self.requests[3],
                         asset='network-period-2/chunk-1-00001.m4s')), (5, self.requests[1])]:
            rows = self.requests.copy()
            rows.insert(i, wrong)
            self.assertFalse(summarize(self.events, rows)['passed'])

    def test_rejects_wrong_selection_reason_and_still_picture(self):
        for index, change in [(3, dict(automatic=True)), (5, dict(reason='user')),
                              (8, dict(selected=[640])), (9, dict(picture=0)),
                              (7, dict(positionMs=6000)), (10, dict(passed=False))]:
            rows = self.events.copy()
            rows[index] = dict(rows[index], **change)
            self.assertFalse(summarize(rows, self.requests)['passed'])

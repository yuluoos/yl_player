import unittest
from pathlib import Path

from android_abr_oscillation import measure
from network_profile import load_profiles


class OscillationTests(unittest.TestCase):
    def setUp(self):
        profile = load_profiles(Path(__file__).with_name('android_abr_oscillation.json'))['abr-brief-dips-v1']
        self.profile = profile
        self.gate = dict(cases=['dash-dips'], profiles={profile.id: profile.sha256},
                         firstSustainedRecoveryMs={'dips': 13500}, pulsePhaseIndices={'dips': [3, 5, 7, 9]},
                         minimumPulsesWithVideoBytes=2, expectedTiers=[1, 0, 1],
                         widths=[320, 640], trackBps={'dash': [350000, 700000]},
                         minimumVisibleSamples=41, minimumEndPositionMs=39500,
                         maxSelectionMismatches=0, maxRebuffers=0, maxRebufferMs=0)
        self.events = []
        self.requests = []
        self.assets = {}
        for i in range(81):
            tier = 0 if 8 <= i < 28 else 1
            row = dict(width=320 * (1 + tier), rates=[350000 * (1 + tier)],
                       automatic=True, selected=[320 * (1 + tier)])
            pos = i * 500
            if i in (0, 8, 28):
                self.events.append(dict(elapsedMs=pos, positionMs=pos, tierEvent=row.copy()))
            self.events.append(dict(**row, elapsedMs=pos, positionMs=pos, bufferMs=3000, audio=True,
                                    status='playing' if i < 80 else 'completed', picture=i,
                                    rebuffers=0, rebufferMs=0))
            if i % 2 != 0 or i == 80:
                continue
            asset = f'network-period-{i//8}/chunk-{tier}-{i//2%4+1:05}.m4s'
            self.request(asset, pos)
        self.request('manifest.mpd', 0)
        self.events.append(dict(elapsedMs=40100, passed=True))

    def request(self, asset, pos):
        phase = self.profile.steps.index(self.profile.at(pos / 1000)[0])
        sizes = [0] * len(self.profile.steps)
        sizes[phase] = 100
        self.assets[asset] = 'digest'
        self.requests.append(dict(asset=asset, assetSha256='digest', startMs=pos, phaseBytesWritten=sizes,
                                  phaseBoundariesMs=[s['atMs'] for s in self.profile.steps], method='GET',
                                  profile=self.profile.id, profileSha256=self.profile.sha256,
                                  runId='mitv-abr-dash-dips', serverTiming={'valid': True},
                                  requestId=len(self.requests), outcome='complete', status=200,
                                  bodyBytesWritten=100, rangeStart=0, rangeEndExclusive=100))

    def failed(self):
        return measure('dash-dips', self.gate, self.profile, self.assets, self.events, self.requests)['failed']

    def test_period_changes_are_not_switches(self):
        self.assertEqual(self.failed(), [])

    def test_transient_between_polls_is_not_lost(self):
        self.events[2:2] = [
            dict(elapsedMs=t, positionMs=t, tierEvent=self.events[i]['tierEvent'])
            for t, i in [(100, 9), (150, 0)]]
        self.assertEqual(self.failed(), ['notifications'])

    def test_speculative_download_reversal_is_reported_separately(self):
        self.request('network-period-1/chunk-1-00002.m4s', 5500)
        self.assertEqual(self.failed(), ['requests'])

    def test_geometry_cannot_substitute_for_track_bitrate(self):
        self.events[1]['rates'] = [350000]
        self.assertIn('selection', self.failed())

    def test_missing_pulse_exposure_does_not_pass(self):
        for r in self.requests:
            r['phaseBytesWritten'] = [100] + [0] * 10
        self.assertIn('pulseCoverage', self.failed())

    def test_wrong_profile_is_rejected(self):
        self.requests[0]['profileSha256'] = 'other'
        with self.assertRaises(ValueError):
            self.failed()

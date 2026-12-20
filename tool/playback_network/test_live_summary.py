import copy
import unittest
try:
    from summarize_live import summarize
except ImportError:
    summarize = None


def evidence():
    result = dict(schemaVersion=2, runId='live-1', sessionId='session-1', protocol='hls',
                  declaredMediaHash='a'*64, profileId='owned-v1', profileHash='b'*64,
                  platform='macos', outcome='completed', stage='stop', cleaned=True,
                  rapidSwitchVerified=True, staleStopVerified=True,
                  sampleCount=7, endToEndLatencyUs=None, evidence='public-state-only',
                  commits=[dict(mode='lowLatency', elapsedUs=250, revision=3,
                                startedUs=200),
                           dict(mode='smoothPlayback', elapsedUs=550, revision=6,
                                startedUs=500)])
    samples = []
    for t, p, stage, mode, status, revision in [
        (0, 0, 'smooth', 'smoothPlayback', 'playing', 1),
        (100, 100, 'smooth', 'smoothPlayback', 'playing', 2),
        (300, 100, 'paused-low', 'lowLatency', 'paused', 3),
        (400, 100, 'low', 'lowLatency', 'playing', 4),
        (500, 200, 'low', 'lowLatency', 'playing', 5),
        (600, 200, 'smooth-again', 'smoothPlayback', 'playing', 6),
        (700, 300, 'smooth-again', 'smoothPlayback', 'playing', 7)]:
        samples.append(dict(runId='live-1', sessionId='session-1', stage=stage, elapsedUs=t,
            positionUs=p, mediaClockUs=p, revision=revision, mode=mode, status=status,
            failed=False, liveOffsetUs=None, managedBufferedUs=None,
            rebufferCount=None, rebufferUs=None, reconnectCount=None,
            endToEndLatencyUs=None))
    receipt = dict(schemaVersion=1, runId='live-1', protocol='hls',
        declaredMediaHash='a'*64, profileId='owned-v1', profileHash='b'*64,
        cleaned=True, activeConnections=0, acceptedConnections=1,
        recordedConnections=1, rejectedConnections=0,
        phaseBoundariesMs=[0, 10, 20], timelineMode='first-client-bytes',
        byteScope='downstream-tcp-including-protocol-headers')
    connections = [dict(schemaVersion=1, runId='live-1', protocol='hls',
        declaredMediaHash='a'*64, profileId='owned-v1', profileHash='b'*64,
        connectionId=1, startMs=0, endMs=30, upstreamBytesWritten=5,
        downstreamBytesWritten=60, phaseBytes=[10, 20, 30], outcome='complete')]
    return result, samples, receipt, connections


def baseline_evidence(mode='smoothPlayback'):
    result, samples, receipt, connections = evidence()
    result.update(scenario='baseline', baselineMode=mode, sampleCount=2, commits=[],
                  rapidSwitchVerified=False, staleStopVerified=False)
    samples = [dict(samples[0], stage='baseline', mode=mode),
               dict(samples[-1], stage='baseline', mode=mode, elapsedUs=36000000)]
    return result, samples, receipt, connections


def recovery_evidence():
    from pathlib import Path
    from network_profile import load_profiles
    profile = load_profiles(Path(__file__).with_name('profiles.json'))['short-buffer-recovery-v1']
    result, samples, receipt, connections = baseline_evidence()
    for obj in (result, receipt, connections[0]):
        obj.update(profileId=profile.id, profileHash=profile.sha256)
    receipt.update(phaseBoundariesMs=[s['atMs'] for s in profile.steps],
                   acceptedConnections=3, recordedConnections=3)
    base = connections[0]
    connections = [dict(base, connectionId=i, startMs=start, endMs=end, outcome=outcome,
                        phaseBytes=counts, downstreamBytesWritten=sum(counts))
                   for i, start, end, outcome, counts in (
                       (1, 0, 98000, 'complete', [1, 2, 3, 0, 4, 0, 5, 0, 0]),
                       (2, 98900, 99000, 'disconnected', [0]*9),
                       (3, 100500, 135000, 'complete', [0]*8 + [6]))]
    modes = ['smoothPlayback', 'lowLatency', 'smoothPlayback', 'lowLatency']
    switches = [20, 57, 82]
    samples = [dict(samples[0], stage='recovery', status='playing', elapsedUs=i*250000,
                    mode=modes[sum(i >= 4*t for t in switches)], positionUs=i*250000,
                    revision=i, liveOffsetUs=2000000, reconnectCount=0, mediaClockUs=None)
               for i in range(1, 541)]
    result.update(scenario='recovery', sampleCount=len(samples), firstFrameUs=250000,
                  commits=[dict(mode=mode, startedUs=t*1000000, elapsedUs=t*1000000,
                                revision=t*4) for mode, t in zip(modes[1:], switches)])
    return result, samples, receipt, connections


class LiveRecoveryTests(unittest.TestCase):
    def test_wrong_network_identity_and_late_commit_cannot_pass(self):
        args = recovery_evidence()
        args[0]['commits'][1]['elapsedUs'] += 1500000
        self.assertIn('switch_outside_window', summarize(*args, exit_code=0)['violations'])
        args[0]['profileHash'] = args[2]['profileHash'] = 'e' * 64
        for row in args[3]:
            row['profileHash'] = 'e' * 64
        with self.assertRaises(ValueError):
            summarize(*args, exit_code=0)

    def test_recovery_needs_each_real_outage_and_correct_mode(self):
        args = recovery_evidence()
        report = summarize(*args, exit_code=0)
        self.assertTrue(report['captureComplete'])
        self.assertEqual([x['progressUpperBoundUs'] for x in report['progressAfterRecovery']],
                         [1250000] * 4)
        args[3][1]['outcome'] = 'complete'
        args[1][100]['mode'] = 'smoothPlayback'
        errors = summarize(*args, exit_code=0)['violations']
        self.assertIn('disconnect_unobserved', errors)
        self.assertIn('recovery_mode_mismatch', errors)

    def test_switch_ack_or_clock_jump_cannot_replace_progress(self):
        args = recovery_evidence()
        for s in args[1]:
            if 64000000 <= s['elapsedUs'] <= 76000000:
                s['positionUs'] = 0 if s['elapsedUs'] < 70000000 else 3000000
        self.assertIn('no_recovery_after_64s', summarize(*args, exit_code=0)['violations'])

    def test_recovery_rejects_missing_phases_samples_or_excess_offset(self):
        args = recovery_evidence()
        args[3][0]['phaseBytes'][:2] = [3, 0]
        args[1][-1]['liveOffsetUs'] = 6000000
        errors = summarize(*args, exit_code=0)['violations']
        self.assertIn('recovery_phases_incomplete', errors)
        self.assertIn('final_offset_outside_reserve', errors)
        del args[1][300:320]
        args[0]['sampleCount'] = len(args[1])
        self.assertIn('recovery_window_incomplete', summarize(*args, exit_code=0)['violations'])


class LiveSummaryTests(unittest.TestCase):
    def setUp(self):
        self.assertIsNotNone(summarize, 'Live capture validation is missing')

    def test_first_frame_and_live_edge_metrics_need_actual_observations(self):
        result, samples, receipt, connections = baseline_evidence()
        def read():
            return summarize(result, samples, receipt, connections, exit_code=0)
        # Legacy captures did not time load to first frame.
        self.assertIsNone(read()['firstFrameUs'])
        self.assertIsNone(read()['maximumLiveOffsetUs'])
        self.assertIsNone(read()['finalLiveOffsetUs'])
        result['firstFrameUs'] = 800000
        samples[0].update(elapsedUs=800001, liveOffsetUs=3200000)
        samples[1]['liveOffsetUs'] = 0
        report = read()
        self.assertEqual(report['firstFrameUs'], 800000)
        self.assertEqual(report['maximumLiveOffsetUs'], 3200000)
        self.assertEqual(report['finalLiveOffsetUs'], 0)
        self.assertIsNone(report['endToEndLatencyUs'])
        samples[0]['liveOffsetUs'] = None
        self.assertIsNone(read()['maximumLiveOffsetUs'])
        self.assertEqual(read()['finalLiveOffsetUs'], 0)
        for invalid in (-1, True, 800002, float('nan')):
            result['firstFrameUs'] = invalid
            with self.assertRaises(ValueError):
                read()

    def test_complete_mode_sequence_retains_unknown_metrics_and_declared_hash(self):
        report = summarize(*evidence(), exit_code=0)
        self.assertTrue(report['captureComplete'])
        self.assertEqual(report['modeSwitchLatencyUs'], [50, 50])
        self.assertEqual(report['networkPhaseBytes'], [10, 20, 30])
        self.assertIsNone(report['rebufferCountDelta'])
        self.assertIsNone(report['endToEndLatencyUs'])
        self.assertFalse(report['physicalOutputVerified'])
        self.assertFalse(report['capabilityAccepted'])
        self.assertFalse(report['mediaIdentityVerified'])

    def test_old_session_mixed_profile_missing_rows_and_forged_byte_sum_rejected(self):
        for mutation in ('session', 'profile', 'count', 'bytes', 'nan'):
            r, s, receipt, connections = evidence()
            if mutation == 'session': s[3]['sessionId'] = 'session-2'
            if mutation == 'profile': receipt['profileHash'] = 'c'*64
            if mutation == 'count': r['sampleCount'] += 1
            if mutation == 'bytes': connections[0]['phaseBytes'][0] += 1
            if mutation == 'nan': s[1]['elapsedUs'] = float('nan')
            with self.subTest(mutation=mutation), self.assertRaises(ValueError):
                summarize(r, s, receipt, connections, exit_code=0)

    def test_phase_bytes_must_overlap_the_connection_lifetime(self):
        for start, end in [(None, None), (10, 30), (0, 19.99)]:
            result, samples, receipt, connections = evidence()
            connections[0].update(startMs=start, endMs=end)
            with self.subTest(start=start, end=end), self.assertRaises(ValueError):
                summarize(result, samples, receipt, connections, exit_code=0)

    def test_missing_progress_wrong_mode_and_pause_violation_fail(self):
        for mutation, expected in [('progress', 'low_clock_not_advancing'),
                                   ('mode', 'low_mode_mismatch'),
                                   ('paused', 'pause_intent_lost'),
                                   ('rapid', 'rapid_switch_unverified')]:
            r, s, receipt, connections = evidence()
            if mutation == 'progress': s[4]['mediaClockUs'] = s[3]['mediaClockUs']
            if mutation == 'mode': s[4]['mode'] = 'smoothPlayback'
            if mutation == 'paused': s[2]['status'] = 'playing'
            if mutation == 'rapid': r['rapidSwitchVerified'] = False
            report = summarize(r, s, receipt, connections, exit_code=0)
            self.assertIn(expected, report['violations'])
            self.assertFalse(report['captureComplete'])

    def test_failure_timeout_nonzero_exit_cleanup_and_uncovered_phase_stay_visible(self):
        for outcome in ('failed', 'timeout'):
            r, s, receipt, connections = evidence(); r['outcome'] = outcome
            self.assertFalse(summarize(r, s, receipt, connections, exit_code=0)['captureComplete'])
        self.assertFalse(summarize(*evidence(), exit_code=1)['captureComplete'])
        r, s, receipt, connections = evidence(); receipt['cleaned'] = False
        self.assertFalse(summarize(r, s, receipt, connections, exit_code=0)['captureComplete'])
        r, s, receipt, connections = evidence(); connections[0]['phaseBytes'] = [0, 0, 60]
        self.assertEqual(summarize(r, s, receipt, connections, exit_code=0)['networkPhasesObserved'], [2])

    def test_reconnected_epoch_needs_consecutive_playing_progress(self):
        for states, expected in [
            ([('buffering', 15000), ('playing', 0), ('playing', 500)], True),
            ([('playing', 15000), ('playing', 0), ('playing', 0)], False),
            ([('buffering', 0), ('buffering', 500), ('buffering', 1000)], False),
            ([('playing', 0), ('playing', 500), ('buffering', 1000)], False),
        ]:
            r, s, receipt, connections = evidence()
            template = s[3]
            low = [dict(template, elapsedUs=400 + i * 10, revision=4,
                        status=status, mediaClockUs=position, positionUs=position)
                   for i, (status, position) in enumerate(states)]
            s[3:5] = low
            r['sampleCount'] = len(s)
            with self.subTest(states=states):
                report = summarize(r, s, receipt, connections, exit_code=0)
                self.assertEqual(report['captureComplete'], expected)

    def test_partial_buffer_telemetry_is_not_a_comparable_maximum(self):
        r, s, receipt, connections = evidence()
        s[0]['managedBufferedUs'] = 0
        report = summarize(r, s, receipt, connections, exit_code=0)
        self.assertIsNone(report['maximumManagedBufferedUs'])
        for sample in s: sample['managedBufferedUs'] = 12
        self.assertEqual(summarize(r, s, receipt, connections, exit_code=0)['maximumManagedBufferedUs'], 12)

    def test_each_mode_baseline_covers_full_observation_window(self):
        for mode in ('smoothPlayback', 'lowLatency'):
            r, s, receipt, connections = baseline_evidence(mode)
            report = summarize(r, s, receipt, connections, exit_code=0)
            self.assertTrue(report['captureComplete'])
            s[-1]['elapsedUs'] = 1000
            report = summarize(r, s, receipt, connections, exit_code=0)
            self.assertIn('baseline_window_incomplete', report['violations'])
            s[-1]['elapsedUs'] = 36000000
            s[-1]['mode'] = 'lowLatency' if mode == 'smoothPlayback' else 'smoothPlayback'
            self.assertIn('baseline_mode_mismatch', summarize(r, s, receipt, connections, exit_code=0)['violations'])

    def test_failure_before_create_preserves_empty_capture(self):
        r, s, receipt, connections = evidence()
        r.update(outcome='timeout', stage='create', sampleCount=0, sessionId=None,
                 cleaned=False, commits=[], rapidSwitchVerified=False, staleStopVerified=False)
        report = summarize(r, [], receipt, connections, exit_code=1)
        self.assertFalse(report['captureComplete'])
        self.assertEqual(report['outcome'], 'timeout')

if __name__ == '__main__':
    unittest.main()

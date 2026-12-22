import unittest
import json
from pathlib import Path
import subprocess
import sys
import tempfile
try:
    from summarize_capture import summarize as _summarize
except ImportError:
    _summarize = None


def summarize(*args, **kwargs):
    kwargs.setdefault('server_summary', dict(acceptedConnections=2,
                      rejectedConnections=0,recordedRequests=2))
    return _summarize(*args, **kwargs)


def data():
    result = dict(schemaVersion=1, runId='run-1', mode='caps', profileId='down-and-recover-v1',
                  profileHash='a'*64, mediaHash='b'*64, outcome='completed', cleaned=True,
                  sampleCount=2, firstFrameUs=100, policyAckUs=50,
                  endToEndLatencyUs=None, physicalOutputVerified=False,
                  baselineComparable=False, clockRelation='load-vs-first-get-unsynchronized')
    samples = [dict(runId='run-1', elapsedUs=t, positionUs=p, status=status,
                    automatic=True, width=320, height=180, selectedWidth=320,
                    selectedHeight=180, selectedBitrate=350000, failed=False,
                    rebufferCount=None, rebufferUs=None) for t,p,status in
                    [(100,0,'playing'), (40000100,40000000,'completed')]]
    requests = [dict(schemaVersion=1, runId='run-1', requestId=1,
        profile='down-and-recover-v1', profileSha256='a'*64,
        timelineMode='first-get', timelineState='active', method='GET',
        asset='manifest.mpd',assetSha256='b'*64, status=200, bodyBytesWritten=100,
        startMs=0,endMs=1,outcome='complete'),
        dict(schemaVersion=1,runId='run-1',requestId=2,profile='down-and-recover-v1',
        profileSha256='a'*64,timelineMode='first-get',timelineState='active',method='GET',
        asset='network-period-8/chunk-0-00001.m4s',assetSha256='c'*64,
        status=200,bodyBytesWritten=100,startMs=26000,endMs=26001,outcome='complete')]
    return result,samples,requests


class SummaryTests(unittest.TestCase):
    def test_extended_capture_cannot_accept_40_second_early_eof(self):
        result, samples, requests = data()
        result['programmeDurationSeconds'] = 120
        report = summarize(result, samples, requests, exit_code=0)
        self.assertFalse(report['captureComplete'])
        samples[-1].update(positionUs=120000000, elapsedUs=121000000)
        report = summarize(result, samples, requests, exit_code=0)
        self.assertTrue(report['captureComplete'])
        self.assertEqual(report['programmeDurationSeconds'], 120)
        self.assertFalse(report['baselineComparable'])
        for invalid in (True, 0, 41, 121, '120', 120.0):
            result['programmeDurationSeconds'] = invalid
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                summarize(result, samples, requests, exit_code=0)

    def test_period_gaps_do_not_hide_or_create_observed_geometry_switches(self):
        result, samples, requests = data()
        # A Period handoff can clear the dimensions for one or more polls.
        # The last low rendition reproduces a second drop after recovery.
        sizes = [(None, None), (640, 360), (None, None), (640, 360),
                 (320, 180), (None, 180), (640, None), (640, 360),
                 (None, None), (320, 180)]
        result.update(mode='auto', sampleCount=len(sizes) + 1)
        trace = [dict(samples[0], elapsedUs=i * 250000 + 100, width=w, height=h)
                 for i, (w, h) in enumerate(sizes)]
        report = summarize(result, trace + samples[1:], requests, exit_code=0)
        self.assertEqual(report['observedGeometrySwitches'], 3)

    def test_recovery_window_counts_video_chunks_not_audio_or_init(self):
        result, samples, requests = data()
        requests[-1].update(startMs=24000, endMs=25500)
        report = summarize(result, samples, requests, exit_code=0)
        self.assertEqual(report['lastVideoRequestEndMs'], 25500)
        self.assertEqual(report['videoRequestTailAfterRecoveryMs'], 500)
        requests[-1]['asset'] = 'network-period-8/init-1.m4s'
        report = summarize(result, samples, requests, exit_code=0)
        self.assertIsNone(report['lastVideoRequestEndMs'])
        self.assertIsNone(report['videoRequestTailAfterRecoveryMs'])
        requests[-1]['asset'] = 'network-period-8/chunk-2-00001.m4s'
        self.assertIsNone(summarize(result, samples, requests, exit_code=0)['lastVideoRequestEndMs'])

    def setUp(self):
        self.assertIsNotNone(_summarize, 'capture summarizer not implemented')

    def test_missing_native_metrics_and_unsynchronized_clocks_stay_unavailable(self):
        report = summarize(*data(), exit_code=0)
        self.assertTrue(report['captureComplete'])
        self.assertIsNone(report['rebufferCountDelta'])
        self.assertIsNone(report['adaptationLatencyUs'])
        self.assertIsNone(report['endToEndLatencyUs'])
        self.assertFalse(report['capabilityAccepted'])

    def test_bracketed_clock_quantifies_observed_adaptation_without_claiming_physical_output(self):
        result, samples, requests = data()
        result.update(mode='auto', clockRelation='profile-head-bracket',
                      clockAlignment=dict(beforeUs=1000, afterUs=2000, serverUs=0), sampleCount=4)
        samples = [dict(samples[0], elapsedUs=t, width=w, height=h,
                        positionUs=p, status=status) for t,w,h,p,status in [
            (9000000,640,360,8000000,'playing'),
            (12000000,320,180,11000000,'playing'),
            (27000000,640,360,26000000,'playing'),
            (41000000,640,360,40000000,'completed')]]
        requests.append(dict(requests[-1], requestId=3, startMs=11000,endMs=12000))
        requests[1]['asset'] = 'network-period-8/chunk-1-00001.m4s'
        report=summarize(result,samples,requests,exit_code=0,
                         server_summary=dict(acceptedConnections=3,rejectedConnections=0,recordedRequests=3))
        self.assertEqual(report['downshiftLatencyUs'], dict(min=1998000,max=1999000))
        self.assertEqual(report['upshiftLatencyUs'], dict(min=1998000,max=1999000))
        self.assertTrue(report['adaptationObserved'])
        self.assertFalse(report['capabilityAccepted'])
        self.assertIsNone(report['endToEndLatencyUs'])
        # Playback of already buffered high media can delay visible downshift
        # beyond network recovery; retain that latency instead of dropping it.
        samples[1]['elapsedUs'] = 26000000
        delayed=summarize(result,samples,requests,exit_code=0,
                          server_summary=dict(acceptedConnections=3,rejectedConnections=0,recordedRequests=3))
        self.assertEqual(delayed['downshiftLatencyUs'], dict(min=15998000,max=15999000))
        requests[-1].update(startMs=100,endMs=200)
        report=summarize(result,samples,requests,exit_code=0,
                         server_summary=dict(acceptedConnections=3,rejectedConnections=0,recordedRequests=3))
        self.assertFalse(report['adaptationObserved'], 'preloaded media cannot prove weak-phase adaptation')
        result['clockAlignment']['afterUs']=-1
        with self.assertRaises(ValueError): summarize(result,samples,requests,exit_code=0)

    def test_auto_requires_playing_geometry_at_each_transition(self):
        result, samples, requests = data()
        result.update(mode='auto', clockRelation='profile-head-bracket',
                      clockAlignment=dict(beforeUs=0, afterUs=0, serverUs=0), sampleCount=4)
        samples = [dict(samples[0], elapsedUs=t, width=w, height=h, positionUs=t-1000000)
                   for t, w, h in [(9000000,640,360), (12000000,320,180), (27000000,640,360)]] + [samples[-1]]
        samples[-1].update(width=640, height=360)
        requests.append(dict(requests[-1], requestId=3, startMs=11000, endMs=12000))
        requests[1]['asset'] = 'network-period-8/chunk-1-00001.m4s'
        server = dict(acceptedConnections=3, rejectedConnections=0, recordedRequests=3)
        for index, status in enumerate(('loading', 'buffering', 'paused')):
            with self.subTest(status=status):
                trace = [dict(s) for s in samples]
                trace[index]['status'] = status
                report = summarize(result, trace, requests, exit_code=0, server_summary=server)
                self.assertTrue(report['captureComplete'])
                self.assertFalse(report['adaptationObserved'])
                self.assertIsNone(report['upshiftLatencyUs'])
        # During a stall geometry can change before position starts moving again.
        samples.insert(1, dict(samples[1], status='buffering', elapsedUs=10500000))
        result['sampleCount'] = len(samples)
        report = summarize(result, samples, requests, exit_code=0, server_summary=server)
        self.assertTrue(report['adaptationObserved'])
        self.assertEqual(report['downshiftLatencyUs'], dict(min=2000000, max=2000000))

    def test_fixed_requires_playing_high_after_ack_and_first_frame(self):
        result, samples, requests = data()
        result['mode'] = 'fixed'
        for sample in samples:
            sample.update(width=640, height=360, automatic=False)
        for change in (dict(policyAckUs=None), dict(policyAckUs=101), dict(firstFrameUs=101)):
            with self.subTest(change=change):
                report = summarize(dict(result, **change), samples, requests, exit_code=0)
                self.assertIn('fixed_high_unobserved', report['violations'])
        samples[0]['status'] = 'buffering'
        report = summarize(result, samples, requests, exit_code=0)
        self.assertFalse(report['fixedHighObserved'])
        self.assertIn('fixed_high_unobserved', report['violations'])

    def test_caps_checks_requests_and_geometry_independently(self):
        result,samples,requests=data()
        samples[-1]['height']=360
        requests[-1]['asset']='network-period-8/chunk-1-00001.m4s'
        report=summarize(result,samples,requests,exit_code=0)
        self.assertIn('caps_output_exceeded',report['violations'])
        self.assertIn('caps_high_video_requested',report['violations'])

    def test_failure_exit_cleanup_or_lost_rows_cannot_be_a_complete_capture(self):
        result,samples,requests=data()
        self.assertFalse(summarize(result,samples,requests,exit_code=1)['captureComplete'])
        result['cleaned']=False
        self.assertFalse(summarize(result,samples,requests,exit_code=0)['captureComplete'])
        with self.assertRaises(ValueError):
            summarize(result,samples[:-1],requests,exit_code=0)

    def test_mixed_runs_hashes_duplicate_requests_or_reversed_time_rejected(self):
        for mutation in ['run','hash','duplicate','clock']:
            result,samples,requests=data()
            if mutation=='run': requests[-1]['runId']='other'
            if mutation=='hash': requests[0]['assetSha256']='d'*64
            if mutation=='duplicate': requests[-1]['requestId']=1
            if mutation=='clock': samples[-1]['elapsedUs']=0
            with self.subTest(mutation=mutation),self.assertRaises(ValueError):
                summarize(result,samples,requests,exit_code=0)

    def test_counter_resets_or_preloaded_network_dont_claim_recovery(self):
        result,samples,requests=data()
        samples[0]['rebufferCount']=3; samples[-1]['rebufferCount']=1
        requests[-1].update(startMs=2,endMs=3)
        report=summarize(result,samples,requests,exit_code=0)
        self.assertIsNone(report['rebufferCountDelta'])
        self.assertFalse(report['mediaRequestReachedRecovery'])

    def test_fixed_cannot_count_initial_low_frame_as_a_downgrade(self):
        result,samples,requests=data(); result['mode']='fixed'
        samples[0].update(automatic=False,width=640,height=360)
        samples[-1].update(automatic=True,width=320,height=180)
        report=summarize(result,samples,requests,exit_code=0)
        self.assertIn('fixed_returned_to_auto',report['violations'])
        self.assertIn('fixed_output_downgraded',report['violations'])

    def test_missing_request_rows_and_missing_server_shutdown_fail_closed(self):
        result,samples,requests=data()
        requests[-1]['requestId']=3
        with self.assertRaises(ValueError):
            summarize(result,samples,requests,exit_code=0)
        result,samples,requests=data()
        self.assertFalse(summarize(result,samples,requests,exit_code=0,
                                  server_summary=None)['captureComplete'])

    def test_unobserved_fixed_or_changed_auto_mode_is_not_policy_success(self):
        result,samples,requests=data();result['mode']='fixed'
        self.assertIn('fixed_high_unobserved',summarize(result,samples,requests,exit_code=0)['violations'])
        result['mode']='auto';samples[-1]['automatic']=False
        self.assertIn('auto_mode_not_retained',summarize(result,samples,requests,exit_code=0)['violations'])

    def test_fixed_auto_after_ack_is_detected_before_first_high_frame(self):
        result,samples,requests=data();result['mode']='fixed'
        report=summarize(result,samples,requests,exit_code=0)
        self.assertIn('fixed_returned_to_auto',report['violations'])

    def test_phase_coverage_uses_writes_not_a_request_ending_after_recovery(self):
        result, samples, requests = data()
        report = summarize(result, samples, requests, exit_code=0)
        self.assertIsNone(report.get('networkPhaseBytes'))
        self.assertFalse(report.get('networkPhasesCovered', True))
        for row in requests:
            row['phaseBoundariesMs'] = [0, 10000, 25000]
            row['phaseBytesWritten'] = [0, 0, row['bodyBytesWritten']]
        report = summarize(result, samples, requests, exit_code=0)
        self.assertEqual(report['networkPhaseBytes'], [0, 0, 100])
        self.assertFalse(report['networkPhasesCovered'])
        requests[-1]['phaseBytesWritten'] = [20, 30, 50]
        self.assertTrue(summarize(result, samples, requests, exit_code=0)['networkPhasesCovered'])
        requests[-1]['phaseBytesWritten'] = [20, 30, 51]
        with self.assertRaises(ValueError):
            summarize(result, samples, requests, exit_code=0)

    def test_cli_roundtrip_and_truncated_capture_exit(self):
        result,samples,requests=data()
        with tempfile.TemporaryDirectory() as work:
            root=Path(work)
            capture=root/'capture.log'
            capture.write_text(''.join('YL_ABR_SAMPLE='+json.dumps(s)+'\n' for s in samples)+
                               'YL_ABR_RESULT='+json.dumps(result)+'\n')
            (root/'requests.jsonl').write_text(''.join(json.dumps(r)+'\n' for r in requests))
            (root/'server.jsonl').write_text(json.dumps(dict(runId='run-1',profileSha256='a'*64,timelineMode='first-get'))+'\n'+
                json.dumps(dict(acceptedConnections=2,rejectedConnections=0,recordedRequests=2))+'\n')
            command=[sys.executable,'-B',str(Path(__file__).with_name('summarize_capture.py')),
                     '--capture',str(capture),'--requests',str(root/'requests.jsonl'),
                     '--server-stdout',str(root/'server.jsonl'),'--exit-code','0','--output',str(root/'out.json')]
            completed=subprocess.run(command,capture_output=True,text=True)
            self.assertEqual((completed.returncode,completed.stderr),(0,''))
            self.assertFalse(json.loads((root/'out.json').read_text())['capabilityAccepted'])
            capture.write_text('YL_ABR_RESULT='+json.dumps(result)+'\n')
            command[-1]=str(root/'bad.json')
            truncated=subprocess.run(command,capture_output=True,text=True)
            self.assertEqual(truncated.returncode,2)
            self.assertFalse((root/'bad.json').exists())


if __name__=='__main__': unittest.main()

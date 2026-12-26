import unittest

from android_budget.verify_hls_seek import summarize


class HlsSeekTest(unittest.TestCase):
    def setUp(self):
        self.events = [dict(stage='started', seekable=True, audio=True)]
        self.captures = []
        for stage, position, marker in [('opening', 0, 0), ('initial', 1200, 1), ('seek', 6200, 2),
                                        ('seek', 1250, 1), ('seek', 3300, 3), ('seek', 0, 0)]:
            if stage == 'seek':
                self.events.append(dict(stage='seekPaused', targetMs=position, positionMs=position))
            pixel = [0xff0000, 0x00ff00, 0x0000ff, 0xffffff][marker]
            self.captures.append(dict(pixel=pixel))
            self.events.append(dict(stage='waiting', rgb=pixel, status='paused'))
            self.events.append(dict(stage=stage, positionMs=position, marker=marker, rgb=pixel, waitedMs=800))
            if stage == 'opening':
                self.events.append(dict(stage='firstPause', rebuffers=1, rebufferMs=400))
            if stage == 'initial':
                self.events.append(dict(stage='beforeSeeks'))
        self.events.extend([dict(stage='afterSeeks'), dict(stage='completed', positionMs=8000,
                            rebuffers=1, rebufferMs=400, reconnects=0), dict(passed=True)])

    def test_rejects_new_stalls_but_preserves_startup_cost(self):
        result = summarize(self.events, self.captures)
        self.assertTrue(result['passed'])
        self.assertEqual(400, result['startupWaitMs'])
        self.events[-2]['rebufferMs'] += 1
        self.assertFalse(summarize(self.events, self.captures)['passed'])

    def opening(self):
        self.events[0]['elapsedMs'] = 1800
        next(e for e in self.events if e.get('stage') == 'beforeSeeks')['elapsedMs'] = 4800
        return [dict(asset='hevc' + suffix, startMs=i * 200, runId='test',
                     timelineMode='first-get', outcome='complete', status=200, bodyBytesWritten=100)
                for i, suffix in enumerate(('.m3u8', '-init.mp4', '-0.m4s', '-1.m4s'))]

    def test_detects_duplicate_opening_even_after_one_second_but_excludes_back_seeks(self):
        requests = self.opening()
        requests.append(dict(requests[2], startMs=3100))
        self.assertTrue(summarize(self.events, self.captures, requests)['passed'])
        requests.insert(4, dict(requests[2], startMs=1400))
        result = summarize(self.events, self.captures, requests)
        self.assertFalse(result['passed'])
        self.assertEqual(100, result['opening']['duplicateBytes'])

    def test_requires_complete_opening_in_one_run(self):
        requests = self.opening()
        self.assertFalse(summarize(self.events, self.captures, requests[:-1])['passed'])
        for change in (dict(runId='other'), dict(timelineMode='manual'), dict(outcome='canceled')):
            with self.assertRaises(ValueError):
                summarize(self.events, self.captures, requests[:-1] + [dict(requests[-1], **change)])

    def test_resume_checks_the_requested_picture_and_its_own_segments(self):
        requests = self.opening()
        self.events[0]['startPositionMs'] = 2250
        self.assertFalse(summarize(self.events, self.captures, requests)['passed'])
        for i, (stage, pos, marker, pixel) in enumerate([
                ('opening', 2250, 2, 0x0000ff), ('initial', 3150, 3, 0xffffff)]):
            j = next(j for j, e in enumerate(self.events) if e.get('stage') == stage)
            self.events[j].update(positionMs=pos, marker=marker, rgb=pixel)
            self.events[j-1]['rgb'] = self.captures[i]['pixel'] = pixel
        self.assertFalse(summarize(self.events, self.captures, requests)['passed'])
        requests[2]['asset'], requests[3]['asset'] = 'hevc-2.m4s', 'hevc-3.m4s'
        self.assertTrue(summarize(self.events, self.captures, requests)['passed'])
        duplicate = dict(requests[2], startMs=1000)
        self.assertFalse(summarize(self.events, self.captures, requests + [duplicate])['passed'])
        self.events[2]['positionMs'] = 200
        self.assertFalse(summarize(self.events, self.captures, requests)['passed'])

    def test_rejects_black_samples_even_if_target_later_appears(self):
        self.captures.insert(0, dict(pixel=0))
        self.events.insert(1, dict(stage='waiting', rgb=0, status='paused'))
        result = summarize(self.events, self.captures)
        self.assertFalse(result['passed'])
        self.assertEqual(1, result['blackSamples'])

    def test_checks_capture_order_and_rejects_stale_pixels(self):
        with self.assertRaises(ValueError):
            summarize(self.events, self.captures[1:])
        self.captures[2]['pixel'] = 0x00ff00
        self.events[8]['rgb'] = 0x00ff00
        self.assertFalse(summarize(self.events, self.captures)['passed'])

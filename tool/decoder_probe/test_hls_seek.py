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

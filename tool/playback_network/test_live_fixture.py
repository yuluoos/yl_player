import hashlib
import http.client
from pathlib import Path
import shutil
import tempfile
import threading
import time
import unittest

from live_fixture import HEVC_SHA256, HEVC_SOURCE, LiveFixture, SOURCE_SHA256, shift_program_dates
from network_profile import Profile

ROOT = Path(__file__).resolve().parents[2]
SOURCE = ROOT / 'tool/consumer_fixtures/apple_flutter/Resources/h264_aac.flv'


class LiveFixtureTests(unittest.TestCase):
    def test_programme_shift_changes_only_dates_including_day_boundary(self):
        playlist = (b'#EXTM3U\r\n#EXT-X-PROGRAM-DATE-TIME:2026-01-01T00:00:01.125+0800\r\n'
                    b'#EXTINF:1.0,\r\nsegment8.ts\r\n'
                    b'#EXT-X-PROGRAM-DATE-TIME:2026-01-01T00:00:02.125+0800\r\n')
        shifted = shift_program_dates(playlist, -120)
        self.assertEqual(shifted, playlist.replace(b'2026-01-01T00:00', b'2025-12-31T23:58')
                         .replace(b'+0800', b'+08:00'))
        self.assertEqual(shift_program_dates(shifted, 120), playlist.replace(b'+0800', b'+08:00'))

    def test_programme_shift_is_limited_to_catch_up_streams(self):
        with tempfile.TemporaryDirectory() as temp:
            for enabled, seconds in [(False, 1), (True, 3601), (True, -3601)]:
                with self.assertRaisesRegex(ValueError, 'programme clock shift'):
                    LiveFixture('hls', SOURCE, Path(temp) / 'run', 'edge', 'ffmpeg',
                                hls_catch_up=enabled, program_shift_seconds=seconds)

    def test_catch_up_rejects_non_hls_source(self):
        with tempfile.TemporaryDirectory() as temp:
            with self.assertRaisesRegex(ValueError, 'requires HLS'):
                LiveFixture('flv', SOURCE, Path(temp) / 'run', 'invalid', 'ffmpeg', hls_catch_up=True)

    def test_window_only_rejects_programme_clock_and_flv(self):
        with tempfile.TemporaryDirectory() as temp:
            for protocol, options in [('flv', {}), ('hls', {'hls_catch_up': True}),
                                      ('hls', {'program_shift_seconds': 1})]:
                with self.assertRaises(ValueError):
                    LiveFixture(protocol, SOURCE, Path(temp) / 'run', 'window', 'ffmpeg',
                                hls_window_only=True, **options)

    @unittest.skipUnless(shutil.which('ffmpeg'), 'FFmpeg required for owned stream test')
    def test_shift_is_served_without_rewriting_the_publisher_clock(self):
        with tempfile.TemporaryDirectory() as temp:
            output = Path(temp) / 'run'
            fixture = LiveFixture('hls', SOURCE, output, 'shift', shutil.which('ffmpeg'),
                                  hls_catch_up=True, program_shift_seconds=-120)
            with fixture:
                path = output / 'live.m3u8'
                first = path.read_bytes().split(b'#EXT-X-PROGRAM-DATE-TIME:')[1].splitlines()[0]
                client = http.client.HTTPConnection('127.0.0.1', fixture.port, timeout=5)
                try:
                    client.request('GET', '/live.m3u8')
                    playlist = client.getresponse().read()
                finally:
                    client.close()
                self.assertIn(shift_program_dates(b'#EXT-X-PROGRAM-DATE-TIME:' + first, -120), playlist)
                self.assertNotIn(first, playlist)
                self.assertIn(first, path.read_bytes())
            self.assertTrue(fixture.receipt['cleaned'])
            self.assertEqual(fixture.receipt['programShiftSeconds'], -120)

    @unittest.skipUnless(shutil.which('ffmpeg'), 'FFmpeg required for owned stream test')
    def test_programme_clock_is_opt_in(self):
        for enabled, window_only in ((False, False), (True, False), (False, True)):
            with self.subTest(enabled=enabled, window_only=window_only), tempfile.TemporaryDirectory() as temp:
                output = Path(temp) / 'run'
                fixture = LiveFixture('hls', SOURCE, output, 'edge', shutil.which('ffmpeg'),
                                      hls_catch_up=enabled, hls_window_only=window_only)
                with fixture:
                    playlist = (output / 'live.m3u8').read_text()
                    self.assertEqual('#EXT-X-PROGRAM-DATE-TIME:' in playlist, enabled)
                self.assertTrue(fixture.receipt['cleaned'])
                self.assertEqual(fixture.receipt.get('hlsWindowSegments'), 36 if enabled or window_only else None)
                if enabled or window_only:
                    self.assertEqual(fixture.receipt['programDateTime'], enabled)

    def test_hevc_requires_explicit_hls_and_its_own_source(self):
        with tempfile.TemporaryDirectory() as temp:
            for protocol, source, enabled in [('hls', SOURCE, True), ('hls', HEVC_SOURCE, False),
                                              ('flv', HEVC_SOURCE, True)]:
                with self.subTest(protocol=protocol, source=source), self.assertRaises(ValueError):
                    LiveFixture(protocol, source, Path(temp) / 'reject', 'wrong', 'ffmpeg',
                                hls_hevc=enabled)
            self.assertFalse((Path(temp) / 'reject').exists())

    @unittest.skipUnless(shutil.which('ffmpeg'), 'FFmpeg required for owned stream test')
    def test_hevc_playlist_records_actual_media_identity(self):
        with tempfile.TemporaryDirectory() as temp:
            output = Path(temp) / 'run'
            with LiveFixture('hls', HEVC_SOURCE, output, 'hevc', shutil.which('ffmpeg'),
                             hls_hevc=True) as fixture:
                self.assertIn('segment0.ts', (output / 'live.m3u8').read_text())
                self.assertGreater((output / 'segment0.ts').stat().st_size, 0)
            self.assertEqual(HEVC_SHA256, fixture.receipt['sourceSha256'])
            self.assertTrue(fixture.receipt['cleaned'])

    def test_source_identity_is_checked_before_starting_children(self):
        with tempfile.TemporaryDirectory() as temp:
            source = Path(temp) / 'wrong.flv'
            source.write_bytes(b'not the owned fixture')
            with self.assertRaises(ValueError):
                LiveFixture('flv', source, Path(temp) / 'run', 'identity', 'ffmpeg')
            self.assertFalse((Path(temp) / 'run').exists())

    @unittest.skipUnless(shutil.which('ffmpeg'), 'FFmpeg required for owned stream test')
    def test_finite_stream_cleanup_and_first_get_clock(self):
        with tempfile.TemporaryDirectory() as temp:
            fixture = LiveFixture('flv', SOURCE, Path(temp) / 'run', 'cleanup', shutil.which('ffmpeg'))
            with fixture:
                client = http.client.HTTPConnection('127.0.0.1', fixture.port, timeout=5)
                client.request('HEAD', '/live.flv')
                response = client.getresponse()
                self.assertEqual(response.status, 200)
                self.assertEqual(response.getheader('X-Yl-Timeline-State'), 'pending')
                self.assertIsNone(response.getheader('X-Yl-Request-Id'))
                response.read()
                client.request('GET', '/../private.flv')
                response = client.getresponse()
                self.assertEqual(response.status, 404)
                response.read()
                self.assertFalse(fixture.started)
                client.request('GET', '/live.flv')
                response = client.getresponse()
                self.assertEqual(response.read(3), b'FLV')
                self.assertEqual(response.getheader('X-Yl-Media-SHA256'), SOURCE_SHA256)
                self.assertEqual(response.getheader('X-Yl-Request-Id'), str(fixture.records[0]['id']))
                self.assertTrue(fixture.started)
                self.assertTrue(any(p.poll() is None for p in fixture.children))
                # Exiting must cancel a stream even while its reader remains open.
            client.close()
            self.assertTrue(all(p.poll() is not None for p in fixture.children))
            self.assertFalse(fixture.thread.is_alive())
            self.assertTrue(fixture.receipt['cleaned'])
            self.assertGreater(fixture.receipt['requests'][0]['bytes'], 0)

    @unittest.skipUnless(shutil.which('ffmpeg'), 'FFmpeg required for owned stream test')
    def test_shutdown_interrupts_zero_bandwidth(self):
        with tempfile.TemporaryDirectory() as temp:
            profile = Profile({'id': 'owned-stall-v1', 'steps': [
                {'atMs': 0, 'bytesPerSecond': 0, 'latencyMs': 0}]})
            fixture = LiveFixture('flv', SOURCE, Path(temp) / 'run', 'stall', shutil.which('ffmpeg'), profile=profile)
            with fixture:
                client = http.client.HTTPConnection('127.0.0.1', fixture.port, timeout=5)
                client.request('GET', '/live.flv')
                response = client.getresponse()
                self.assertEqual(response.status, 200)
                time.sleep(.1)
                start = time.monotonic()
            client.close()
            self.assertLess(time.monotonic() - start, 4)
            self.assertTrue(fixture.receipt['cleaned'])


if __name__ == '__main__':
    unittest.main()

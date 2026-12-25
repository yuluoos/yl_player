import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

from network_profile import load_assets
from prepare_hls_seek import prepare


class HlsSeekTest(unittest.TestCase):
    @unittest.skipUnless(shutil.which('ffmpeg'), 'FFmpeg required for owned stream test')
    def test_both_vod_playlists_decode_two_rgbw_sequences(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder) / 'media'
            prepare(root)
            assets = load_assets(root)
            self.assertEqual(20, len(assets))
            for codec in ('avc', 'hevc'):
                with self.subTest(codec=codec):
                    playlist = f'{codec}.m3u8'
                    self.assertIn(b'#EXT-X-PLAYLIST-TYPE:VOD', assets[playlist])
                    pixels = subprocess.check_output([
                        'ffmpeg', '-nostdin', '-v', 'error', '-i', root / playlist,
                        '-vf', 'fps=1,scale=1:1', '-pix_fmt', 'rgb24', '-f', 'rawvideo', '-',
                    ], timeout=15)
                    expected = bytes.fromhex('ff0000 00ff00 0000ff ffffff') * 2
                    self.assertEqual(len(expected), len(pixels))
                    self.assertTrue(all(abs(x - y) <= 40 for x, y in zip(pixels, expected)))
            with self.assertRaises(FileExistsError):
                prepare(root)

import hashlib
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
import zipfile


ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tool"))
from consumer_fixtures.android.verify_release import ABIS, verify


class ReleaseApkTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.apk = Path(folder.name) / 'app-release-unsigned.apk'
        self.mapping = Path(folder.name) / 'mapping.txt'
        self.mapping.write_text('# compiler: R8\n')
        self.entries = {
            f'lib/{abi}/{name}': abi.encode()
            for abi in ABIS for name in ('libapp.so', 'libflutter.so', 'libyl_player_ffmpeg.so')
        }
        self.entries['classes2.dex'] = b'Ldev/ylplayer/yl_player_android/YlFfmpegBridge;'
        self.libraries = {abi: {'sha256': hashlib.sha256(abi.encode()).hexdigest()} for abi in ABIS}

    def check_apk(self):
        with zipfile.ZipFile(self.apk, 'w') as archive:
            for name, data in self.entries.items():
                archive.writestr(name, data)
        return verify(self.apk, self.mapping, self.libraries)

    def test_three_abi_release(self):
        result = self.check_apk()
        self.assertEqual(len(result['jniSha256']), 3)
        self.assertEqual(result['sha256'], hashlib.sha256(self.apk.read_bytes()).hexdigest())

    def test_rejects_wrong_jni_bytes(self):
        self.entries['lib/arm64-v8a/libyl_player_ffmpeg.so'] = b'wrong'
        with self.assertRaisesRegex(ValueError, 'digest mismatch'):
            self.check_apk()

    def test_rejects_incomplete_apk(self):
        for path in list(self.entries):
            with self.subTest(path=path):
                data = self.entries.pop(path)
                with self.assertRaises(ValueError):
                    self.check_apk()
                self.entries[path] = data

    def test_rejects_missing_r8_mapping(self):
        self.mapping.unlink()
        with self.assertRaisesRegex(ValueError, 'R8'):
            self.check_apk()

    def test_rejects_stripped_bridge_despite_packaged_libraries(self):
        self.entries['classes2.dex'] = b'Lother/Class;'
        with self.assertRaisesRegex(ValueError, 'YlFfmpegBridge'):
            self.check_apk()


class ConsumerGateTests(unittest.TestCase):
    def test_lists_the_five_independent_build_cases(self):
        environment = dict(os.environ, YL_REPO_ROOT=str(ROOT))
        result = subprocess.run(
            ["sh", str(ROOT / "tool/check_consumers.sh"), "--list"],
            cwd=ROOT,
            env=environment,
            text=True,
            capture_output=True,
        )

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            result.stdout.splitlines(),
            [
                "android",
                "ios-cocoapods",
                "macos-cocoapods",
                "ios-swiftpm",
                "macos-swiftpm",
            ],
        )


if __name__ == "__main__":
    unittest.main(verbosity=2)

import hashlib
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile


ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tool"))
from consumer_fixtures.android import verify_release
from consumer_fixtures.android.verify_release import ABIS, verify


def dex_class(descriptor, methods, flags='0x0011'):
    return f"  Class descriptor  : '{descriptor}'\n" + ''.join(
        f"      name          : '{name}'\n      type          : '{signature}'\n"
        f"      access        : {flags}\n" for name, signature in methods.items()
    )


class ReleaseApkTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.apk = Path(folder.name) / 'app-release-unsigned.apk'
        self.mapping = Path(folder.name) / 'mapping.txt'
        self.mapping.write_text(
            '# compiler: R8\n'
            'dev.ylplayer.yl_player_android.YlFileByteSource -> a.b:\n'
            'dev.ylplayer.yl_player_android.YlFailureRecordingByteSource -> q:\n'
            'dev.ylplayer.yl_player_android.YlSoftwareDecodeBudget -> z:\n'
        )
        self.entries = {
            f'lib/{abi}/{name}': abi.encode()
            for abi in ABIS for name in ('libapp.so', 'libflutter.so', 'libyl_player_ffmpeg.so')
        }
        self.entries['classes2.dex'] = b'Ldev/ylplayer/yl_player_android/YlFfmpegBridge;'
        export = 'Java_dev_ylplayer_yl_1player_1android_YlFfmpegBridge_nativeClose'
        self.libraries = {abi: {'sha256': hashlib.sha256(abi.encode()).hexdigest(),
                                'jniExports': [export]} for abi in ABIS}
        source = {'read': '(Ljava/nio/ByteBuffer;)I', 'seek': '(JI)J', 'seekTime': '(J)J'}
        self.dump = (
            dex_class('Ldev/ylplayer/yl_player_android/YlFfmpegBridge;', {'nativeClose': '(J)V'}, '0x0111')
            + dex_class('La/b;', source) + dex_class('Lq;', source)
            + dex_class('Lz;', {'reserveNative': '(JI)J', 'releaseNative': '(J)V'})
        )

    def check_apk(self):
        with zipfile.ZipFile(self.apk, 'w') as archive:
            for name, data in self.entries.items():
                archive.writestr(name, data)
        with patch.object(verify_release, 'inspect_apk', return_value=self.dump):
            return verify(self.apk, self.mapping, self.libraries)

    def test_three_abi_release(self):
        result = self.check_apk()
        self.assertEqual(len(result['jniSha256']), 3)
        self.assertEqual(result['nativeMethodCount'], 1)
        self.assertTrue(result['jniCallbacksVerified'])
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

    def test_rejects_bridge_reference_without_class_definition(self):
        self.dump = self.dump.replace('YlFfmpegBridge;', 'Other;')
        with self.assertRaisesRegex(ValueError, 'YlFfmpegBridge'):
            self.check_apk()

    def test_rejects_non_native_bridge_and_mismatched_abi(self):
        self.libraries['x86_64']['jniExports'] = []
        with self.assertRaisesRegex(ValueError, 'x86_64'):
            self.check_apk()
        self.dump = self.dump.replace('0x0111', '0x0011')
        with self.assertRaisesRegex(ValueError, 'arm64-v8a'):
            self.check_apk()

    def test_rejects_changed_callbacks_even_when_another_class_has_them(self):
        original = self.dump
        for before, after, expected in [
            ("'seekTime'", "'a'", 'YlFileByteSource'),
            ('(Ljava/nio/ByteBuffer;)I', '(Ljava/nio/ByteBuffer;)J', 'YlFileByteSource'),
            ('0x0011', '0x0019', 'YlFileByteSource'),
            ('0x0011', '0x0401', 'YlFileByteSource'),
            ('releaseNative', 'release', 'YlSoftwareDecodeBudget'),
            ('(JI)J', '(JI)I', 'YlFileByteSource'),
            ('Lq;', 'Lx;', 'DEX class'),
        ]:
            with self.subTest(before=before, after=after):
                self.dump = original.replace(before, after, 1)
                with self.assertRaisesRegex(ValueError, expected):
                    self.check_apk()

    def test_rejects_missing_network_callback_and_budget_reservation(self):
        original = self.dump
        for name, method, receiver in [('Lq;', 'read', 'YlFailureRecordingByteSource'),
                                       ('Lz;', 'reserveNative', 'YlSoftwareDecodeBudget')]:
            with self.subTest(receiver=receiver):
                prefix, suffix = original.split(name)
                self.dump = prefix + name + suffix.replace(method, 'renamed', 1)
                with self.assertRaisesRegex(ValueError, receiver):
                    self.check_apk()

    def test_alignment_failure_stops_before_dex_inspection(self):
        tools = self.apk.parent / 'build-tools/36.0.0'
        tools.mkdir(parents=True)
        for name in ('zipalign', 'dexdump'):
            (tools / name).touch()
        with patch.dict(os.environ, ANDROID_HOME=str(self.apk.parent)), \
                patch.object(subprocess, 'run', side_effect=subprocess.CalledProcessError(1, 'zipalign')) as run:
            with self.assertRaises(subprocess.CalledProcessError):
                verify_release.inspect_apk(self.apk)
            run.assert_called_once_with([tools / 'zipalign', '-c', '-P', '16', '4', self.apk], check=True)

    def test_rejects_missing_receiver_mapping(self):
        self.mapping.write_text('# compiler: R8\n')
        with self.assertRaisesRegex(ValueError, 'JNI receiver'):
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

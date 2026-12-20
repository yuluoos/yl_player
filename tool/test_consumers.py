import hashlib
import io
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile


ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tool"))
from consumer_fixtures.android import split_playback, tvs_node, verify_release
from consumer_fixtures.android.verify_release import ABIS, verify


def shared_object(abi, alignments=(16384,), address=0):
    # Minimal ELF shared object with a program header for each load segment.
    bits, machine = {'arm64-v8a': (2, 183), 'armeabi-v7a': (1, 40), 'x86_64': (2, 62)}[abi]
    ident = b'\x7fELF' + bytes([bits, 1, 1])
    if bits == 2:
        header = struct.pack('<16sHHIQQQIHHHHHH', ident, 3, machine, 1, 0, 64, 0, 0,
                             64, 56, len(alignments), 0, 0, 0)
        return header + b''.join(struct.pack('<IIQQQQQQ', 1, 5, 0, address, 0, 32, 32, align)
                                 for align in alignments)
    header = struct.pack('<16sHHIIIIIHHHHHH', ident, 3, machine, 1, 0, 52, 0, 0,
                         52, 32, len(alignments), 0, 0, 0)
    return header + b''.join(struct.pack('<IIIIIIII', 1, 0, address, 0, 32, 32, 5, align)
                             for align in alignments)


def dex_class(descriptor, methods, flags='0x0011'):
    return f"  Class descriptor  : '{descriptor}'\n" + ''.join(
        f"      name          : '{name}'\n      type          : '{signature}'\n"
        f"      access        : {flags}\n" for name, signature in methods.items()
    )


class ReleaseInputs(unittest.TestCase):
    asset = 'package:yl_player_source_resolver/src/native_runtime.dart'
    manifest = 'assets/flutter_assets/NativeAssetsManifest.json'
    runtime = 'libyl_script_runtime.so'

    def add_resolver(self):
        self.assets = {target: {self.asset: ['absolute', self.runtime]}
                       for target in ('android_arm', 'android_arm64', 'android_x64')}
        self.entries[self.manifest] = json.dumps({'format-version': [1, 0, 0], 'native-assets': self.assets})
        for abi in ABIS:
            self.entries[f'lib/{abi}/{self.runtime}'] = shared_object(abi)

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
            f'lib/{abi}/{name}': shared_object(abi)
            for abi in ABIS for name in ('libapp.so', 'libflutter.so', 'libyl_player_ffmpeg.so')
        }
        self.entries['classes2.dex'] = b'Ldev/ylplayer/yl_player_android/YlFfmpegBridge;'
        export = 'Java_dev_ylplayer_yl_1player_1android_YlFfmpegBridge_nativeClose'
        self.libraries = {abi: {'sha256': hashlib.sha256(shared_object(abi)).hexdigest(),
                                'jniExports': [export]} for abi in ABIS}
        source = {'read': '(Ljava/nio/ByteBuffer;)I', 'seek': '(JI)J', 'seekTime': '(J)J'}
        self.dump = (
            dex_class('Ldev/ylplayer/yl_player_android/YlFfmpegBridge;', {'nativeClose': '(J)V'}, '0x0111')
            + dex_class('La/b;', source) + dex_class('Lq;', source)
            + dex_class('Lz;', {'reserveNative': '(JI)J', 'releaseNative': '(J)V'})
        )


class TvsNodeTests(ReleaseInputs):
    def test_staging_checks_identity_and_never_overwrites(self):
        destination = self.apk.parent / 'libnode'
        with zipfile.ZipFile(self.apk, 'w') as archive:
            for abi in ABIS:
                archive.writestr(f'bin/{abi}/libnode.so', shared_object(abi))
            archive.writestr('../other', b'unrelated')
        with self.assertRaisesRegex(ValueError, 'SHA-256'):
            tvs_node.stage(self.apk, destination)
        self.assertFalse(destination.exists())
        with patch.object(tvs_node, 'ARCHIVE_SHA256', hashlib.sha256(self.apk.read_bytes()).hexdigest()):
            tvs_node.stage(self.apk, destination)
            self.assertFalse((destination.parent / 'other').exists())
            for abi in ABIS:
                self.assertEqual((destination / abi / 'libnode.so').read_bytes(), shared_object(abi))
            with self.assertRaises(FileExistsError):
                tvs_node.stage(self.apk, destination)

    def test_bad_last_abi_leaves_no_partial_runtime(self):
        destination = self.apk.parent / 'libnode'
        with zipfile.ZipFile(self.apk, 'w') as archive:
            for abi in ABIS:
                archive.writestr(f'bin/{abi}/libnode.so',
                                 shared_object(abi, (16384, 4096) if abi == ABIS[-1] else (16384,)))
        with patch.object(tvs_node, 'ARCHIVE_SHA256', hashlib.sha256(self.apk.read_bytes()).hexdigest()):
            with self.assertRaisesRegex(ValueError, '16 KiB'):
                tvs_node.stage(self.apk, destination)
        self.assertFalse(destination.exists())

    def audit(self, bundle=False):
        with zipfile.ZipFile(self.apk, 'w') as archive:
            for name, data in self.entries.items():
                archive.writestr(('base/' if bundle else '') + name, data)
        pins = {abi: self.libraries[abi]['sha256'] for abi in ABIS}
        with zipfile.ZipFile(self.apk) as archive, patch.object(tvs_node, 'STRIPPED', pins):
            return tvs_node.audit(archive, ABIS, self.libraries, bundle=bundle)

    def test_release_checks_consumer_libraries_and_pins(self):
        for abi in ABIS:
            for name in ('libc++_shared.so', 'libnode.so', 'libnode_bridge.so'):
                self.entries[f'lib/{abi}/{name}'] = shared_object(abi)
        self.entries['lib/armeabi-v7a/libnode_bridge.so'] = shared_object('armeabi-v7a', (4096,))
        self.assertEqual(self.audit(), self.audit(bundle=True))
        for abi in ('arm64-v8a', 'x86_64'):
            with self.subTest(abi=abi):
                path = f'lib/{abi}/libextra.so'
                self.entries[path] = shared_object(abi, (16384, 4096))
                with self.assertRaisesRegex(ValueError, '16 KiB'):
                    self.audit(bundle=True)
                del self.entries[path]
        path = 'lib/arm64-v8a/libnode.so'
        self.entries[path] += b'changed'
        with self.assertRaisesRegex(ValueError, 'packaged Node'):
            self.audit()
        del self.entries[path]
        with self.assertRaisesRegex(ValueError, 'Missing TVS'):
            self.audit(bundle=True)


class ResolverTests(ReleaseInputs):
    def setUp(self):
        super().setUp()
        self.add_resolver()
        self.symbols = {f'yl_js_{s}' for s in ('start', 'status', 'take_request', 'reply',
                                               'result', 'cancel', 'destroy', 'free')}

    def check_runtime(self):
        with zipfile.ZipFile(self.apk, 'w') as archive:
            for name, data in self.entries.items():
                archive.writestr(name, data)
        with zipfile.ZipFile(self.apk) as archive:
            return verify_release.verify_resolver(archive)

    def test_requires_every_mapping_and_runtime(self):
        with patch.object(verify_release, 'dynamic_functions', return_value=self.symbols):
            self.assertEqual(len(self.check_runtime()), 3)
            path = f'lib/x86_64/{self.runtime}'
            del self.entries[path]
            with self.assertRaisesRegex(ValueError, 'x86_64'):
                self.check_runtime()
            self.entries[path] = shared_object('x86_64')
            self.assets['android_arm'][self.asset][1] = 'libapp.so'
            self.entries[self.manifest] = json.dumps({'format-version': [1, 0, 0], 'native-assets': self.assets})
            with self.assertRaisesRegex(ValueError, 'android_arm'):
                self.check_runtime()

    def test_requires_defined_exports_on_last_abi(self):
        with patch.object(verify_release, 'dynamic_functions',
                          side_effect=[self.symbols, self.symbols, self.symbols - {'yl_js_cancel'}]):
            with self.assertRaisesRegex(ValueError, 'x86_64.*yl_js_cancel'):
                self.check_runtime()

    def test_rejects_ambiguous_native_assets(self):
        self.entries[self.manifest] = self.entries[self.manifest].replace(
            '"android_arm":', '"android_arm": {}, "android_arm":')
        with self.assertRaisesRegex(ValueError, 'Duplicate key'):
            self.check_runtime()

    def test_undefined_hidden_and_data_symbols_do_not_count(self):
        dump = (' 77: 0000  20 FUNC GLOBAL DEFAULT 12 yl_js_start\n'
                ' 78: 0000   0 FUNC GLOBAL DEFAULT UND yl_js_cancel\n'
                ' 79: 0000   8 OBJECT GLOBAL DEFAULT 12 yl_js_status\n'
                ' 80: 0000  12 FUNC GLOBAL HIDDEN 12 yl_js_free\n')
        self.assertEqual(verify_release.parse_dynamic_functions(dump), {'yl_js_start'})


class ReleaseApkTests(ReleaseInputs):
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
        self.assertEqual(result['elf16KiBCount'], 9)
        self.assertEqual(result['sha256'], hashlib.sha256(self.apk.read_bytes()).hexdigest())

    def test_checks_every_load_segment_including_additional_libraries(self):
        for abi in ABIS:
            with self.subTest(abi=abi):
                path = f'lib/{abi}/libextra.so'
                self.entries[path] = shared_object(abi, (65536, 4096))
                with self.assertRaisesRegex(ValueError, '16 KiB.*libextra.so'):
                    self.check_apk()
                self.entries[path] = shared_object(abi, (65536, 16384))
                self.assertEqual(self.check_apk()['elf16KiBCount'], 10)
                del self.entries[path]

    def test_rejects_invalid_or_incompatible_elf(self):
        abi = 'arm64-v8a'
        bad_size = bytearray(shared_object(abi))
        struct.pack_into('<Q', bad_size, 64 + 32, len(bad_size) + 1)
        for problem, content in {
            'not ELF': b'stub',
            'machine': shared_object('x86_64'),
            'class': shared_object('armeabi-v7a'),
            'no segments': shared_object(abi, ()),
            'short program table': shared_object(abi)[:-1],
            'invalid size': bad_size,
            'not a power of two': shared_object(abi, (24576,)),
            'incongruent offset': shared_object(abi, address=4096),
        }.items():
            with self.subTest(problem=problem):
                self.entries[f'lib/{abi}/libflutter.so'] = content
                with self.assertRaisesRegex(ValueError, 'libflutter.so'):
                    self.check_apk()

    def test_allows_nonzero_offset_and_ignores_non_load_alignment(self):
        # Only the difference between p_vaddr and p_offset must be aligned.
        data = bytearray(shared_object('arm64-v8a', (16384, 8), address=16384 + 16))
        struct.pack_into('<Q', data, 64 + 8, 16)
        struct.pack_into('<I', data, 64 + 56, 4)  # PT_NOTE
        self.entries['lib/arm64-v8a/libapp.so'] = data
        self.assertEqual(self.check_apk()['elf16KiBCount'], 9)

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


class ReleaseBundleTests(ReleaseInputs):
    def setUp(self):
        super().setUp()
        self.root = self.apk.parent
        self.variants = []
        self.splits = {}
        for sdk in (24, 32):
            descriptions = []
            self.variants.append({
                'targeting': {'sdkVersionTargeting': {'value': [{'min': sdk}]}},
                'apkSet': [{'moduleMetadata': {'name': 'base'}, 'apkDescription': descriptions}],
            })
            for role in ('master', *ABIS):
                name = f'splits/{sdk}-{role}.apk'
                targeting = {}
                if role != 'master':
                    alias = role.replace('-', '_').upper()
                    targeting['abiTargeting'] = {'value': [{'alias': alias}]}
                descriptions.append({'path': name, 'targeting': targeting,
                                     'splitApkMetadata': {'isMasterSplit': role == 'master'}})
                self.splits[name] = {k: v for k, v in self.entries.items()
                                     if k.startswith(f'lib/{role}/') or (role == 'master' and k.endswith('.dex'))}

    def write_bundle(self, compressed=None):
        toc = {'bundletool': {'version': 'test'}, 'variant': self.variants}
        (self.root / 'toc.json').write_text(json.dumps(toc))
        with zipfile.ZipFile(self.root / 'app-release.aab', 'w') as bundle:
            bundle.write(self.mapping, 'BUNDLE-METADATA/com.android.tools.build.obfuscation/proguard.map')
            for name, data in self.entries.items():
                bundle.writestr(('base/dex/' if name.endswith('.dex') else 'base/') + name, data)
        with zipfile.ZipFile(self.root / 'consumer.apks', 'w') as archive:
            for path, entries in self.splits.items():
                contents = io.BytesIO()
                compression = zipfile.ZIP_DEFLATED if path == compressed else zipfile.ZIP_STORED
                with zipfile.ZipFile(contents, 'w', compression=compression) as apk:
                    for name, data in entries.items():
                        apk.writestr(name, data)
                archive.writestr(path, contents.getvalue())

    def check_bundle(self, *, compressed=None, resolver=None):
        self.write_bundle(compressed)
        with patch.object(verify_release, 'inspect_apk', return_value=self.dump) as inspect:
            result = verify_release.verify_bundle(self.root, self.mapping, self.libraries, resolver=resolver)
            self.assertEqual(inspect.call_count, len(self.splits))
            self.assertEqual(sum(call.kwargs['dex'] for call in inspect.call_args_list), len(self.variants))
            return result

    def test_checks_every_sdk_and_abi(self):
        self.assertEqual(self.check_bundle()['apkCount'], 8)

    def test_resolver_in_bundle_and_every_master(self):
        self.add_resolver()
        digests = {}
        for sdk in (24, 32):
            self.splits[f'splits/{sdk}-master.apk'][self.manifest] = self.entries[self.manifest]
            for abi in ABIS:
                name = f'lib/{abi}/{self.runtime}'
                self.splits[f'splits/{sdk}-{abi}.apk'][name] = self.entries[name]
                digests[name] = hashlib.sha256(self.entries[name]).hexdigest()
        self.assertEqual(self.check_bundle(resolver=digests)['apkCount'], 8)
        original = self.entries[self.manifest]
        self.entries[self.manifest] = original.replace('android_x64', 'android_x86')
        with self.assertRaisesRegex(ValueError, 'android_x64'):
            self.check_bundle(resolver=digests)
        self.entries[self.manifest] = original
        del self.splits['splits/32-master.apk'][self.manifest]
        with self.assertRaisesRegex(ValueError, 'NativeAssetsManifest.*API 32'):
            self.check_bundle(resolver=digests)
        self.entries[f'lib/x86_64/{self.runtime}'] += b'changed'
        with self.assertRaisesRegex(ValueError, 'resolver.*x86_64'):
            self.check_bundle(resolver=digests)

    def test_tvs_checks_resource_splits_and_compressed_native_payload(self):
        path = 'splits/en.apk'
        self.variants[0]['apkSet'][0]['apkDescription'].append({
            'path': path, 'targeting': {'languageTargeting': {'value': ['en']}},
            'splitApkMetadata': {},
        })
        self.splits[path] = {'resources.arsc': b'strings'}

        def check():
            self.write_bundle(compressed='splits/32-arm64-v8a.apk')
            with zipfile.ZipFile(self.root / 'app-release.aab') as bundle, \
                    patch.object(verify_release, 'inspect_apk') as inspect:
                result = tvs_node.audit_splits(self.root, bundle)
                self.assertEqual(inspect.call_count, result)
                return result

        self.assertEqual(check(), 9)
        self.splits[path]['classes.dex'] = b'unexpected'
        with self.assertRaisesRegex(ValueError, 'payload mismatch'):
            check()
        del self.splits[path]['classes.dex']
        del self.splits['splits/32-arm64-v8a.apk']['lib/arm64-v8a/libapp.so']
        with self.assertRaisesRegex(ValueError, 'payload mismatch'):
            check()
        del self.splits[path]
        with self.assertRaisesRegex(ValueError, 'split set'):
            check()

    def test_other_sdk_does_not_cover_a_missing_abi(self):
        self.variants[1]['apkSet'][0]['apkDescription'].pop()
        with self.assertRaisesRegex(ValueError, 'API 32.*x86_64'):
            self.check_bundle()

    def test_requires_the_minimum_sdk(self):
        self.variants.pop(0)
        with self.assertRaisesRegex(ValueError, 'API 24'):
            self.check_bundle()

    def test_declared_sdk_alternatives_need_a_corresponding_variant(self):
        self.variants[0]['targeting']['sdkVersionTargeting']['alternatives'] = [{'min': 29}]
        with self.assertRaisesRegex(ValueError, 'Missing SDK variants.*29'):
            self.check_bundle()

    def test_rejects_incomplete_or_stale_split_sets(self):
        self.splits.pop('splits/32-master.apk')
        with self.assertRaisesRegex(ValueError, 'targeting metadata'):
            self.check_bundle()

    def test_rejects_missing_library_mixed_abis_and_changed_dex(self):
        for role, entry, replacement in [
            ('arm64-v8a', 'lib/arm64-v8a/libyl_player_ffmpeg.so', None),
            ('armeabi-v7a', 'lib/x86_64/libapp.so', shared_object('x86_64')),
            ('master', 'classes2.dex', b'changed'),
        ]:
            path = f'splits/32-{role}.apk'
            original = self.splits[path].copy()
            if replacement is None:
                del self.splits[path][entry]
            else:
                self.splits[path][entry] = replacement
            with self.subTest(role=role), self.assertRaisesRegex(ValueError, f'API 32 {role}'):
                self.check_bundle()
            self.splits[path] = original

    def test_rejects_compressed_native_split(self):
        with self.assertRaisesRegex(ValueError, 'Compressed native library'):
            self.check_bundle(compressed='splits/32-arm64-v8a.apk')

    def test_rechecks_bundle_jni_callbacks(self):
        self.dump = self.dump.replace('releaseNative', 'a')
        with self.assertRaisesRegex(ValueError, 'YlSoftwareDecodeBudget'):
            self.check_bundle()


class SplitPlaybackTests(unittest.TestCase):
    def setUp(self):
        self.rows = [
            dict(file=name, engine='managedFallback' if name.endswith('.avi') else 'media3',
                 firstFrameMs=450, seekMs=2000, resumedMs=2750)
            for name in split_playback.SAMPLES
        ]

    def test_av1_rejection_requires_recovery_and_remaining_samples(self):
        split_playback.check_results(self.rows)
        self.rows[2] = dict(file='mkv-av1-opus.mkv', rejected='decoder.unavailable')
        split_playback.check_results(self.rows)
        with self.assertRaisesRegex(RuntimeError, 'Incomplete'):
            split_playback.check_results(self.rows[:3])
        self.rows[3]['rejected'] = 'decoder.unavailable'
        with self.assertRaisesRegex(RuntimeError, 'Unexpected rejection'):
            split_playback.check_results(self.rows)

    def test_wrong_engine_failed_seek_or_no_progress_fails(self):
        for field, value in [('engine', 'media3'), ('seekMs', 0), ('resumedMs', 2000)]:
            rows = [row.copy() for row in self.rows]
            rows[1][field] = value
            with self.subTest(field=field), self.assertRaisesRegex(RuntimeError, 'playback result'):
                split_playback.check_results(rows)

    def test_refuses_wrong_bundle_before_installation(self):
        with tempfile.TemporaryDirectory() as tmp:
            host = Path(tmp)
            directory = host / 'android/app/build/outputs/bundle/release'
            directory.mkdir(parents=True)
            (directory / 'toc.json').write_text('{"packageName":"other.app"}')
            with self.assertRaisesRegex(ValueError, 'Expected a bundle'):
                split_playback.verify(host)

    def test_never_replaces_a_preexisting_app(self):
        serial = 'emulator-5554'
        responses = ['1', '36', 'arm64-v8a', '16384', 'package:' + split_playback.PACKAGE]
        with patch.object(subprocess, 'check_output', side_effect=responses) as adb, \
                patch.object(split_playback, 'verify', return_value=(None, {'variants': {32: {}}})), \
                patch.object(split_playback, 'sign_splits', return_value=[]):
            with self.assertRaisesRegex(RuntimeError, 'Refusing to replace'):
                split_playback.run(None, serial)
        self.assertEqual(adb.call_count, 5)
        for call in adb.call_args_list:
            self.assertEqual(call.args[0][:4], ['adb', '-s', serial, 'shell'])

    def test_uninstalls_after_failed_device_check(self):
        responses = ['1', '36', 'arm64-v8a', '16384', '', 'Success', 'package:base.apk',
                     'wrong-digest base.apk', 'Success']
        with patch.object(subprocess, 'check_output', side_effect=responses) as adb, \
                patch.object(split_playback, 'verify', return_value=(None, {'variants': {32: {}}})), \
                patch.object(split_playback, 'sign_splits', return_value=[Path(__file__)]):
            with self.assertRaisesRegex(RuntimeError, 'Installed APKs differ'):
                split_playback.run(None, 'emulator-5554')
        self.assertEqual(adb.call_args.args[0][-2:], ['uninstall', split_playback.PACKAGE])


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

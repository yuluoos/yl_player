"""Check the minified independent Android consumer and its packaged JNI libraries."""
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import zipfile


ROOT = Path(__file__).resolve().parents[3]
MANIFEST = ROOT / 'packages/yl_player_android/android/src/main/jniLibs/bridge-artifact.json'
ABIS = ('arm64-v8a', 'armeabi-v7a', 'x86_64')
PACKAGE = 'dev.ylplayer.yl_player_android'
EXPORT_PREFIX = 'Java_dev_ylplayer_yl_1player_1android_YlFfmpegBridge_'
AVIO = {'read': '(Ljava/nio/ByteBuffer;)I', 'seek': '(JI)J', 'seekTime': '(J)J'}
BUDGET = {'reserveNative': '(JI)J', 'releaseNative': '(J)V'}


def inspect_apk(apk):
    default = 'Library/Android/sdk' if sys.platform == 'darwin' else 'Android/Sdk'
    sdk = Path(os.getenv('ANDROID_HOME') or os.getenv('ANDROID_SDK_ROOT') or Path.home() / default)
    versions = [p for p in (sdk / 'build-tools').glob('*')
                if re.fullmatch(r'\d+\.\d+\.\d+', p.name)
                and all((p / tool).is_file() for tool in ('dexdump', 'zipalign'))]
    if not versions:
        raise ValueError('Android SDK Build Tools with dexdump and zipalign required')
    tools = max(versions, key=lambda p: tuple(map(int, p.name.split('.'))))
    subprocess.run([tools / 'zipalign', '-c', '-P', '16', '4', apk], check=True)
    return subprocess.run([tools / 'dexdump', '-n', apk], check=True,
                          stdout=subprocess.PIPE, text=True, errors='replace').stdout


def verify_jni(dump, mapping, libraries):
    # The VM resolves the bridge by name. GetMethodID uses the concrete
    # receiver, whose class name R8 can change independently of its methods.
    receivers = {'YlFileByteSource': AVIO, 'YlFailureRecordingByteSource': AVIO,
                 'YlSoftwareDecodeBudget': BUDGET}
    mapped = {}
    with mapping.open() as source:
        for line in source:
            if line.startswith(PACKAGE + '.'):
                name, _, target = line.strip().rstrip(':').partition(' -> ')
                short = name[len(PACKAGE) + 1:]
                if short in receivers and target:
                    mapped[short] = target
    if mapped.keys() != receivers.keys():
        raise ValueError(f'Missing JNI receiver in R8 mapping: {sorted(receivers.keys() - mapped.keys())}')

    # Inspect definitions, not references from the DEX string table.
    classes = re.split(r"^  Class descriptor\s+: '([^']+)'", dump, flags=re.MULTILINE)
    bodies = dict(zip(classes[1::2], classes[2::2]))

    def methods(name):
        descriptor = 'L' + name.replace('.', '/') + ';'
        if descriptor not in bodies:
            raise ValueError(f'Missing release DEX class: {name}')
        for method, signature, flags in re.findall(
                r"name\s+: '([^']+)'\s+type\s+: '(\([^']+)'\s+access\s+: (0x[0-9a-fA-F]+)",
                bodies[descriptor]):
            access = int(flags, 16)
            if not access & (0x0008 | 0x0400):  # static or abstract
                yield method, signature, bool(access & 0x0100)  # native

    exports = {EXPORT_PREFIX + name for name, _, native in methods(PACKAGE + '.YlFfmpegBridge') if native}
    for abi in ABIS:
        expected = set(libraries[abi]['jniExports'])
        if not exports or exports != expected:
            raise ValueError(f'JNI methods differ for {abi}: {sorted(exports ^ expected)}')
    for name, required in receivers.items():
        actual = {(method, signature) for method, signature, native in methods(mapped[name]) if not native}
        missing = required.items() - actual
        if missing:
            raise ValueError(f'Missing JNI callbacks on {name}: {sorted(missing)}')
    return len(exports)


def verify(apk, mapping, libraries):
    if not mapping.is_file():
        raise ValueError('Missing release R8 mapping')
    with mapping.open('rb') as source:
        if source.readline().strip() != b'# compiler: R8':
            raise ValueError('Invalid release R8 mapping')
    expected = {f'lib/{abi}/libyl_player_ffmpeg.so': libraries[abi]['sha256'] for abi in ABIS}
    with zipfile.ZipFile(apk) as archive:
        names = archive.namelist()
        native = [name for name in names if name.endswith('/libyl_player_ffmpeg.so')]
        if sorted(native) != sorted(expected):
            raise ValueError(f'Unexpected release JNI entries: {native}')
        for name, digest in expected.items():
            if hashlib.sha256(archive.read(name)).hexdigest() != digest:
                raise ValueError(f'Release JNI digest mismatch: {name}')
        for abi in ABIS:
            for target in ('libapp.so', 'libflutter.so'):
                name = f'lib/{abi}/{target}'
                if names.count(name) != 1 or not archive.getinfo(name).file_size:
                    raise ValueError(f'Missing or duplicate Flutter library: {name}')
        if not any(re.fullmatch(r'classes\d*\.dex', name) for name in names):
            raise ValueError('Missing release DEX')
    native_count = verify_jni(inspect_apk(apk), mapping, libraries)
    return dict(apk=str(apk), sha256=hashlib.sha256(apk.read_bytes()).hexdigest(),
                jniSha256=expected, mapping=str(mapping), bridgeDescriptorPresent=True,
                nativeMethodCount=native_count, jniCallbacksVerified=True, zipalign16KiB=True)


if __name__ == '__main__':
    debug, release, mapping, result = map(Path, sys.argv[1:])
    try:
        verified = verify(release, mapping, json.loads(MANIFEST.read_text())['libraries'])
    except (OSError, KeyError, ValueError, zipfile.BadZipFile, subprocess.CalledProcessError) as error:
        sys.exit(f'Android release verification failed: {error}')
    receipt = dict(case='android', manager='flutter-gradle', compileSdk=36, minSdk=24,
                   java=17, apk=str(debug), release=verified)
    result.write_text(json.dumps(receipt, indent=2) + '\n')
    print('Android release APK verified with R8 mapping and three JNI/Flutter ABIs')

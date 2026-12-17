"""Check the minified independent Android consumer and its packaged JNI libraries."""
import hashlib
import json
from pathlib import Path
import re
import sys
import zipfile


ROOT = Path(__file__).resolve().parents[3]
MANIFEST = ROOT / 'packages/yl_player_android/android/src/main/jniLibs/bridge-artifact.json'
ABIS = ('arm64-v8a', 'armeabi-v7a', 'x86_64')
BRIDGE = b'Ldev/ylplayer/yl_player_android/YlFfmpegBridge;'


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
        # JNI exports resolve this exact class name. An unused plugin can be
        # stripped even when all of its shared libraries are still packaged.
        dex = (name for name in names if re.fullmatch(r'classes\d*\.dex', name))
        if not any(BRIDGE in archive.read(name) for name in dex):
            raise ValueError('Missing YlFfmpegBridge descriptor in release DEX')
    return dict(apk=str(apk), sha256=hashlib.sha256(apk.read_bytes()).hexdigest(),
                jniSha256=expected, mapping=str(mapping), bridgeDescriptorPresent=True)


if __name__ == '__main__':
    debug, release, mapping, result = map(Path, sys.argv[1:])
    try:
        verified = verify(release, mapping, json.loads(MANIFEST.read_text())['libraries'])
    except (OSError, KeyError, ValueError, zipfile.BadZipFile) as error:
        sys.exit(f'Android release verification failed: {error}')
    receipt = dict(case='android', manager='flutter-gradle', compileSdk=36, minSdk=24,
                   java=17, apk=str(debug), release=verified)
    result.write_text(json.dumps(receipt, indent=2) + '\n')
    print('Android release APK verified with R8 mapping and three JNI/Flutter ABIs')

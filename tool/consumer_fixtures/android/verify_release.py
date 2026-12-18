"""Check the minified independent Android consumer and its packaged JNI libraries."""
import hashlib
import json
import os
from pathlib import Path
import re
import struct
import subprocess
import sys
import zipfile


ROOT = Path(__file__).resolve().parents[3]
MANIFEST = ROOT / 'packages/yl_player_android/android/src/main/jniLibs/bridge-artifact.json'
# ELF class and e_machine for the Android consumer's supported ABIs.
ELF_ABIS = {'arm64-v8a': (2, 183), 'armeabi-v7a': (1, 40), 'x86_64': (2, 62)}
ABIS = tuple(ELF_ABIS)
PACKAGE = 'dev.ylplayer.yl_player_android'
EXPORT_PREFIX = 'Java_dev_ylplayer_yl_1player_1android_YlFfmpegBridge_'
AVIO = {'read': '(Ljava/nio/ByteBuffer;)I', 'seek': '(JI)J', 'seekTime': '(J)J'}
BUDGET = {'reserveNative': '(JI)J', 'releaseNative': '(J)V'}


def verify_elf(name, data):
    # zipalign checks the archive offset, not PT_LOAD inside a shared object.
    abi = name.split('/')[1]
    if abi not in ELF_ABIS:
        raise ValueError(f'Unexpected native ABI: {name}')
    elf_class, machine = ELF_ABIS[abi]
    if elf_class == 2:
        header = struct.Struct('<16sHHIQQQIHHHHHH')
        segment = struct.Struct('<IIQQQQQQ')
    else:
        header = struct.Struct('<16sHHIIIIIHHHHHH')
        segment = struct.Struct('<IIIIIIII')
    if len(data) < header.size:
        raise ValueError(f'Truncated ELF header: {name}')
    ident, kind, arch, _, _, start, _, _, _, size, count, *_ = header.unpack_from(data)
    if (ident[:7] != b'\x7fELF' + bytes([elf_class, 1, 1]) or kind != 3 or arch != machine
            or start < header.size or size != segment.size or start + count * size > len(data)):
        raise ValueError(f'Invalid ELF header or ABI: {name}')
    found = False
    for i in range(count):
        fields = segment.unpack_from(data, start + i * size)
        if fields[0] != 1:  # PT_LOAD
            continue
        found = True
        if elf_class == 2:
            _, _, offset, address, _, filesz, memsz, align = fields
        else:
            _, offset, address, _, filesz, memsz, _, align = fields
        if filesz > memsz or offset + filesz > len(data):
            raise ValueError(f'Invalid ELF load segment {i}: {name}')
        if align < 16384 or align & (align - 1) or (address - offset) % align:
            raise ValueError(f'ELF segment {i} incompatible with 16 KiB pages: {name} (align={align})')
    if not found:
        raise ValueError(f'Missing ELF load segments: {name}')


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
        for abi in ABIS:
            for target in ('libapp.so', 'libflutter.so'):
                name = f'lib/{abi}/{target}'
                if names.count(name) != 1 or not archive.getinfo(name).file_size:
                    raise ValueError(f'Missing or duplicate Flutter library: {name}')
        if not any(re.fullmatch(r'classes\d*\.dex', name) for name in names):
            raise ValueError('Missing release DEX')
        shared = [entry for entry in archive.infolist() if re.fullmatch(r'lib/[^/]+/[^/]+\.so', entry.filename)]
        for entry in shared:
            data = archive.read(entry)
            name = entry.filename
            if name in expected and hashlib.sha256(data).hexdigest() != expected[name]:
                raise ValueError(f'Release JNI digest mismatch: {name}')
            verify_elf(name, data)
    native_count = verify_jni(inspect_apk(apk), mapping, libraries)
    return dict(apk=str(apk), sha256=hashlib.sha256(apk.read_bytes()).hexdigest(),
                jniSha256=expected, mapping=str(mapping), bridgeDescriptorPresent=True,
                nativeMethodCount=native_count, jniCallbacksVerified=True, zipalign16KiB=True,
                elf16KiBCount=len(shared))


if __name__ == '__main__':
    debug, release, mapping, result = map(Path, sys.argv[1:])
    try:
        verified = verify(release, mapping, json.loads(MANIFEST.read_text())['libraries'])
    except (OSError, KeyError, ValueError, zipfile.BadZipFile, subprocess.CalledProcessError) as error:
        sys.exit(f'Android release verification failed: {error}')
    receipt = dict(case='android', manager='flutter-gradle', compileSdk=36, minSdk=24,
                   java=17, apk=str(debug), release=verified)
    result.write_text(json.dumps(receipt, indent=2) + '\n')
    print(f"Android release APK verified with R8, JNI and 16 KiB alignment for {verified['elf16KiBCount']} libraries")

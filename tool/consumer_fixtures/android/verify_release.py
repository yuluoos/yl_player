"""Check the minified Android APK and every device split produced from its AAB."""
import hashlib
import json
import os
from pathlib import Path
import re
import struct
import subprocess
import sys
import tempfile
import zipfile


ROOT = Path(__file__).resolve().parents[3]
MANIFEST = ROOT / 'packages/yl_player_android/android/src/main/jniLibs/bridge-artifact.json'
# ELF class and e_machine for the Android consumer's supported ABIs.
ELF_ABIS = {'arm64-v8a': (2, 183), 'armeabi-v7a': (1, 40), 'x86_64': (2, 62)}
ABIS = tuple(ELF_ABIS)
RESOLVER_TARGETS = {'arm64-v8a': 'android_arm64', 'armeabi-v7a': 'android_arm', 'x86_64': 'android_x64'}
RESOLVER_ASSET = 'package:yl_player_source_resolver/src/native_runtime.dart'
RESOLVER_LIB = 'libyl_script_runtime.so'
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


def build_tools():
    default = 'Library/Android/sdk' if sys.platform == 'darwin' else 'Android/Sdk'
    sdk = Path(os.getenv('ANDROID_HOME') or os.getenv('ANDROID_SDK_ROOT') or Path.home() / default)
    versions = [p for p in (sdk / 'build-tools').glob('*')
                if re.fullmatch(r'\d+\.\d+\.\d+', p.name)
                and all((p / tool).is_file() for tool in ('dexdump', 'zipalign'))]
    if not versions:
        raise ValueError('Android SDK Build Tools with dexdump and zipalign required')
    return max(versions, key=lambda p: tuple(map(int, p.name.split('.'))))


def inspect_apk(apk, *, dex=True):
    tools = build_tools()
    subprocess.run([tools / 'zipalign', '-c', '-P', '16', '4', apk], check=True)
    if not dex:
        return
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


def verify_mapping(mapping):
    if not mapping.is_file():
        raise ValueError('Missing release R8 mapping')
    with mapping.open('rb') as source:
        if source.readline().strip() != b'# compiler: R8':
            raise ValueError('Invalid release R8 mapping')


def payload(archive, *, bundle=False):
    """Normalize base module paths to their installed APK paths."""
    files = {}
    for entry in archive.infolist():
        name = entry.filename
        if bundle:
            if not name.startswith(('base/dex/', 'base/lib/')):
                continue
            name = name.removeprefix('base/').removeprefix('dex/')
        if not re.fullmatch(r'lib/[^/]+/[^/]+[.]so|classes[0-9]*[.]dex', name):
            if name.endswith('/libyl_player_ffmpeg.so'):
                raise ValueError(f'Unexpected release JNI entry: {name}')
            continue
        if name in files or not entry.file_size:
            raise ValueError(f'Empty or duplicate release entry: {name}')
        files[name] = entry
    return files


def verify_module(archive, libraries, *, bundle=False):
    files = payload(archive, bundle=bundle)
    expected = {f'lib/{abi}/libyl_player_ffmpeg.so': libraries[abi]['sha256'] for abi in ABIS}
    native = {name for name in files if name.endswith('/libyl_player_ffmpeg.so')}
    if native != set(expected):
        raise ValueError(f'Unexpected release JNI entries: {sorted(native)}')
    for abi in ABIS:
        for target in ('libapp.so', 'libflutter.so'):
            if f'lib/{abi}/{target}' not in files:
                raise ValueError(f'Missing Flutter library: lib/{abi}/{target}')
    if not any(name.endswith('.dex') for name in files):
        raise ValueError('Missing release DEX')
    digests = {}
    for name, entry in files.items():
        data = archive.read(entry)
        digests[name] = hashlib.sha256(data).hexdigest()
        if name in expected and digests[name] != expected[name]:
            raise ValueError(f'Release JNI digest mismatch: {name}')
        if name.endswith('.so'):
            verify_elf(name, data)
    return expected, digests


def verify_resolver_manifest(archive, *, bundle=False, split=None):
    def unique_keys(pairs):
        result = dict(pairs)
        if len(result) != len(pairs):
            raise ValueError(f'Duplicate key in {name} in {location}')
        return result

    location = split or archive.filename
    name = ('base/' if bundle else '') + 'assets/flutter_assets/NativeAssetsManifest.json'
    if archive.namelist().count(name) != 1:
        raise ValueError(f'Expected one {name} in {location}')
    manifest = json.loads(archive.read(name), object_pairs_hook=unique_keys)
    if not isinstance(manifest, dict) or manifest.get('format-version') != [1, 0, 0]:
        raise ValueError(f'Unsupported {name} format')
    assets = manifest.get('native-assets')
    for abi in ABIS:
        target = RESOLVER_TARGETS[abi]
        entries = assets.get(target) if isinstance(assets, dict) else None
        if not isinstance(entries, dict) or entries.get(RESOLVER_ASSET) != ['absolute', RESOLVER_LIB]:
            raise ValueError(f'Invalid resolver binding for {target} in {location}')


def parse_dynamic_functions(dump):
    return set(re.findall(r'^\s*\d+:\s+\w+\s+\d+\s+FUNC\s+GLOBAL\s+DEFAULT\s+\d+\s+(\w+)\s*$',
                          dump, re.MULTILINE))


def dynamic_functions(data):
    ndk = build_tools().parents[1] / 'ndk'
    readers = sorted(ndk.glob('*/toolchains/llvm/prebuilt/*/bin/llvm-readelf'))
    if not readers:
        raise ValueError('Android NDK with llvm-readelf required')
    with tempfile.TemporaryDirectory() as work:
        library = Path(work) / RESOLVER_LIB
        library.write_bytes(data)
        dump = subprocess.run([readers[-1], '--dyn-syms', '--wide', library], check=True,
                              stdout=subprocess.PIPE, text=True).stdout
    return parse_dynamic_functions(dump)


def verify_resolver(archive):
    verify_resolver_manifest(archive)
    bindings = (ROOT / 'packages/yl_player_source_resolver/lib/src/native_runtime.dart').read_text()
    symbols = set(re.findall(r"symbol:\s*'(\w+)',\s*assetId:\s*_asset", bindings))
    if (not symbols or len(symbols) != bindings.count('@Native<')
            or f"const _asset = '{RESOLVER_ASSET}';" not in bindings):
        raise ValueError('Cannot identify resolver Dart bindings')
    digests = {}
    for abi in ABIS:
        name = f'lib/{abi}/{RESOLVER_LIB}'
        if archive.namelist().count(name) != 1:
            raise ValueError(f'Expected one resolver library: {name}')
        data = archive.read(name)
        missing = symbols - dynamic_functions(data)
        if missing:
            raise ValueError(f'Missing resolver exports for {abi}: {sorted(missing)}')
        digests[name] = hashlib.sha256(data).hexdigest()
    return digests


def verify(apk, mapping, libraries, *, require_resolver=False):
    verify_mapping(mapping)
    with zipfile.ZipFile(apk) as archive:
        expected, digests = verify_module(archive, libraries)
        resolver = verify_resolver(archive) if require_resolver else None
    native_count = verify_jni(inspect_apk(apk), mapping, libraries)
    return dict(apk=str(apk), sha256=hashlib.sha256(apk.read_bytes()).hexdigest(),
                jniSha256=expected, resolverSha256=resolver, mapping=str(mapping), bridgeDescriptorPresent=True,
                nativeMethodCount=native_count, jniCallbacksVerified=True, zipalign16KiB=True,
                elf16KiBCount=sum(name.endswith('.so') for name in digests))


def split_groups(toc):
    # This consumer has one base module. Each SDK variant must be independently
    # installable for every supported ABI, even when another variant is complete.
    aliases = {abi.upper().replace('-', '_'): abi for abi in ABIS}
    groups = {}
    alternatives = set()
    for variant in toc['variant']:
        targeting = variant['targeting']['sdkVersionTargeting']
        alternatives.update(item['min'] for item in targeting.get('alternatives', []))
        sdk = targeting['value']
        if len(sdk) != 1 or sdk[0]['min'] in groups:
            raise ValueError('Ambiguous SDK variant')
        minimum = sdk[0]['min']
        base = [item for item in variant['apkSet'] if item['moduleMetadata']['name'] == 'base']
        if len(base) != 1:
            raise ValueError(f'Expected one base module for API {minimum}')
        group = {}
        for apk in base[0]['apkDescription']:
            targets = apk['targeting'].get('abiTargeting', {}).get('value', [])
            master = apk['splitApkMetadata'].get('isMasterSplit', False)
            if master and not targets:
                role = 'master'
            elif not master and len(targets) == 1 and targets[0]['alias'] in aliases:
                role = aliases[targets[0]['alias']]
            else:
                raise ValueError(f'Unexpected APK targeting: {apk["path"]}')
            if role in group:
                raise ValueError(f'Duplicate {role} split for API {minimum}')
            group[role] = apk['path']
        missing = {'master', *ABIS} - group.keys()
        if missing:
            raise ValueError(f'Missing splits for API {minimum}: {sorted(missing)}')
        groups[minimum] = group
    if not groups or min(groups) != 24:
        raise ValueError('Missing API 24 bundle coverage')
    if alternatives - groups.keys():
        raise ValueError(f'Missing SDK variants: {sorted(alternatives - groups.keys())}')
    return groups


def verify_bundle(directory, mapping, libraries, *, resolver=None):
    bundle = directory / 'app-release.aab'
    toc = json.loads((directory / 'toc.json').read_text())
    groups = split_groups(toc)
    verify_mapping(mapping)
    with zipfile.ZipFile(bundle) as archive:
        if archive.read('BUNDLE-METADATA/com.android.tools.build.obfuscation/proguard.map') != mapping.read_bytes():
            raise ValueError('Bundle R8 mapping differs from release mapping')
        _, digests = verify_module(archive, libraries, bundle=True)
        if resolver is not None:
            verify_resolver_manifest(archive, bundle=True)
            # Reuse the APK export check only for byte-identical libraries.
            for abi in ABIS:
                name = f'lib/{abi}/{RESOLVER_LIB}'
                if name not in resolver or resolver[name] != digests.get(name):
                    raise ValueError(f'Bundle resolver differs from APK: {name}')
    # The archive itself is not installed. Check zip alignment on each APK,
    # then bind its DEX and ELF bytes to the verified base module.
    expected = {'master': {k: v for k, v in digests.items() if k.endswith('.dex')}}
    for abi in ABIS:
        expected[abi] = {k: v for k, v in digests.items() if k.startswith(f'lib/{abi}/')}
    with zipfile.ZipFile(directory / 'consumer.apks') as splits, tempfile.TemporaryDirectory() as work:
        paths = [path for group in groups.values() for path in group.values()]
        if len(paths) != len(set(paths)) or sorted(paths) != sorted(
                name for name in splits.namelist() if name.endswith('.apk')):
            raise ValueError('APK set differs from bundle targeting metadata')
        for minimum, group in groups.items():
            for role, path in group.items():
                apk = Path(work) / f'{role}.apk'
                apk.write_bytes(splits.read(path))
                with zipfile.ZipFile(apk) as archive:
                    if resolver is not None and role == 'master':
                        verify_resolver_manifest(archive, split=f'API {minimum} {path}')
                    files = payload(archive)
                    actual = {k: hashlib.sha256(archive.read(v)).hexdigest() for k, v in files.items()}
                    if actual != expected[role]:
                        raise ValueError(f'Bundle payload mismatch for API {minimum} {role}: {path}')
                    if any(v.compress_type != zipfile.ZIP_STORED for k, v in files.items() if k.endswith('.so')):
                        raise ValueError(f'Compressed native library in {path}')
                dump = inspect_apk(apk, dex=role == 'master')
                if role == 'master':
                    verify_jni(dump, mapping, libraries)
    return dict(aab=str(bundle), sha256=hashlib.sha256(bundle.read_bytes()).hexdigest(),
                bundletool=toc['bundletool']['version'], variants=groups, apkCount=len(paths),
                jniCallbacksVerified=True, zipalign16KiB=True)


if __name__ == '__main__':
    debug, release, mapping, result, directory = map(Path, sys.argv[1:])
    try:
        libraries = json.loads(MANIFEST.read_text())['libraries']
        verified = verify(release, mapping, libraries, require_resolver=True)
        bundle = verify_bundle(directory, mapping, libraries, resolver=verified['resolverSha256'])
    except (OSError, KeyError, ValueError, zipfile.BadZipFile, subprocess.CalledProcessError) as error:
        sys.exit(f'Android release verification failed: {error}')
    receipt = dict(case='android', manager='flutter-gradle', compileSdk=36, minSdk=24,
                   java=17, apk=str(debug), release=verified, bundle=bundle)
    result.write_text(json.dumps(receipt, indent=2) + '\n')
    print(f"Android release APK verified with R8, JNI, resolver FFI and 16 KiB alignment for {verified['elf16KiBCount']} libraries")
    print(f"Android release bundle verified across {bundle['apkCount']} split APKs")

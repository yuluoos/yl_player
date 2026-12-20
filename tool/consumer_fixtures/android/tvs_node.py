"""Stage the pinned TVS Node runtime and check its identity in Android releases."""

import argparse
import hashlib
import json
from pathlib import Path
import tempfile
import zipfile

if __package__:
    from . import verify_release as release
else:
    import verify_release as release


# digidem/nodejs-mobile v18.20.4, Android release asset 408221334.
ARCHIVE_SHA256 = '16f70c90946f24c45858fdc0943b8b8d1c0a70c153d7fd19f9a55442d1f38e26'
# AGP strips debug symbols. Pin the shipped NDK 28.2.13676358 results too.
STRIPPED = {
    'arm64-v8a': 'a01b165d8ad2a8663c45056c28c139dc23be5c6b4ebd8a93c383ebf2c7a6f791',
    'armeabi-v7a': 'bb9a25ccb259625448e732a351244d5356625e4a6a22d3b51706d0310c9558cb',
    'x86_64': '6ac9b406027c43f6670e62258f622665001093745658e967747390ab51bd3105',
}


def stage(archive, destination):
    """Publish all ABIs together. Never merge with a previous runtime."""
    if destination.exists() or destination.is_symlink():
        raise FileExistsError(destination)
    with archive.open('rb') as stream:
        digest = hashlib.sha256()
        for block in iter(lambda: stream.read(1024 * 1024), b''):
            digest.update(block)
        if digest.hexdigest() != ARCHIVE_SHA256:
            raise ValueError('Unexpected TVS Node Android archive SHA-256')
        stream.seek(0)
        with zipfile.ZipFile(stream) as source, tempfile.TemporaryDirectory(dir=destination.parent) as tmp:
            root = Path(tmp) / 'libnode'
            for abi in release.ABIS:
                data = source.read(f'bin/{abi}/libnode.so')
                release.verify_elf(f'lib/{abi}/libnode.so', data)
                (root / abi).mkdir(parents=True)
                (root / abi / 'libnode.so').write_bytes(data)
            root.rename(destination)


def audit(archive, abis, libraries, *, bundle=False):
    """Check the actual packaged bytes, including the consumer's other 64-bit libraries."""
    files = release.payload(archive, bundle=bundle)
    required = {'libnode.so', 'libnode_bridge.so', 'libc++_shared.so',
                'libapp.so', 'libflutter.so', 'libyl_player_ffmpeg.so'}
    result = {abi: {} for abi in abis}
    for name, entry in files.items():
        if not name.startswith('lib/'):
            continue
        _, abi, library = name.split('/')
        if abi not in result:
            raise ValueError(f'Unexpected ABI in TVS release: {name}')
        data = archive.read(entry)
        # Android's 16 KiB targets are 64-bit. Also check our two pinned
        # dependencies on armv7, without claiming all armv7 libraries qualify.
        if abi != 'armeabi-v7a' or library in ('libnode.so', 'libyl_player_ffmpeg.so'):
            release.verify_elf(name, data)
        digest = hashlib.sha256(data).hexdigest()
        if library == 'libnode.so' and digest != STRIPPED[abi]:
            raise ValueError(f'Unexpected packaged Node runtime: {name}')
        if library == 'libyl_player_ffmpeg.so' and digest != libraries[abi]['sha256']:
            raise ValueError(f'Unexpected packaged player: {name}')
        result[abi][library] = digest
    for abi, digests in result.items():
        missing = required - digests.keys()
        if missing:
            raise ValueError(f'Missing TVS libraries for {abi}: {sorted(missing)}')
    return result


def audit_splits(directory, bundle):
    """Match TVS's legacy-packaged code and resource splits to their base module."""
    toc = json.loads((directory / 'toc.json').read_text())
    # The standalone player fixture only accepts master + ABI splits. TVS
    # also has language and density APKs, which must carry no DEX or ELF.
    resources = []
    for variant in toc['variant']:
        if len(variant['apkSet']) != 1:
            raise ValueError('Expected only the TVS base module')
        group, = variant['apkSet']
        code = []
        for apk in group['apkDescription']:
            dimensions = apk['targeting'].keys() - {'sdkVersionTargeting'}
            if dimensions in ({'languageTargeting'}, {'screenDensityTargeting'}):
                resources.append((apk['path'], {}))
            else:
                code.append(apk)
        group['apkDescription'] = code
    variants = release.split_groups(toc)
    payloads = {'master': {}, **{abi: {} for abi in release.ABIS}}
    for name, entry in release.payload(bundle, bundle=True).items():
        role = 'master' if name.endswith('.dex') else name.split('/')[1]
        payloads[role][name] = hashlib.sha256(bundle.read(entry)).digest()
    if not payloads['master']:
        raise ValueError('Missing TVS base DEX')
    targets = [(path, payloads[role]) for group in variants.values() for role, path in group.items()]
    targets.extend(resources)
    with zipfile.ZipFile(directory / 'consumer.apks') as splits, tempfile.TemporaryDirectory() as work:
        paths = [path for path, _ in targets]
        if len(set(paths)) != len(paths) or sorted(paths) != sorted(
                name for name in splits.namelist() if name.endswith('.apk')):
            raise ValueError('TVS split set differs from targeting metadata')
        local = Path(work) / 'split.apk'
        for path, expected in targets:
            local.write_bytes(splits.read(path))
            release.inspect_apk(local, dex=False)
            with zipfile.ZipFile(local) as apk:
                actual = {k: hashlib.sha256(apk.read(v)).digest() for k, v in release.payload(apk).items()}
            if actual != expected:
                raise ValueError(f'TVS split payload mismatch: {path}')
    return len(targets)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest='command', required=True)
    prepare = commands.add_parser('stage', help='write a new libnode directory')
    prepare.add_argument('archive', type=Path)
    prepare.add_argument('destination', type=Path)
    check = commands.add_parser('audit', help='check split-per-ABI release APKs and AAB')
    check.add_argument('apk_directory', type=Path)
    check.add_argument('bundle', type=Path)
    check.add_argument('--splits', type=Path, help='directory containing consumer.apks and toc.json')
    args = parser.parse_args()
    if args.command == 'stage':
        stage(args.archive, args.destination)
        return
    libraries = json.loads(release.MANIFEST.read_text())['libraries']
    with zipfile.ZipFile(args.bundle) as bundle:
        result = audit(bundle, release.ABIS, libraries, bundle=True)
        if args.splits:
            audit_splits(args.splits, bundle)
    for abi in release.ABIS:
        path = args.apk_directory / f'app-{abi}-release.apk'
        release.inspect_apk(path, dex=False)
        with zipfile.ZipFile(path) as apk:
            packaged = audit(apk, [abi], libraries)[abi]
        # Flutter AOT output can differ between separate builds.
        for name in set(packaged) | set(result[abi]):
            if name != 'libapp.so' and packaged.get(name) != result[abi].get(name):
                raise ValueError(f'APK and bundle differ for {abi}/{name}')
    print(json.dumps(result, sort_keys=True, indent=2))


if __name__ == '__main__':
    main()

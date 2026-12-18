"""Build a public Flutter consumer and smoke-test its AAB on a disposable emulator."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import subprocess
import tempfile
import time
import zipfile

if __package__:
    from . import verify_release
else:
    import verify_release

FIXTURE = Path(__file__).resolve().parent
ROOT = FIXTURE.parents[2]
EXAMPLE = ROOT / 'packages/yl_player/example'
PACKAGE = 'dev.ylplayer.consumer'
SAMPLES = ('mkv-avc-aac.mkv', 'avi-avc-mp3.avi', 'mkv-av1-opus.mkv',
           'mkv-avc-aac.mkv', 'mkv-avc-opus.mkv')


def build(host):
    # Use a new generated launcher. The ordinary link fixture is not exported.
    if host.exists() or host.is_relative_to(ROOT):
        raise ValueError('Choose a new host directory outside the repository')
    flutter = os.environ.get('YL_FLUTTER', 'flutter')
    subprocess.run([flutter, 'create', '--no-pub', '--platforms', 'android', '--org',
                    'dev.ylplayer', '--project-name', 'consumer', host], check=True)
    for name in ('build.gradle.kts', 'app/build.gradle.kts'):
        shutil.copyfile(FIXTURE / name, host / 'android' / name)
    shutil.copyfile(EXAMPLE / 'tool/split_playback.dart', host / 'lib/main.dart')
    (host / 'assets').mkdir()
    for name in set(SAMPLES):
        shutil.copyfile(EXAMPLE / 'assets/test_media/format_matrix' / name, host / 'assets' / name)
    packages = ROOT / 'packages'
    overrides = {name: {'path': str(packages / name)} for name in (
        'yl_player_android', 'yl_player_platform_interface', 'yl_player_apple', 'yl_player_media_core')}
    (host / 'pubspec.yaml').write_text(json.dumps({
        'name': 'consumer', 'publish_to': 'none', 'version': '1.0.0+1',
        'environment': {'sdk': '^3.12.0'},
        'dependencies': {'flutter': {'sdk': 'flutter'}, 'yl_player': {'path': str(packages / 'yl_player')}},
        'dependency_overrides': overrides, 'flutter': {'assets': ['assets/']},
    }, indent=2))
    subprocess.run([flutter, 'pub', 'get'], cwd=host, check=True)
    subprocess.run(['./gradlew', ':app:buildReleaseSplits'], cwd=host / 'android', check=True)


def verify(host):
    outputs = host / 'android/app/build/outputs'
    directory = outputs / 'bundle/release'
    if json.loads((directory / 'toc.json').read_text())['packageName'] != PACKAGE:
        raise ValueError(f'Expected a bundle for {PACKAGE}')
    libraries = json.loads(verify_release.MANIFEST.read_text())['libraries']
    result = verify_release.verify_bundle(directory, outputs / 'mapping/release/mapping.txt', libraries)
    return directory, result


def sign_splits(directory, paths, work):
    tools = verify_release.build_tools()
    key = work / 'test.p12'
    env = dict(os.environ, SPLIT_TEST_PASSWORD=secrets.token_hex(16))
    subprocess.run(['keytool', '-genkeypair', '-keystore', key, '-storetype', 'PKCS12',
                    '-alias', 'test', '-keyalg', 'RSA', '-validity', '2', '-dname', 'CN=Split smoke',
                    '-storepass:env', 'SPLIT_TEST_PASSWORD'], env=env, check=True)
    signed = []
    with zipfile.ZipFile(directory / 'consumer.apks') as archive:
        for role in ('master', 'arm64-v8a'):
            apk = work / f'{role}.apk'
            apk.write_bytes(archive.read(paths[role]))
            subprocess.run([tools / 'apksigner', 'sign', '--ks', key,
                            '--ks-pass', 'env:SPLIT_TEST_PASSWORD', apk], env=env, check=True)
            subprocess.run([tools / 'apksigner', 'verify', apk], check=True)
            verify_release.inspect_apk(apk, dex=False)
            signed.append(apk)
    return signed


def check_results(rows):
    if tuple(row['file'] for row in rows) != SAMPLES:
        raise RuntimeError('Incomplete playback sequence')
    for row in rows:
        if 'rejected' in row:
            if row['file'] != 'mkv-av1-opus.mkv' or row['rejected'] != 'decoder.unavailable':
                raise RuntimeError(f'Unexpected rejection: {row}')
            continue
        engine = 'managedFallback' if row['file'].endswith('.avi') else 'media3'
        if (row['engine'] != engine or row['firstFrameMs'] < 0
                or abs(row['seekMs'] - 2000) >= 300 or row['resumedMs'] < 2600):
            raise RuntimeError(f'Unexpected playback result: {row}')


def run(host, serial):
    def adb(*args):
        return subprocess.check_output(['adb', '-s', serial, *args], text=True, timeout=60).strip()

    def prop(key):
        return adb('shell', 'getprop', key)

    if (prop('ro.kernel.qemu') != '1' or prop('ro.build.version.sdk') != '36'
            or prop('ro.product.cpu.abi') != 'arm64-v8a' or adb('shell', 'getconf', 'PAGE_SIZE') != '16384'):
        raise RuntimeError('Requires an API 36 arm64 emulator with 16 KiB pages')
    directory, result = verify(host)
    # The fixture has a single module, SDK variants and ABI targeting only.
    sdk = max(version for version in result['variants'] if version <= 36)
    with tempfile.TemporaryDirectory() as tmp:
        signed = sign_splits(directory, result['variants'][sdk], Path(tmp))
        if adb('shell', 'pm', 'list', 'packages', '-u', PACKAGE):
            raise RuntimeError(f'Refusing to replace an existing {PACKAGE} installation')
        if 'Success' not in adb('install-multiple', *signed):
            raise RuntimeError('Split installation failed')
        try:
            installed = adb('shell', 'pm', 'path', PACKAGE).splitlines()
            hashes = [adb('shell', 'sha256sum', line.removeprefix('package:')).split()[0]
                      for line in installed]
            if sorted(hashes) != sorted(hashlib.sha256(p.read_bytes()).hexdigest() for p in signed):
                raise RuntimeError('Installed APKs differ from signed device splits')
            if 'pageSizeCompat=0' not in adb('shell', 'dumpsys', 'package', PACKAGE):
                raise RuntimeError('Expected native 16 KiB page support')
            start = adb('shell', 'am', 'start', '-W', '-n', PACKAGE + '/.MainActivity')
            if 'LaunchState: COLD' not in start:
                raise RuntimeError(start)
            pid = adb('shell', 'pidof', PACKAGE)
            deadline = time.monotonic() + 90
            while time.monotonic() < deadline:
                logs = adb('logcat', '-d', '--pid=' + pid, '-v', 'raw')
                if 'YL_SPLIT_ERROR' in logs or 'FATAL EXCEPTION' in logs or 'Handler on a dead thread' in logs:
                    raise RuntimeError(logs[-4000:])
                if 'YL_SPLIT_OK ' in logs:
                    rows = json.loads(logs.split('YL_SPLIT_OK ')[-1].splitlines()[0])
                    check_results(rows)
                    break
                time.sleep(1)
            else:
                raise RuntimeError('Timed out waiting for split playback')
        finally:
            if 'Success' not in adb('uninstall', PACKAGE):
                raise RuntimeError(f'Unable to remove {PACKAGE}')
        print(json.dumps(dict(bundle=result['sha256'], minSdk=sdk, installed=hashes, runs=rows)))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=('build', 'run'))
    parser.add_argument('host', type=Path)
    parser.add_argument('--serial')
    args = parser.parse_args()
    host = args.host.resolve()
    if args.action == 'build':
        build(host)
        print(json.dumps(verify(host)[1]))
    elif not args.serial or not re.fullmatch(r'emulator-[0-9]+', args.serial):
        parser.error('run requires --serial emulator-PORT')
    else:
        run(host, args.serial)


if __name__ == '__main__':
    main()

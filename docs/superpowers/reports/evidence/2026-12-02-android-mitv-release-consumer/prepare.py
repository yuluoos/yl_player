"""Prepare a standalone release host from a TVS checkout and this player checkout."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[4]
APP_ID = 'dev.ylplayer.acceptance.err03'
EXAMPLE = ROOT / 'packages/yl_player/example'


def copy_file(source, dest):
    dest.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(source, dest)


def prepare(tvs, host):
    host.mkdir(parents=True, exist_ok=False)
    lib = tvs / 'lib'
    files = {}
    dependencies = {'riverpod'}
    pending = [lib / 'services/native_video_playback_session.dart', lib / 'utils/live_player_controller.dart']
    while pending:
        file = pending.pop()
        name = str(file.relative_to(tvs))
        if name in files:
            continue
        copy_file(file, host / name)
        files[name] = hashlib.sha256(file.read_bytes()).hexdigest()
        for uri in re.findall(r"""^(?:import|export|part) ['"]([^'"]+)['"]""", file.read_text(), re.M):
            if uri.startswith('package:tvs/'):
                pending.append(lib / uri[len('package:tvs/'):])
            elif uri.startswith('package:'):
                dependencies.add(uri[8:].split('/')[0])
            elif ':' not in uri:
                pending.append((file.parent / uri).resolve())

    scaffold = ROOT / 'packages/yl_player_source_resolver/example'
    tracked = subprocess.check_output(['git', 'ls-files', '-z', 'android'], cwd=scaffold)
    for name in tracked.decode().split('\0'):
        if name:
            copy_file(scaffold / name, host / name)
    wrapper = Path('android/gradle/wrapper/gradle-wrapper.properties')
    copy_file(tvs / wrapper, host / wrapper)
    settings = Path('android/settings.gradle.kts')
    plugins = (host / settings).read_text()
    for plugin in ('com.android.application', 'org.jetbrains.kotlin.android'):
        pattern = rf'id\("{re.escape(plugin)}"\) version "[^"]+"'
        declaration = re.search(pattern, (tvs / settings).read_text()).group()
        plugins = re.sub(pattern, lambda _: declaration, plugins, count=1)
    (host / settings).write_text(plugins)
    for file in [host / 'android/app/build.gradle.kts', *host.glob('android/app/src/**/*.kt')]:
        file.write_text(file.read_text().replace('dev.ylplayer.yl_script_resolver_example', APP_ID))
    manifest = host / 'android/app/src/main/AndroidManifest.xml'
    manifest.write_text(manifest.read_text().replace('android:usesCleartextTraffic="true"',
        'android:networkSecurityConfig="@xml/yl_loopback_network_security"').replace(
        'android:label="yl_script_resolver_example"', 'android:label="ERR-03 Release"'))
    security = Path('android/app/src/main/res/xml/yl_loopback_network_security.xml')
    copy_file(EXAMPLE / security, host / security)

    assets = Path('assets/test_media')
    shutil.copytree(EXAMPLE / assets / 'dash', host / assets / 'dash')
    for name in ['hls_encrypted_segment0.ts', 'hls_key.bin']:
        copy_file(EXAMPLE / assets / name, host / assets / name)
    for name in ['authenticated_hls_server', 'dash_server', 'dash_offset_fixture', 'dash_duration_fixture',
                 'dash_single_file_fixture', 'dash_segment_base_fixture']:
        copy_file(EXAMPLE / f'integration_test/support/{name}.dart', host / f'lib/support/{name}.dart')
    copy_file(HERE / 'consumer.dart', host / 'lib/main.dart')

    lock = (tvs / 'pubspec.lock').read_text()
    packages = [p for p in (ROOT / 'packages').glob('yl_player*') if (p / 'pubspec.yaml').exists()]
    pub = ['name: tvs', 'publish_to: none', 'version: 1.0.0+1', 'environment:', '  sdk: ^3.14.0',
           'dependencies:', '  flutter:', '    sdk: flutter']
    for name in sorted(dependencies - {'flutter'}):
        if name.startswith('yl_player'):
            pub.append(f'  {name}: any')
        else:
            block = re.search(rf'^  {name}:\n((?:    [^\n]*\n)+)', lock, re.M).group(1)
            version = re.search(r'^    version: "([^"]+)"', block, re.M).group(1)
            pub.append(f'  {name}: {version}')
    pub.append('dependency_overrides:')
    for p in sorted(packages):
        pub.extend([f'  {p.name}:', f'    path: {json.dumps(str(p))}'])
    pub.extend(['flutter:', '  uses-material-design: true', '  assets:', *['    - assets/test_media/'+s
        for s in ['dash/manifest.mpd', 'dash/period0/', 'dash/period1/', 'hls_encrypted_segment0.ts', 'hls_key.bin']]])
    (host / 'pubspec.yaml').write_text('\n'.join(pub)+'\n')
    (host / 'tvs-inputs.json').write_text(json.dumps(dict(commit=subprocess.check_output(
        ['git','rev-parse','HEAD'],cwd=tvs,text=True).strip(),files=dict(sorted(files.items()))),indent=2)+'\n')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('tvs', type=Path)
    parser.add_argument('new_host', type=Path)
    args = parser.parse_args()
    prepare(args.tvs.resolve(), args.new_host.resolve())

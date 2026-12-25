"""Prepare an isolated Android example with injected or production decoder admission."""
import argparse
import json
from pathlib import Path
import shutil
import subprocess

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
EXAMPLE = ROOT / 'packages/yl_player/example'
PLUGIN = ROOT / 'packages/yl_player_android'
PACKAGE = 'dev.ylplayer.acceptance.decoderbudget'


def copy_tracked(source, dest, paths):
    files = subprocess.check_output(['git', 'ls-files', '-z', '--', *paths], cwd=source)
    for name in files.decode().split('\0'):
        if name:
            file = dest / name
            file.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(source / name, file)


def replace_once(file, old, new):
    contents = file.read_text()
    if contents.count(old) != 1:
        raise ValueError(f'Unexpected registration or workspace layout in {file.name}')
    file.write_text(contents.replace(old, new))


def prepare(destination, profiles=False, release_scenarios=False):
    destination.mkdir(parents=True, exist_ok=False)
    host = destination / 'host'
    plugin = destination / 'plugin'
    copy_tracked(EXAMPLE, host, ['android', 'assets', 'lib', 'integration_test/support', 'pubspec.yaml'])
    copy_tracked(PLUGIN, plugin, ['android', 'lib', 'pubspec.yaml'])
    if not release_scenarios:
        sources = plugin / 'android/src/main/kotlin/dev/ylplayer/yl_player_android'
        probe = 'ProfileProbe.kt.template' if profiles else 'Probe.kt.template'
        shutil.copy2(HERE / probe, sources / 'YlBudgetProbe.kt')
        replace_once(sources / 'YlPlayerAndroidPlugin.kt',
                     'YlMedia3SessionFactory(binding.applicationContext, protectedViews = views, nativeViews = native)',
                     'budgetProbeFactory(binding.applicationContext, views, native)')
    old_package = 'dev.ylplayer.yl_player_example'
    standalone = profiles or release_scenarios
    if standalone:
        main = host / 'android/app/src/main/kotlin/dev/ylplayer/yl_player_example/MainActivity.kt'
        shutil.copy2(HERE / 'ProfileActivity.kt.template', main)
        entries = ('release_scenarios',) if release_scenarios else ('profiles', 'continuous', 'release_scenarios')
        for entry in entries:
            shutil.copy2(HERE / f'{entry}.dart.template', host / f'lib/{entry}.dart')
        shutil.copy2(host / 'integration_test/support/range_media_server.dart', host / 'lib/range_media_server.dart')
        media = host / 'assets/test_media/format_matrix'
        args = ['--release-scenarios'] if release_scenarios else []
        subprocess.run(['sh', HERE / 'generate_av1.sh', media, *args], check=True)
    if profiles:
        # Repeat only the AVC video. The single MP3 pass ends about 8 s before EOF.
        source = media / 'ps-avc-mp3.mpg'
        subprocess.run([
            'ffmpeg', '-nostdin', '-v', 'error', '-n', '-stream_loop', '2',
            '-i', source, '-i', source, '-map', '0:v:0', '-map', '1:a:0',
            '-c', 'copy', '-fflags', '+bitexact', media / 'ps-avc-tail.mpg',
        ], check=True)
        # Keep all 288 pictures. Remove audio packets without closing their
        # timestamp gaps or padding the missing intervals with silent samples.
        for variant, drop in (
            ('delay', 'lt(pts*tb,6)'),
            # All remaining PCM fits in one paused AudioTrack buffer at EOF.
            ('late', 'lt(pts*tb,11.688)'),
            ('gap', 'between(pts*tb,4,7)'),
            ('shortgap', 'between(pts*tb,4,4.4)'),
        ):
            subprocess.run([
                'ffmpeg', '-nostdin', '-v', 'error', '-n',
                '-stream_loop', '2', '-i', source, '-stream_loop', '2', '-i', source,
                '-map', '0:v:0', '-map', '1:a:0', '-c', 'copy',
                '-bsf:a', f"noise=drop='{drop}+gte(pts*tb,12)'",
                '-fflags', '+bitexact', media / f'ps-avc-{variant}.mpg',
            ], check=True)
    files = [host / 'android/app/build.gradle.kts', *(host / 'android/app/src').rglob('*.kt')]
    package = 'dev.ylplayer.acceptance.decoderprofiles' if standalone else PACKAGE
    for file in files:
        file.write_text(file.read_text().replace(old_package, package))
    pubspec = host / 'pubspec.yaml'
    replace_once(pubspec, 'resolution: workspace\n', '')
    if standalone:
        # This release host runs a standalone entry point. The integration_test
        # plugin is only packaged in debug builds.
        replace_once(pubspec, '  integration_test:\n    sdk: flutter\n', '')
    with pubspec.open('a') as out:
        out.write('\ndependency_overrides:\n')
        for package in sorted((ROOT / 'packages').glob('yl_player*')):
            if (package / 'pubspec.yaml').is_file():
                # Keep a copied host paired with its sibling plugin on pub get.
                path = Path('..') / plugin.name if package == PLUGIN else package
                out.write(f'  {package.name}:\n    path: {json.dumps(str(path))}\n')
    if not standalone:
        shutil.copy2(HERE.parent / 'qualified_budget.dart.template',
                     host / 'integration_test/qualified_budget_test.dart')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('destination', type=Path, help='new directory for the test host and plugin')
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--profiles', action='store_true', help='Exercise production admission with RGBW and audio checks')
    mode.add_argument('--release-scenarios', action='store_true', help='Keep the production plugin and engine selection intact')
    args = parser.parse_args()
    prepare(args.destination.resolve(), args.profiles, args.release_scenarios)

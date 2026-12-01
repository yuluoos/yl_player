"""Prepare an isolated Android example with test-only software decoder admission."""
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


def prepare(destination):
    destination.mkdir(parents=True, exist_ok=False)
    host = destination / 'host'
    plugin = destination / 'plugin'
    copy_tracked(EXAMPLE, host, ['android', 'assets', 'lib', 'integration_test/support', 'pubspec.yaml'])
    copy_tracked(PLUGIN, plugin, ['android', 'lib', 'pubspec.yaml'])
    sources = plugin / 'android/src/main/kotlin/dev/ylplayer/yl_player_android'
    shutil.copy2(HERE / 'Probe.kt.template', sources / 'YlBudgetProbe.kt')
    replace_once(sources / 'YlPlayerAndroidPlugin.kt',
                 'YlMedia3SessionFactory(binding.applicationContext, protectedViews = views, nativeViews = native)',
                 'budgetProbeFactory(binding.applicationContext, views, native)')
    old_package = 'dev.ylplayer.yl_player_example'
    files = [host / 'android/app/build.gradle.kts', *(host / 'android/app/src').rglob('*.kt')]
    for file in files:
        file.write_text(file.read_text().replace(old_package, PACKAGE))
    pubspec = host / 'pubspec.yaml'
    replace_once(pubspec, 'resolution: workspace\n', '')
    with pubspec.open('a') as out:
        out.write('\ndependency_overrides:\n')
        for package in sorted((ROOT / 'packages').glob('yl_player*')):
            if (package / 'pubspec.yaml').is_file():
                path = plugin if package == PLUGIN else package
                out.write(f'  {package.name}:\n    path: {json.dumps(str(path))}\n')
    shutil.copy2(HERE.parent / 'qualified_budget.dart.template',
                 host / 'integration_test/qualified_budget_test.dart')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('destination', type=Path, help='new directory for the test host and plugin')
    prepare(parser.parse_args().destination.resolve())

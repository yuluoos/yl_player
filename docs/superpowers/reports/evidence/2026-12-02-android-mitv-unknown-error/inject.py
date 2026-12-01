"""Install unclassified throw sites into a disposable acceptance host's plugin copy."""
import argparse
import json
from pathlib import Path
import shutil
import subprocess

ROOT = Path(__file__).resolve().parents[5]
PLUGIN = ROOT / 'packages/yl_player_android'


def prepare(host):
    copy = host / 'fixture-plugin'
    copy.mkdir()
    for name in ('lib', 'android/src/main'):
        shutil.copytree(PLUGIN / name, copy / name)
    for name in ('pubspec.yaml', 'android/build.gradle.kts', 'android/settings.gradle.kts'):
        shutil.copyfile(PLUGIN / name, copy / name)
    patch = Path(__file__).with_name('native-fault.patch').resolve()
    subprocess.run(['patch', '-p0', '-F', '0', '-i', str(patch)], cwd=copy, check=True)
    pub = host / 'pubspec.yaml'
    old_path = json.dumps(str(PLUGIN))
    assert pub.read_text().count(old_path) == 1
    pub.write_text(pub.read_text().replace(old_path, json.dumps(str(copy))))
    shutil.copyfile(Path(__file__).with_name('unknown.dart'), host / 'lib/unknown.dart')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('prepared_host', type=Path)
    prepare(parser.parse_args().prepared_host.resolve())

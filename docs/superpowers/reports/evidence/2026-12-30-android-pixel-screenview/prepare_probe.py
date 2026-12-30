"""Prepare the isolated synthetic-media host from the repository root."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

sys.path.insert(0, 'tool/decoder_probe/android_budget')
from prepare import copy_tracked, EXAMPLE, PLUGIN, replace_once

HERE = Path(__file__).resolve().parent
probe = Path(sys.argv[1]).resolve() / 'probe'
probe.mkdir(parents=True, exist_ok=False)
host = probe / 'host'
copy_tracked(EXAMPLE, host, ['android', 'assets', 'lib', 'integration_test/support', 'pubspec.yaml'])
copy_tracked(PLUGIN, probe / 'plugin', ['android', 'lib', 'pubspec.yaml'])
for path in ['gradlew', 'gradle/wrapper/gradle-wrapper.jar']:
    shutil.copy2(EXAMPLE / 'android' / path, host / 'android' / path)
replace_once(host / 'android/app/build.gradle.kts', 'namespace = "dev.ylplayer.yl_player_example"',
             'namespace = "dev.ylplayer.acceptance.screenview"')
replace_once(host / 'android/app/build.gradle.kts', 'applicationId = "dev.ylplayer.yl_player_example"',
             'applicationId = "dev.ylplayer.acceptance.screenview"')
shutil.copy2(HERE / 'MainActivity.kt.template',
             host / 'android/app/src/main/kotlin/dev/ylplayer/yl_player_example/MainActivity.kt')
shutil.copy2(HERE / 'view.dart.template', host / 'lib/pq.dart')
spec = host / 'pubspec.yaml'
replace_once(spec, 'resolution: workspace\n', '')
replace_once(spec, '  integration_test:\n    sdk: flutter\n', '')
replace_once(spec, '  assets:\n', '  assets:\n    - assets/test_media/view.mp4\n')
with spec.open('a') as f:
    f.write('\ndependency_overrides:\n')
    for package in sorted(Path('packages').resolve().glob('yl_player*')):
        if (package / 'pubspec.yaml').exists():
            dep = '../plugin' if package == PLUGIN else str(package)
            f.write(f'  {package.name}:\n    path: {json.dumps(dep)}\n')
subprocess.run(['bash', HERE / 'media.sh'], env=dict(os.environ, host=str(host)), check=True)

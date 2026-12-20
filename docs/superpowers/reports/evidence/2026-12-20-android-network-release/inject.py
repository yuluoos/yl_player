"""Add two controlled failures to a private copy of the plugin in a fresh TVS test host."""
import json
import shutil
import sys
from pathlib import Path

root = Path(__file__).resolve().parents[5]
plugin = root / 'packages/yl_player_android'
host = Path(sys.argv[1]).resolve()
copy = host / 'fixture-plugin'
copy.mkdir()
for name in ('lib', 'android/src/main'):
    shutil.copytree(plugin / name, copy / name)
for name in ('pubspec.yaml', 'android/build.gradle.kts', 'android/settings.gradle.kts', 'android/consumer-rules.pro'):
    shutil.copyfile(plugin / name, copy / name)

source = copy / 'android/src/main/kotlin/dev/ylplayer/yl_player_android/YlSessionCoordinator.kt'
code = source.read_text()
load = '    override suspend fun load(request: AndroidLoadRequest): AndroidLoadReply {'
speed = '            session.engine.setPlaybackSpeed(speed)'
assert code.count(load) == code.count(speed) == 1
code = code.replace(load, load + '''
        val testUri = android.net.Uri.parse(request.source.locator)
        if (testUri.host == "127.0.0.1" && (testUri.getQueryParameter("err12") == "opening" ||
                request.source.locator == failedFixtureUri)) {
            throw IllegalStateException("owned-private-native-marker")
        }''')
code = code.replace(speed, '''            val testUri = android.net.Uri.parse(session.source.locator)
            if (testUri.host == "127.0.0.1" && testUri.getQueryParameter("err12") == "playback" && speed == 1.25) {
                failedFixtureUri = session.source.locator
                throw IllegalStateException("owned-private-native-marker")
            }
''' + speed)
source.write_text(code + '\nprivate var failedFixtureUri: String? = null\n')
pub = host / 'pubspec.yaml'
old = json.dumps(str(plugin))
assert pub.read_text().count(old) == 1
pub.write_text(pub.read_text().replace(old, json.dumps(str(copy))))
shutil.copyfile(Path(__file__).resolve().parent.parent / '2026-12-02-android-mitv-unknown-error/unknown.dart',
                host / 'lib/main.dart')

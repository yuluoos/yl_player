import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yl_player/yl_player.dart';
import 'package:yl_player_platform_interface/yl_player_platform_interface.dart';
import 'support/fake_player_platform.dart';

class _CapturePlatform extends YlPlayerPlatform {
  late YlPlayerOptions received;

  @override
  Future<YlPlatformPlayer> createPlayer(YlPlayerOptions options) async {
    received = options;
    return FakePlatformPlayer();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<YlPlayerOptions> capture(
    TargetPlatform target, {
    bool subtitles = true,
    YlPlayerOptions options = const YlPlayerOptions(),
  }) async {
    debugDefaultTargetPlatformOverride = target;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final platform = _CapturePlatform();
    final player = await YlPlayerController.create(
      platform: platform,
      enableTextSubtitles: subtitles,
      options: options,
    );
    await player.dispose();
    return platform.received;
  }

  test(
    'Android subtitle clock samples short cues without changing decoder policy',
    () async {
      final options = await capture(
        TargetPlatform.android,
        options: const YlPlayerOptions(
          decoderPolicy: YlDecoderPolicy.hardwareRequired,
        ),
      );
      expect(options.decoderPolicy, YlDecoderPolicy.hardwareRequired);
      expect(options.positionUpdateInterval, const Duration(milliseconds: 50));
    },
  );

  test(
    'explicit nondefault cadence survives Android text subtitle opt-in',
    () async {
      for (final interval in [25, 500]) {
        final options = YlPlayerOptions(
          positionUpdateInterval: Duration(milliseconds: interval),
        );
        expect(
          await capture(TargetPlatform.android, options: options),
          same(options),
        );
      }
    },
  );

  test(
    'ordinary Android and Apple subtitle clocks keep their original cadence',
    () async {
      expect(
        await capture(TargetPlatform.android, subtitles: false),
        const YlPlayerOptions(),
      );
      expect(await capture(TargetPlatform.iOS), const YlPlayerOptions());
    },
  );
}

import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:yl_player/yl_player.dart';

import 'rtmp_playback_test.dart' as rtmp;

const _probe = MethodChannel('yl_player_example/debug/frame_observation');

Future<Map<String, int>> _resources(
  String phase, {
  bool collect = false,
}) async {
  final result = (await _probe.invokeMapMethod<String, int>('resources', {
    'collect': collect,
  }))!;
  debugPrint('YL_LIVE_RESOURCES=${jsonEncode({'phase': phase, ...result})}');
  return result;
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    '100 live replacements and 10 create/dispose cycles release every player',
    (tester) async {
      final before = await rtmp.control('normal');
      expect(before['active'], 0);
      final baseline = await _resources('before', collect: true);
      var watches = baseline['watched']!;
      for (var cycle = 0; cycle <= 10; cycle++) {
        final player = await YlPlayerController.create(
          options: const YlPlayerOptions(audioPolicy: YlAudioPolicy.appManaged),
        );
        try {
          await tester.pumpWidget(
            Directionality(
              textDirection: TextDirection.ltr,
              child: YlPlayerView(controller: player),
            ),
          );
          // No stop between replacements. The two publishers differ in audio.
          final ids = <YlPlaybackSessionId>{};
          for (var index = 0; index <= (cycle == 0 ? 100 : 0); index++) {
            final session = await rtmp.render(
              player,
              (cycle + index).isEven ? 'owned' : 'video',
            );
            expect(ids.add(session.id), isTrue);
            final count = await _probe.invokeMethod<int>('watchRelease', {
              'sessionId': session.id.value,
            });
            expect(count, 3);
            watches += count!;
            if (cycle == 0 && index % 10 == 0) {
              await _resources('switch-$index');
            }
          }
          if (cycle > 0) await player.stop();
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await player.dispose();
        }
        final peer = await rtmp.peerWhere((s) => s['active'] == 0);
        expect(peer['accepted'], before['accepted'] + 101 + cycle);
        expect(peer['closed'], before['closed'] + 101 + cycle);
        final sample = await _resources('disposed-$cycle');
        expect(sample['players'], 0);
        expect(sample['closing'], 0);
      }
      // Allow posted callbacks to drain. Never force GC during a replacement.
      Map<String, int> result;
      final clock = Stopwatch()..start();
      do {
        await Future<void>.delayed(const Duration(milliseconds: 500));
        result = await _resources('released', collect: true);
      } while (result['reachable']! > 0 &&
          clock.elapsed < const Duration(seconds: 8));
      expect(result['watched'], watches);
      expect(result['reachable'], 0);
    },
    timeout: const Timeout(Duration(minutes: 15)),
  );
}

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:yl_player/yl_player.dart';

import 'rtmp_playback_test.dart' as rtmp;
import 'support/apple_strict_support.dart';

// Run with tool/rtmp_acceptance/secure.py on a disposable Android debug APK.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('RTMPS authenticates the peer before publishing a session', (
    tester,
  ) async {
    final player = await appleController(tester);
    final before = await rtmp.control('normal');
    final session = await player.load(
      YlNetworkSource(Uri.parse('rtmps://127.0.0.1:19353/live/owned')),
    );
    await readyAndPlay(player, session);
    await rtmp.advance(player);
    var peer = await rtmp.control('stats');
    expect(peer['accepted'], before['accepted'] + 1);
    expect(peer['active'], 1);
    for (final port in [19354, 19355]) {
      final source = YlNetworkSource(
        Uri.parse('rtmps://127.0.0.1:$port/live/private-marker'),
      );
      await expectLater(
        player.load(source),
        throwsA(
          isA<YlPlayerException>()
              .having((e) => e.failure.code, 'code', 'network.rtmp_tls_failed')
              .having((e) => e.failure.retryable, 'retryable', isFalse)
              .having(
                (e) => e.toString(),
                'diagnostics',
                isNot(contains('private-marker')),
              ),
        ),
      );
      expect(player.state.sessionId, session.id);
      expect(player.state.failure, isNull);
      await rtmp.advance(player, milliseconds: 500);
      // Decoder lease rollback can reopen the original live stream. The host
      // counts successful handshakes separately for each certificate.
      final restored = await rtmp.peerWhere((s) => s['active'] == 1);
      final reopened = restored['accepted'] - peer['accepted'];
      expect(reopened, isIn([0, 1]));
      expect(restored['closed'] - peer['closed'], reopened);
      peer = restored;
    }
    await player.stop();
    final after = await rtmp.peerWhere((s) => s['active'] == 0);
    expect(after['accepted'], peer['accepted']);
    expect(after['closed'], peer['closed'] + 1);
  });
}

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:yl_player/yl_player.dart';

import 'rtmp_playback_test.dart' show endpoint;
import 'support/apple_strict_support.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('system trust rejects the untrusted RTMPS peer', (tester) async {
    final player = await appleController(tester);
    final retries = <YlRetryScheduledEvent>[];
    final sub = player.events
        .where((e) => e is YlRetryScheduledEvent)
        .cast<YlRetryScheduledEvent>()
        .listen(retries.add);
    addTearDown(sub.cancel);
    final uri = endpoint('private-marker').replace(scheme: 'rtmps');
    await expectLater(
      player.load(YlNetworkSource(uri)).timeout(const Duration(seconds: 15)),
      throwsA(
        isA<YlPlayerException>()
            .having((e) => e.failure.code, 'code', 'network.rtmp_tls_failed')
            .having((e) => e.failure.retryable, 'retryable', isFalse)
            .having((e) => e.failure.diagnosticId, 'diagnostic', isNotEmpty)
            .having(
              (e) => e.toString(),
              'diagnostic text',
              allOf(
                isNot(contains(uri.host)),
                isNot(contains('private-marker')),
              ),
            ),
      ),
    );
    await Future<void>.delayed(const Duration(seconds: 4));
    expect(player.state.sessionId, isNull);
    expect(retries, isEmpty);
    debugPrint('ERR06_TLS=network.rtmp_tls_failed');
  });
}

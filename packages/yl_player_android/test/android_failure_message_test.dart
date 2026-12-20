import 'package:flutter_test/flutter_test.dart';
import 'package:yl_player_android/src/android_codec.dart';
import 'package:yl_player_android/src/pigeon/yl_player_android.g.dart';
import 'package:yl_player_platform_interface/yl_player_platform_interface.dart';

import 'support/android_fakes.dart';

void main() {
  const hostile =
      'https://user:secret@private.test/media?token=secret Authorization: Bearer secret';
  const messages = {
    'source.missing':
        'The media could not be found. Check the file location or source address.',
    'session.stale':
        'This playback session is no longer active. Use the current session or reload the source.',
    'decoder.dolby_vision_unsupported':
        'The playback path does not support this Dolby Vision profile or display metadata.',
    'network.protocol_unsupported':
        'The media transport protocol is not supported. Use a supported source protocol.',
    'network.rtmp_handshake_failed':
        'The RTMP connection could not be established. Check the connection and server configuration, then try again.',
    'network.rtmp_stream_unavailable':
        'The RTMP stream is unavailable. Check the stream name and whether the publisher is active.',
    'network.rtmp_disconnected':
        'The RTMP connection was lost during playback. Check the connection and try again.',
    'network.dns_failed':
        'The media host could not be resolved. Check the network connection and source host configuration.',
    'network.http_forbidden':
        'HTTP 403: The media server refused the request. Check access credentials and request configuration.',
    'network.retry_exhausted':
        'The configured network retry attempts were exhausted. Check the connection and try again.',
    'load.cancelled': 'The operation was cancelled.',
    'container.rtmp_track_layout_changed':
        'The RTMP track configuration changed. Reload the stream to continue playback.',
    'container.unsupported':
        'The media container is not supported. Try a compatible version of the media.',
    'policy.unsupported':
        'The requested playback policy is unsupported. Check the playback configuration.',
  };
  test('scheduled retries retain safe reasons and separate IDs', () async {
    final transport = FakeTransport();
    final player = await createFake(transport);
    addTearDown(player.dispose);
    await commit(transport, player);
    final observed = <YlPlayerEvent>[];
    final subscription = player.events.listen(observed.add);
    addTearDown(subscription.cancel);
    const codes = [
      'network.http_status.503',
      'network.connection_lost',
      'network.rtmp_disconnected',
    ];
    for (var i = 0; i < codes.length; i++) {
      transport.callbacks!.onRetryScheduled(
        AndroidRetryScheduledMessage(
          sessionId: 's1',
          revision: 4,
          sequence: 11 + i,
          occurredAtMs: 100 + i,
          retryIndex: i + 1,
          delayMs: 500,
          failure: wireFailure()
            ..code = codes[i]
            ..diagnosticId = 'retry-$i',
        ),
      );
    }
    await flush();
    final retries = observed.whereType<YlRetryScheduledEvent>().toList();
    expect(retries.map((event) => event.failure.code), codes);
    for (var i = 0; i < retries.length; i++) {
      final failure = retries[i].failure;
      expect(failure.scope, YlFailureScope.session);
      expect(failure.retryable, isTrue);
      expect(failure.diagnosticId, 'retry-$i');
      expect(failure.message, isNot(contains('secret')));
      expect(failure.message, isNot('Playback operation failed.'));
    }
    expect(retries.first.failure.message, startsWith('HTTP 503'));
    expect(player.state.failure, isNull);
  });
  for (final entry in messages.entries) {
    test(
      'known ${entry.key} gives safe guidance at native and adapter boundaries',
      () {
        final wire = AndroidFailureMessage(
          category: AndroidFailureCategory.network,
          code: entry.key,
          message: hostile,
          retryable: false,
          scope: AndroidFailureScope.session,
          diagnosticId: 'native-test-1',
        );
        final failure = AndroidCodec.failure(wire);
        expect(failure.message, entry.value);
        expect(failure.code, entry.key);
        expect(failure.retryable, isFalse);
        expect(failure.scope, YlFailureScope.session);
        expect(failure.diagnosticId, 'native-test-1');
        final state = wireState(session: 'rtmp-session-1')
          ..status = AndroidPlaybackStatus.failed
          ..failure = wire;
        final decoded = AndroidCodec.state(state);
        expect(decoded.sessionId, const YlPlaybackSessionId('rtmp-session-1'));
        expect(decoded.failure, failure);
        expect(AndroidCodec.problem(entry.key).failure.message, entry.value);
      },
    );
  }
  test('exhausted decoder resources retain a safe session failure', () {
    final wire = AndroidFailureMessage(
      category: AndroidFailureCategory.resource,
      code: YlFailureCodes.resourceExhausted,
      message: hostile,
      retryable: false,
      scope: AndroidFailureScope.session,
      diagnosticId: 'decoder-budget-1',
    );
    final snapshot = wireState(session: 'decoder-session')
      ..status = AndroidPlaybackStatus.failed
      ..failure = wire;
    final failure = AndroidCodec.state(snapshot).failure!;
    expect(failure.code, YlFailureCodes.resourceExhausted);
    expect(failure.message, 'Playback reached a resource limit.');
    expect(failure.category, YlFailureCategory.resource);
    expect(failure.scope, YlFailureScope.session);
    expect(failure.retryable, isFalse);
    expect(failure.diagnosticId, 'decoder-budget-1');
  });
  test('unknown codes never promote native text or infer a known cause', () {
    for (final code in [
      'custom.unknown',
      'network.http_forbidden.extra',
      'network.rtmp_stream_unavailable.extra',
      hostile,
    ]) {
      final failure = AndroidCodec.failure(
        AndroidFailureMessage(
          category: AndroidFailureCategory.network,
          code: code,
          message: 'network.http_forbidden DNS failed $hostile',
          retryable: false,
          scope: AndroidFailureScope.command,
          diagnosticId: 'native-test-2',
        ),
      );
      expect(failure.message, 'Playback operation failed.');
      expect(
        AndroidCodec.problem(code).failure.message,
        'Playback operation failed.',
      );
    }
  });
}

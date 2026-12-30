import 'dart:async';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yl_player_android/src/android_drm.dart';
import 'package:yl_player_android/src/pigeon/yl_player_android.g.dart';
import 'package:yl_player_platform_interface/yl_player_platform_interface.dart';

void main() {
  final source = YlNetworkSource(
    Uri.parse('https://media.test/a.mpd'),
    format: YlMediaFormat.dash,
    drm: YlWidevineDrm(
      license: YlDrmLicenseEndpoint(Uri.parse('https://license.test')),
    ),
  );
  AndroidDrmLicenseRequest request({
    String load = 'l1',
    int player = 1,
    String exchange = 'key1',
  }) => AndroidDrmLicenseRequest(
    id: AndroidDrmExchangeId(
      surface: AndroidProtectedSurfaceMessage(
        playerId: player,
        surfaceId: 2,
        sessionId: 's1',
        generation: 3,
      ),
      loadRequestId: load,
      epoch: 1,
      requestId: 1,
      exchangeId: exchange,
    ),
    challenge: Uint8List.fromList([7]),
  );
  test(
    'Widevine wire diagnostics redact payloads without changing codec data',
    () {
      final challenge = request();
      final reply = AndroidDrmLicenseReply(
        id: challenge.id,
        response: Uint8List.fromList([41, 42, 43]),
      );
      final http = AndroidHttpRequestMessage(
        headers: {'X-Trace': 'header-marker'},
        credentials: {'Authorization': 'credential-marker'},
      );
      final media = AndroidSourceMessage(
        kind: AndroidSourceKind.network,
        locator: 'https://example.test/hidden.mpd?secret=marker',
        intent: AndroidStreamIntent.onDemand,
        format: AndroidMediaFormat.dash,
        request: http,
      );
      const codec = AndroidDrmFlutterApi.pigeonChannelCodec;
      for (final entry in <String, Object>{
        'AndroidDrmExchangeId': challenge.id,
        'AndroidDrmLicenseRequest': challenge,
        'AndroidDrmLicenseReply': reply,
        'AndroidHttpRequestMessage': http,
        'AndroidSourceMessage': media,
      }.entries) {
        final copy = codec.decodeMessage(codec.encodeMessage(entry.value));
        expect(copy, entry.value);
        expect('$copy', '${entry.key}(<redacted>)');
      }
    },
  );

  group('protected revision ordering', () {
    late _RetryHost host;
    late AndroidDrmChannel bridge;
    late Future<void> mounting;
    late int notifications;

    AndroidProtectedViewAck reply(int revision) => AndroidProtectedViewAck(
      surface: request().id.surface,
      viewId: 10,
      revision: revision,
      attached: true,
    );

    setUp(() {
      host = _RetryHost();
      bridge = AndroidDrmChannel(
        'test',
        AndroidDrmSupportMessage(
          contractVersion: 1,
          playerId: 1,
          androidApi: 35,
          schemeAvailable: true,
        ),
        host: host,
      );
      notifications = 0;
      bridge.onFrameReady = () => notifications++;
      bridge.exchange = (_, _, _) async => YlDrmBytes([8]);
      bridge.begin('l1', source);
      bridge.checkReply('l1', 's1', request().id.surface);
      bridge.commit('l1');
      mounting = bridge.attach(bridge.surface!, 10);
    });
    tearDown(() => bridge.close());

    test('replacement frame before initial reply becomes ready', () async {
      bridge.onProtectedFrame(reply(3));
      expect(bridge.frameReady('s1'), isFalse);
      expect(notifications, 0);
      host.attempts.single.complete(reply(1));
      await mounting;
      expect(bridge.frameReady('s1'), isTrue);
      expect(notifications, 1);
    });

    test('old frame cannot revoke a newer ready frame', () async {
      host.attempts.single.complete(reply(1));
      await mounting;
      bridge.onProtectedFrame(reply(3));
      bridge.onProtectedFrame(reply(1));
      expect(bridge.frameReady('s1'), isTrue);
      bridge.onProtectedFrame(reply(3));
      expect(notifications, 1);
    });

    test('a newer reply still requires a matching or later frame', () async {
      bridge.onProtectedFrame(reply(2));
      host.attempts.single.complete(reply(4));
      await mounting;
      bridge.onProtectedFrame(reply(3));
      expect(bridge.frameReady('s1'), isFalse);
      expect(notifications, 0);
      bridge.onProtectedFrame(reply(4));
      expect(bridge.frameReady('s1'), isTrue);
      expect(notifications, 1);
    });

    test('only the newest pre-ack frame counts against the reply', () async {
      bridge.onProtectedFrame(reply(5));
      bridge.onProtectedFrame(reply(1));
      host.attempts.single.complete(reply(4));
      await mounting;
      expect(bridge.frameReady('s1'), isTrue);
      expect(notifications, 1);
    });
  });

  group('protected detach ownership', () {
    late _RetryHost host;
    late AndroidDrmChannel bridge;
    late YlProtectedVideoSurface surface;

    Future<void> mount(int id) {
      final result = bridge.attach(bridge.surface!, id);
      final current = bridge.surface!;
      final ack = AndroidProtectedViewAck(
        surface: AndroidProtectedSurfaceMessage(
          playerId: current.playerId,
          surfaceId: current.surfaceId,
          sessionId: current.sessionId,
          generation: current.generation,
        ),
        viewId: id,
        revision: 1,
        attached: true,
      );
      host.attempts.last.complete(ack);
      bridge.onProtectedFrame(ack);
      return result;
    }

    setUp(() async {
      host = _RetryHost();
      bridge = AndroidDrmChannel(
        'test',
        AndroidDrmSupportMessage(
          contractVersion: 1,
          playerId: 1,
          androidApi: 35,
          schemeAvailable: true,
        ),
        host: host,
      );
      bridge.exchange = (_, _, _) async => YlDrmBytes([8]);
      bridge.begin('l1', source);
      bridge.checkReply('l1', 's1', request().id.surface);
      bridge.commit('l1');
      surface = bridge.surface!;
      await mount(10);
      expect(bridge.frameReady('s1'), isTrue);
    });
    tearDown(() => bridge.close());

    test('stop fences widget disposal but rejects a stale attach', () async {
      bridge.stop();
      await bridge.detach(surface, 10);
      expect(bridge.surface, isNull);
      expect(bridge.frameReady('s1'), isFalse);
      await expectLater(
        bridge.attach(surface, 10),
        throwsA(
          isA<YlPlayerException>().having(
            (e) => e.failure.code,
            'code',
            YlFailureCodes.sessionStale,
          ),
        ),
      );
      expect(host.attempts, hasLength(1));
      expect(host.detachments, isEmpty);
    });

    test(
      'old surface cannot detach a replacement reusing the view id',
      () async {
        bridge.begin('l2', source);
        bridge.checkReply(
          'l2',
          's2',
          AndroidProtectedSurfaceMessage(
            playerId: 1,
            surfaceId: 4,
            sessionId: 's2',
            generation: 4,
          ),
        );
        bridge.commit('l2');
        await mount(10);
        await bridge.detach(surface, 10);
        expect(bridge.frameReady('s2'), isTrue);
        expect(host.detachments, isEmpty);
      },
    );

    test('old view cannot detach a remount on the same surface', () async {
      await mount(11);
      await bridge.detach(surface, 10);
      expect(bridge.frameReady('s1'), isTrue);
      expect(host.detachments, isEmpty);
    });

    test('only the first matching detach reaches the host', () async {
      final first = bridge.detach(surface, 10);
      final duplicate = bridge.detach(surface, 10);
      expect(bridge.frameReady('s1'), isFalse);
      await Future.wait([first, duplicate]);
      expect(host.detachments.single.viewId, 10);
    });

    test(
      'unmount during attach sends one detach and fences late ack',
      () async {
        final pending = bridge.attach(surface, 11);
        await bridge.detach(surface, 11);
        host.attempts.last.complete(
          AndroidProtectedViewAck(
            surface: request().id.surface,
            viewId: 11,
            revision: 2,
            attached: true,
          ),
        );
        await pending;
        await bridge.detach(surface, 11);
        expect(bridge.frameReady('s1'), isFalse);
        expect(host.detachments.single.viewId, 11);
      },
    );
  });

  for (final unmount in [false, true]) {
    for (final timeout in [false, true]) {
      testWidgets(
        'stale attach ${unmount ? "unmount" : "replacement"} ${timeout ? "timeout" : "failure"} is ignored',
        (tester) async {
          final host = _HeldHost();
          final bridge = AndroidDrmChannel(
            'test',
            AndroidDrmSupportMessage(
              contractVersion: 1,
              playerId: 1,
              androidApi: 35,
              schemeAvailable: true,
            ),
            host: host,
          );
          bridge.exchange = (_, _, _) async => YlDrmBytes([8]);
          bridge.begin('l1', source);
          bridge.checkReply('l1', 's1', request().id.surface);
          bridge.commit('l1');
          final surface = bridge.surface!;
          Object? error;
          var completed = false;
          final attaching = bridge
              .attach(surface, 10)
              .then(
                (_) {
                  completed = true;
                },
                onError: (Object e) {
                  error = e;
                },
              );
          await tester.pump();
          if (unmount) {
            await bridge.detach(surface, 10);
          } else {
            bridge.commit('clear-session');
          }
          if (timeout) {
            await tester.pump(const Duration(seconds: 6));
          } else {
            host.attached.completeError(
              PlatformException(code: 'session.stale'),
            );
            await tester.pump();
          }
          await attaching;
          expect(error, isNull);
          expect(completed, isTrue);
          bridge.close();
        },
      );
    }
  }
  testWidgets(
    'same view retry fences previous success and failure but current failure is published',
    (tester) async {
      final host = _RetryHost();
      final bridge = AndroidDrmChannel(
        'test',
        AndroidDrmSupportMessage(
          contractVersion: 1,
          playerId: 1,
          androidApi: 35,
          schemeAvailable: true,
        ),
        host: host,
      );
      bridge.exchange = (_, _, _) async => YlDrmBytes([8]);
      bridge.begin('l1', source);
      final wire = request().id.surface;
      bridge.checkReply('l1', 's1', wire);
      bridge.commit('l1');
      final surface = bridge.surface!;
      final failures = <Object>[];
      final first = bridge.attach(surface, 10, onFailure: failures.add);
      final second = bridge.attach(surface, 10, onFailure: failures.add);
      final third = bridge.attach(surface, 10, onFailure: failures.add);
      host.attempts[0].complete(
        AndroidProtectedViewAck(
          surface: wire,
          viewId: 10,
          revision: 1,
          attached: true,
        ),
      );
      host.attempts[1].completeError(PlatformException(code: 'session.stale'));
      await first;
      await second;
      bridge.onProtectedFrame(
        AndroidProtectedViewAck(
          surface: wire,
          viewId: 10,
          revision: 1,
          attached: true,
        ),
      );
      expect(bridge.frameReady('s1'), isFalse);
      expect(failures, isEmpty);
      final assertion = expectLater(third, throwsA(isA<YlPlayerException>()));
      await tester.pump(const Duration(seconds: 6));
      await assertion;
      expect(failures, hasLength(1));
      expect(
        (failures.single as YlPlayerException).failure.code,
        YlFailureCodes.drmProtectionInsufficient,
      );
      bridge.close();
    },
  );
  test(
    'wrong owner and duplicate challenge never issue another license POST',
    () async {
      var posts = 0;
      final bridge = AndroidDrmChannel(
        'test',
        AndroidDrmSupportMessage(
          contractVersion: 1,
          playerId: 1,
          androidApi: 35,
          schemeAvailable: true,
        ),
      );
      bridge.exchange = (endpoint, challenge, cancelled) async {
        posts++;
        return YlDrmBytes([8]);
      };
      bridge.begin('l1', source);
      expect(
        (await bridge.exchangeLicense(request(player: 9))).failureCode,
        YlFailureCodes.loadCancelled,
      );
      expect((await bridge.exchangeLicense(request())).response, [8]);
      expect(
        (await bridge.exchangeLicense(request())).failureCode,
        YlFailureCodes.loadCancelled,
      );
      expect(posts, 1);
      bridge.close();
    },
  );
  test('cancel fences a late non-cancellable license response', () async {
    final response = Completer<YlDrmBytes>();
    final bridge = AndroidDrmChannel(
      'test',
      AndroidDrmSupportMessage(
        contractVersion: 1,
        playerId: 1,
        androidApi: 35,
        schemeAvailable: true,
      ),
    );
    bridge.exchange = (_, _, _) => response.future;
    bridge.begin('l1', source);
    final reply = bridge.exchangeLicense(request());
    bridge.cancel('l1');
    expect((await reply).failureCode, YlFailureCodes.loadCancelled);
    response.complete(YlDrmBytes([8]));
    await Future<void>.delayed(Duration.zero);
    expect(bridge.surface, isNull);
    bridge.close();
  });
}

class _HeldHost extends AndroidDrmHostApi {
  final attached = Completer<AndroidProtectedViewAck>();
  @override
  Future<AndroidProtectedViewAck> attachProtectedView(
    AndroidProtectedViewCommand command,
  ) => attached.future;
  @override
  Future<AndroidProtectedViewAck> detachProtectedView(
    AndroidProtectedViewCommand command,
  ) async => AndroidProtectedViewAck(
    surface: command.surface,
    viewId: command.viewId,
    revision: 2,
    attached: false,
  );
  @override
  Future<void> cancelProtectedLoad(String loadRequestId) async {}
}

class _RetryHost extends _HeldHost {
  final detachments = <AndroidProtectedViewCommand>[];
  @override
  Future<AndroidProtectedViewAck> detachProtectedView(
    AndroidProtectedViewCommand command,
  ) {
    detachments.add(command);
    return super.detachProtectedView(command);
  }

  final attempts = <Completer<AndroidProtectedViewAck>>[];
  @override
  Future<AndroidProtectedViewAck> attachProtectedView(
    AndroidProtectedViewCommand command,
  ) {
    final attempt = Completer<AndroidProtectedViewAck>();
    attempts.add(attempt);
    return attempt.future;
  }
}

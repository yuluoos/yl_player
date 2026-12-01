import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:tvs/models/live_channel.dart';
import 'package:tvs/utils/live_player_controller.dart';
import 'package:yl_player/yl_player.dart';

// Preserve a real native load result until after the replacement or stop has completed.
class _Player implements LiveMediaPlayer {
  _Player(this.core);
  final YlPlayerController core;
  final deliverOldResult = Completer<void>();
  final oldError = Completer<String>();

  @override
  Future<void> open(String url) async {
    final uri = Uri.parse(url);
    try {
      final session = await core.load(
        YlNetworkSource(
          uri,
          format: YlMediaFormat.hls,
          request: YlHttpRequest(
            credentials: const {'Authorization': 'Bearer fixture-marker'},
          ),
        ),
      );
      await session.play();
      await session.firstFrame;
    } on YlPlayerException catch (error) {
      if (uri.path == '/old.m3u8') {
        oldError.complete(error.failure.code);
        await deliverOldResult.future;
      }
      rethrow;
    }
  }

  @override
  Future<void> stop() => core.stop();
  @override
  Future<void> dispose() => core.dispose();
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  for (final action in ['ten denials', 'replace', 'stop', 'dispose']) {
    testWidgets('TVS live source diagnostics: $action', (_) async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final oldStarted = Completer<void>();
      final disconnected = Completer<void>();
      final paths = <String>[];
      Socket? delayed;
      addTearDown(() => delayed?.destroy());
      server.listen((request) async {
        paths.add(request.uri.path);
        if (request.uri.path == '/old.m3u8') {
          final socket = await request.response.detachSocket(
            writeHeaders: false,
          );
          delayed = socket;
          socket.listen(
            (_) {},
            onDone: () {
              if (!disconnected.isCompleted) disconnected.complete();
            },
            onError: (Object e) {
              if (!disconnected.isCompleted) disconnected.complete();
            },
          );
          oldStarted.complete();
          return;
        }
        request.response.statusCode = HttpStatus.forbidden;
        await request.response.close();
      });
      final player = _Player(await YlPlayerController.create());
      final controller = LivePlayerController(player: player);
      addTearDown(controller.dispose);
      addTearDown(() {
        if (!player.deliverOldResult.isCompleted)
          player.deliverOldResult.complete();
      });
      String url(String name) =>
          'http://127.0.0.1:${server.port}/$name.m3u8?token=query-marker';
      if (action == 'ten denials') {
        final numbers = List.generate(10, (i) => i + 1);
        await controller.play(
          LiveChannel(
            name: 'Owned',
            urls: numbers.map((n) => url('$n')).toList(),
          ),
        );
        expect(paths, numbers.map((n) => '/$n.m3u8').toList());
        final state = controller.state as LivePlayerError;
        for (final text in [state.message, state.diagnostics]) {
          expect(
            RegExp(r'源 (\d+)/10').allMatches(text).map((m) => int.parse(m[1]!)),
            numbers.take(8),
          );
          expect(text, contains('另有 2 次失败'));
          for (final marker in [
            'query-marker',
            'fixture-marker',
            '127.0.0.1',
            '.m3u8',
          ]) {
            expect(text, isNot(contains(marker)));
          }
        }
        expect(
          'network.http_forbidden'.allMatches(state.diagnostics).length,
          8,
        );
        expect(
          RegExp(
            r'diagnosticId=[^\s,;)]+',
          ).allMatches(state.diagnostics).length,
          8,
        );
        return;
      }

      final pending = controller.play(
        LiveChannel(name: 'Old', urls: [url('old'), url('unused')]),
      );
      await oldStarted.future.timeout(const Duration(seconds: 10));
      if (action == 'replace') {
        await controller.play(LiveChannel(name: 'New', urls: [url('new')]));
        expect(
          (controller.state as LivePlayerError).diagnostics,
          contains('network.http_forbidden'),
        );
      } else if (action == 'stop') {
        await controller.stop();
        expect(controller.state, isA<LivePlayerIdle>());
      } else {
        await controller.dispose();
      }
      final current = controller.state;
      expect(
        await player.oldError.future.timeout(const Duration(seconds: 10)),
        isIn([YlFailureCodes.loadCancelled, YlFailureCodes.playerDisposed]),
      );
      await disconnected.future.timeout(const Duration(seconds: 10));
      player.deliverOldResult.complete();
      await pending.timeout(const Duration(seconds: 10));
      expect(controller.state, same(current));
      expect(paths, ['/old.m3u8', if (action == 'replace') '/new.m3u8']);
    });
  }
}

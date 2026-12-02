import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:yl_player/yl_player.dart';
import 'range_media_server.dart';

Future<YlFailure> rejected(Future<dynamic> op) async {
  try {
    await op;
  } on YlPlayerException catch (e) {
    return e.failure;
  }
  throw StateError('unexpected success');
}

const policy = YlNetworkPolicy.managed(
  maxRetries: 0,
  connectTimeout: Duration(seconds: 6),
  readTimeout: Duration(seconds: 5),
);
Future<Map<String, Object?>> run() async {
  final player = await YlPlayerController.create(
    options: const YlPlayerOptions(
      decoderPolicy: YlDecoderPolicy.systemDefault,
      audioPolicy: YlAudioPolicy.appManaged,
    ),
  );
  runApp(
    Directionality(
      textDirection: TextDirection.ltr,
      child: YlPlayerView(controller: player),
    ),
  );
  final local = await Directory.systemTemp.createTemp('apple-races');
  final entered = Completer<void>(), release = Completer<void>();
  final events = <YlPlaybackFailedEvent>[];
  final subscription = player.events
      .where((e) => e is YlPlaybackFailedEvent)
      .cast<YlPlaybackFailedEvent>()
      .listen(events.add);
  final asset = 'assets/test_media/network_seek_h264_aac.mkv';
  final server = await RangeMediaServer.start(
    asset: asset,
    beforeResponse: (_) {
      if (!entered.isCompleted) entered.complete();
      return release.future;
    },
    scriptedResponses: [const RangeMediaResponse.status(403)],
  );
  final healthy = await RangeMediaServer.start(asset: asset);
  final source = YlNetworkSource(
    healthy.mediaUri.replace(host: 'localhost'),
    format: YlMediaFormat.matroska,
    networkPolicy: policy,
  );
  try {
    final f = File('${local.path}/sample.mkv');
    await f.writeAsBytes((await rootBundle.load(asset)).buffer.asUint8List());
    final old = await player.load(YlFileSource(f.path));
    await old.ready;
    await old.play();
    final pending = rejected(
      player.load(
        YlNetworkSource(
          server.mediaUri,
          format: YlMediaFormat.matroska,
          networkPolicy: policy,
        ),
      ),
    );
    await entered.future.timeout(const Duration(seconds: 7));
    await player.stop().timeout(const Duration(seconds: 7));
    final cancelled = await pending.timeout(const Duration(seconds: 7));
    final stale = await rejected(old.play());
    if (cancelled.code != 'load.cancelled' || stale.code != 'session.stale')
      throw StateError(
        'unexpected cancellation: ${cancelled.code}, ${stale.code}',
      );
    final current = await player.load(source);
    await current.ready;
    await current.play();
    release.complete();
    final t = player.state.timeline.position;
    await player.states
        .firstWhere(
          (s) =>
              s.sessionId == current.id &&
              s.timeline.position > t + const Duration(milliseconds: 450),
        )
        .timeout(const Duration(seconds: 10));
    if (player.state.failure != null ||
        events.any((e) => e.sessionId == current.id) ||
        healthy.requests.isEmpty)
      throw StateError('late failure replaced healthy playback');
    await player.stop();
    final late = await rejected(current.play());
    if (late.code != 'session.stale') throw StateError(late.code);
    final timeoutServer = await HttpServer.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    final observed = Completer<void>();
    timeoutServer.listen((req) {
      if (!observed.isCompleted) observed.complete();
    });
    late YlFailure timedOut;
    try {
      timedOut = await rejected(
        player.load(
          YlNetworkSource(
            Uri.http('localhost:${timeoutServer.port}', '/delayed.mkv'),
            format: YlMediaFormat.matroska,
            networkPolicy: policy,
          ),
        ),
      ).timeout(const Duration(seconds: 12));
    } finally {
      await timeoutServer.close(force: true);
    }
    if (!observed.isCompleted || timedOut.code != 'network.retry_exhausted')
      throw StateError('positive host / silent HTTP: ${timedOut.code}');
    final stall = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    int requests = 0;
    stall.listen((req) async {
      requests++;
      req.response.headers.contentType = ContentType('application', 'dash+xml');
      req.response.contentLength = 10000;
      req.response.bufferOutput = false;
      req.response.write('<MPD ');
      try {
        await req.response.flush();
      } catch (_) {}
    });
    late YlFailure readError;
    try {
      readError = await rejected(
        player.load(
          YlNetworkSource(
            Uri.http('localhost:${stall.port}', '/partial.mpd'),
            format: YlMediaFormat.dash,
            networkPolicy: policy,
          ),
        ),
      ).timeout(const Duration(seconds: 15));
    } finally {
      await stall.close(force: true);
    }
    if (requests != 1 || readError.code != 'network.read_timeout')
      throw StateError(
        'DASH read after headers: ${readError.code}, requests=$requests',
      );
    return {
      'partialManifestPublicCode': readError.code,
      'partialManifestRequests': requests,
      'cancel': cancelled.code,
      'oldSession': stale.code,
      'stoppedSession': late.code,
      'late403CurrentFailures': events
          .where((e) => e.sessionId == current.id)
          .length,
      'positiveHost': 'localhost',
      'positiveRequests': healthy.requests.length,
      'silentRandomAccessFinal': timedOut.code,
      'readReference': timedOut.diagnosticId,
    };
  } finally {
    if (!release.isCompleted) release.complete();
    await subscription.cancel();
    await player.dispose();
    await healthy.close();
    await server.close();
    await local.delete(recursive: true);
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  print('RACE_START');
  try {
    final r = await run().timeout(const Duration(seconds: 85));
    stdout.writeln('RACE_RESULT ${jsonEncode(r)}');
    await stdout.flush();
    exit(0);
  } catch (e, stack) {
    stdout.writeln(
      'RACE_FAILURE $e ${stack.toString().split("\n").take(3).join(" ")}',
    );
    await stdout.flush();
    exit(1);
  }
}

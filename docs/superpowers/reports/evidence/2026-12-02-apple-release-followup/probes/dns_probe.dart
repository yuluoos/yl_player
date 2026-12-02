import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter/foundation.dart';
import 'package:yl_player/yl_player.dart';

final host =
    Platform.environment['YL_TEST_DNS_HOST'] ??
    'yl-7f465c56e4f04cffa2449f9bf5c55a7b.msftncsi.com';

Future<Map<String, Object?>> probe() async {
  final lookupClock = Stopwatch()..start();
  try {
    final addresses = await InternetAddress.lookup(
      host,
    ).timeout(const Duration(seconds: 75));
    return {'resolver': 'returnedAddresses', 'count': addresses.length};
  } on SocketException catch (e) {
    // Darwin EAI_NONAME/EAI_NODATA identify an absent host or address.
    if (![7, 8].contains(e.osError?.errorCode))
      return {'resolver': 'otherSocketError', 'errno': e.osError?.errorCode};
  } on TimeoutException {
    return {'resolver': 'lookupTimeout'};
  }
  final result = <String, Object?>{
    'resolver': 'negative',
    'lookupMilliseconds': lookupClock.elapsedMilliseconds,
  };
  final manifest = await rootBundle.loadString(
    'assets/test_media/dash_variants/manifest.mpd',
  );
  final rewritten = manifest.replaceAll(
    '<BaseURL>period',
    '<BaseURL>https://$host/private-media/period',
  );
  if (rewritten == manifest) throw StateError('Missing fixture child URLs');
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final paths = <String>[];
  server.listen((r) async {
    paths.add(r.uri.path);
    if (r.uri.path == '/manifest.mpd') {
      r.response.headers.contentType = ContentType('application', 'dash+xml');
      r.response.write(rewritten);
    } else {
      r.response.statusCode = HttpStatus.notFound;
    }
    await r.response.close();
  });
  try {
    for (final child in [false, true]) {
      final player = await YlPlayerController.create(
        options: const YlPlayerOptions(
          decoderPolicy: YlDecoderPolicy.systemDefault,
          audioPolicy: YlAudioPolicy.appManaged,
        ),
      );
      try {
        runApp(
          Directionality(
            textDirection: TextDirection.ltr,
            child: YlPlayerView(controller: player),
          ),
        );
        final attemptClock = Stopwatch()..start();
        final uri = child
            ? Uri.http('127.0.0.1:${server.port}', '/manifest.mpd')
            : Uri.https(host, '/private-manifest.mpd');
        late YlFailure failure;
        try {
          final session = await player
              .load(
                YlNetworkSource(
                  uri,
                  format: YlMediaFormat.dash,
                  networkPolicy: const YlNetworkPolicy.managed(
                    connectTimeout: Duration(seconds: 15),
                    readTimeout: Duration(seconds: 15),
                    maxRetries: 0,
                  ),
                ),
              )
              .timeout(const Duration(seconds: 25));
          await session.play();
          failure =
              player.state.failure ??
              (await player.states
                      .firstWhere((s) => s.failure != null)
                      .timeout(const Duration(seconds: 15)))
                  .failure!;
        } on YlPlayerException catch (e) {
          failure = e.failure;
        }
        final message = '${failure.message} ${failure.diagnosticId} $failure';
        result[child ? 'child' : 'manifest'] = {
          'code': failure.code,
          'attemptMilliseconds': attemptClock.elapsedMilliseconds,
          'message': message.contains(host) ? 'host exposed' : failure.message,
          'scope': failure.scope.name,
          'reference': failure.diagnosticId,
          'diagnosticPresent': failure.diagnosticId.isNotEmpty,
          'redacted': ![
            host,
            'private-media',
            'private-manifest',
            '127.0.0.1',
          ].any(message.contains),
        };
      } on TimeoutException {
        result[child ? 'child' : 'manifest'] = {'observation': 'deadline'};
      } finally {
        await player.dispose();
      }
    }
    result['localManifestRequests'] = paths
        .where((p) => p == '/manifest.mpd')
        .length;
    result['otherLocalRequests'] = paths
        .where((p) => p != '/manifest.mpd')
        .length;
  } finally {
    await server.close(force: true);
  }
  return result;
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final result = await probe().timeout(
    const Duration(seconds: 245),
    onTimeout: () => {'observation': 'outerDeadline'},
  );
  stdout.writeln(
    'DNS_RESULT ${jsonEncode({...result, 'release': kReleaseMode})}',
  );
  await stdout.flush();
  exit(0);
}

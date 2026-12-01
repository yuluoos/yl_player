import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:tvs/models/app_error.dart';
import 'package:tvs/providers/live_source_provider.dart';
import 'package:tvs/session/network_service.dart';
import 'package:tvs/session/outbound_http.dart';
import 'package:tvs/utils/live_source_error.dart';
import 'package:yl_player/yl_player.dart';
import 'package:yl_player_source_resolver/yl_player_source_resolver.dart';

import 'support/authenticated_hls_server.dart';

void check(bool passed, String stage) {
  if (!passed) throw StateError(stage);
}

class _Documents extends PathProviderPlatform {
  _Documents(this.path);
  final String path;
  @override
  Future<String> getApplicationDocumentsPath() async => path;
}

Future<void> subscriptions() async {
  final temp = await Directory.systemTemp.createTemp('release-refresh-');
  final savedPlatform = PathProviderPlatform.instance;
  PathProviderPlatform.instance = _Documents(temp.path);
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final network = NetworkService(NetworkConfig());
  final consumer = ProviderContainer(
    overrides: [networkServiceProvider.overrideWithValue(network)],
  );
  var body = '#EXTM3U\n#EXTINF:-1,News\nhttps://media.invalid/news';
  server.listen((r) async {
    r.response.write(body);
    await r.response.close();
  });
  final url = 'http://127.0.0.1:${server.port}/list?token=private-marker';
  try {
    await consumer.read(liveSourceProvider.future);
    await consumer.read(liveSourceProvider.notifier).add('Fixture', url);
    final before = await consumer.read(liveSourceProvider.future);
    final file = File('${temp.path}/live_sources/live_sources.json');
    final bytes = await file.readAsBytes();
    check(before.single.channels.single.name == 'News', 'initial subscription');
    for (final (content, code) in [
      ('<html>private-marker</html>', 'html'),
      ('', 'noChannels'),
      ('#EXTM3U\n', 'noChannels'),
    ]) {
      body = content;
      try {
        await consumer.read(liveSourceProvider.notifier).refresh(url);
        throw StateError('invalid refresh admitted');
      } on SubscriptionError catch (e) {
        final detail = e.error as LiveSourceFailure;
        check(
          detail.code == code &&
              detail.phase == 'parse' &&
              detail.diagnosticId.isNotEmpty &&
              !e.message.contains('private-marker'),
          'parse diagnostic',
        );
      }
      check(
        listEquals(before, await consumer.read(liveSourceProvider.future)) &&
            listEquals(bytes, await file.readAsBytes()),
        'preserved subscription',
      );
    }
    body = '#EXTM3U\n#EXTINF:-1,Sports\nhttps://media.invalid/sports';
    await consumer.read(liveSourceProvider.notifier).refresh(url);
    check(
      (await consumer.read(
            liveSourceProvider.future,
          )).single.channels.single.name ==
          'Sports',
      'valid refresh',
    );
  } finally {
    consumer.dispose();
    network.dio.close(force: true);
    await server.close(force: true);
    PathProviderPlatform.instance = savedPlatform;
    await temp.delete(recursive: true);
  }
}

Future<void> scripts() async {
  final resolver = YlScriptResolver(
    limits: const YlScriptLimits(timeout: Duration(milliseconds: 500)),
  );
  try {
    for (final (source, code) in [
      ('function main(){while(true){}}', 'script.timeout'),
      ('function main(p){return mytv[p]()}', 'script.host_api_unsupported'),
      ('function main(p){return {other:p}}', 'script.invalid_result'),
    ]) {
      final job = resolver.resolveSource(source, parameters: 'private-marker');
      try {
        await job.result.timeout(const Duration(seconds: 5));
        throw StateError('invalid script succeeded');
      } on YlScriptException catch (e) {
        check(
          e.code == code &&
              e.diagnosticId == job.diagnosticId &&
              !e.toString().contains('private-marker'),
          'script fault $code',
        );
      }
      final recovered = await resolver
          .resolveSource(
            'function main(){return {url:"https://media.invalid/ok"}}',
          )
          .result;
      check(recovered.uri.path == '/ok', 'resolver reuse');
    }
  } finally {
    await resolver.dispose();
  }
}

Future<void> hls() async {
  final origin = await AuthenticatedHlsServer.start(
    sameOrigin: true,
    forbiddenPath: '/key.bin',
  );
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
    await WidgetsBinding.instance.endOfFrame;
    final src = YlNetworkSource(
      origin.masterUri.replace(query: 'token=private-marker'),
      format: YlMediaFormat.hls,
      request: YlHttpRequest(
        credentials: const {'Authorization': 'Bearer fixture-marker'},
      ),
    );
    late YlFailure failure;
    try {
      final session = await player.load(src);
      await session.play();
      failure =
          player.state.failure ??
          (await player.states
                  .firstWhere((s) => s.failure != null)
                  .timeout(const Duration(seconds: 30)))
              .failure!;
    } on YlPlayerException catch (e) {
      failure = e.failure;
    }
    final denied = origin.requestsFor('/key.bin');
    check(
      denied.length == 1 &&
          denied.single.header('authorization') == 'Bearer fixture-marker',
      'key request budget',
    );
    check(
      failure.code == YlFailureCodes.networkHttpForbidden &&
          !failure.retryable &&
          failure.diagnosticId.isNotEmpty &&
          !failure.toString().contains('private-marker'),
      'public key denial',
    );
    origin.forbiddenPath = null;
    final recovered = await player.load(src);
    await recovered.play();
    await recovered.firstFrame.timeout(const Duration(seconds: 20));
  } finally {
    await player.dispose();
    await origin.close();
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final passed = <String>[];
  try {
    check(kReleaseMode, 'release mode');
    for (final (name, run) in [
      ('subscription refresh', subscriptions),
      ('resolver faults and reuse', scripts),
      ('HLS key refusal and recovery', hls),
    ]) {
      await run().timeout(const Duration(seconds: 60));
      passed.add(name);
    }
    final receipt = jsonEncode({'release': true, 'passed': passed});
    if (Platform.isIOS) {
      final documents = await getApplicationDocumentsDirectory();
      await File(
        '${documents.path}/acceptance.json',
      ).writeAsString(receipt, flush: true);
    }
    stdout.writeln(receipt);
    await stdout.flush();
    exit(0);
  } catch (e) {
    stderr.writeln(
      'Release consumer failed after ${passed.length} checks: ${e.runtimeType} ${e is StateError ? e.message : ""}',
    );
    await stderr.flush();
    exit(1);
  }
}

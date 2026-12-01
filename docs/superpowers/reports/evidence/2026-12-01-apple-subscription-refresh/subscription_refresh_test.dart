import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:tvs/models/app_error.dart';
import 'package:tvs/providers/live_source_provider.dart';
import 'package:tvs/session/network_service.dart';
import 'package:tvs/session/outbound_http.dart';
import 'package:tvs/utils/live_source_error.dart';

class _TestDocuments extends PathProviderPlatform {
  _TestDocuments(this.directory);
  final Directory directory;

  @override
  Future<String> getApplicationDocumentsPath() async => directory.path;
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const initial =
      '#EXTM3U\n#EXTINF:-1,News\nhttps://media.invalid/news\n'
      '#EXTINF:-1,Music\nhttps://media.invalid/music';
  const replacement =
      '#EXTM3U\n#EXTINF:-1,Sports\nhttps://media.invalid/sports';

  for (final (label, invalidBody, expectedCode, reason) in [
    ('HTML', '<!doctype html><html>private-body-marker</html>', 'html', '网页'),
    ('empty body', '', 'noChannels', '未解析到频道'),
    ('header-only M3U', '#EXTM3U\n', 'noChannels', '未解析到频道'),
  ]) {
    testWidgets('TVS retains channels when refresh returns $label', (_) async {
      final directory = await Directory.systemTemp.createTemp('err01-');
      addTearDown(() => directory.delete(recursive: true));
      final previous = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _TestDocuments(directory);
      addTearDown(() => PathProviderPlatform.instance = previous);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final uri = Uri.http('127.0.0.1:${server.port}', '/subscription.m3u', {
        'token': 'private-query-marker',
      });
      var body = initial;
      final requests = <Uri>[];
      server.listen((request) async {
        requests.add(request.uri);
        request.response.headers.contentType =
            body == invalidBody && label == 'HTML'
            ? ContentType.html
            : ContentType.text;
        request.response.write(body);
        await request.response.close();
      });
      final network = NetworkService(NetworkConfig());
      addTearDown(() => network.dio.close(force: true));
      ProviderContainer openConsumer() {
        final container = ProviderContainer(
          overrides: [networkServiceProvider.overrideWithValue(network)],
        );
        addTearDown(container.dispose);
        return container;
      }

      final consumer = openConsumer();
      expect(await consumer.read(liveSourceProvider.future), isEmpty);
      await consumer
          .read(liveSourceProvider.notifier)
          .add('Local', uri.toString());
      final saved = await consumer.read(liveSourceProvider.future);
      expect(saved.single.channels.map((c) => c.name), ['News', 'Music']);
      final store = File('${directory.path}/live_sources/live_sources.json');
      final originalBytes = await store.readAsBytes();
      body = invalidBody;
      try {
        await consumer
            .read(liveSourceProvider.notifier)
            .refresh(uri.toString());
        fail('An invalid refresh was accepted');
      } on SubscriptionError catch (error) {
        expect(error.message, contains(reason));
        expect(error.message, contains('未更新频道'));
        final diagnostic = error.error as LiveSourceFailure;
        expect(diagnostic.phase, 'parse');
        expect(diagnostic.code, expectedCode);
        expect(diagnostic.retryable, isFalse);
        expect(diagnostic.diagnosticId, isNotEmpty);
        expect(error.message, contains(diagnostic.diagnosticId));
        for (final marker in [
          uri.host,
          uri.path,
          'private-query-marker',
          'private-body-marker',
        ]) {
          expect(
            '${error.message} $error $diagnostic',
            isNot(contains(marker)),
          );
        }
      }
      expect(await consumer.read(liveSourceProvider.future), saved);
      expect(await store.readAsBytes(), originalBytes);
      expect(await openConsumer().read(liveSourceProvider.future), saved);
      final target = Uri(path: uri.path, query: uri.query);
      expect(requests, [target, target]);

      body = replacement;
      await consumer.read(liveSourceProvider.notifier).refresh(uri.toString());
      final updated = await consumer.read(liveSourceProvider.future);
      expect(updated.single.channels.map((c) => c.name), ['Sports']);
      expect(await openConsumer().read(liveSourceProvider.future), updated);
      expect(requests, [target, target, target]);
    });
  }
}

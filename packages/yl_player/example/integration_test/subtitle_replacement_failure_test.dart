import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:yl_player/yl_player.dart';

import '../../test/support/pgs_fixture.dart';
import 'support/apple_strict_support.dart';
import 'support/authenticated_hls_server.dart';
import 'support/subtitle_font_fallback.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'rejected subtitle batches preserve the playing cue and session',
    (tester) async {
      final source = await _video();
      final dir = await Directory.systemTemp.createTemp(
        'subtitle-replacement-',
      );
      addTearDown(() => dir.delete(recursive: true));
      Future<YlExternalSubtitle> track(String text) async {
        final file = await File(
          '${dir.path}/$text.srt',
        ).writeAsString('1\n00:00:00,000 --> 00:01:00,000\n$text\n');
        return YlExternalSubtitle(
          id: 'captions',
          source: YlFileSource(file.path),
          format: YlSubtitleFormat.srt,
        );
      }

      final original = await track('Original cue');
      final replacement = await track('Replacement cue');
      final malformed = await File(
        '${dir.path}/private.srt',
      ).writeAsString('private-subtitle-marker');
      final oversized = await File(
        '${dir.path}/private.sup',
      ).writeAsBytes([...pgsPcs(width: 8193), ...pgsEnd()]);
      final player = await YlPlayerController.create(enableTextSubtitles: true);
      addTearDown(player.dispose);
      final failures = <YlPlaybackFailedEvent>[];
      final events = player.events
          .where((event) => event is YlPlaybackFailedEvent)
          .cast<YlPlaybackFailedEvent>()
          .listen(failures.add);
      addTearDown(events.cancel);
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: YlPlayerView(controller: player),
        ),
      );
      final session = await player.load(source);
      await readyAndPlay(player, session);
      await session.replaceExternalSubtitles([original]);
      await session.selectSubtitleTrack('captions');
      await session.setSubtitleOffset(const Duration(milliseconds: -250));
      await tester.pump();
      expect(find.text('Original cue', findRichText: true), findsOneWidget);
      final selected = player.state.subtitles;
      expect(selected.selectedTrackId, 'captions');
      expect(selected.offset, const Duration(milliseconds: -250));

      for (final (file, format, code, category) in [
        (
          malformed,
          YlSubtitleFormat.srt,
          YlFailureCodes.subtitleMalformed,
          YlFailureCategory.source,
        ),
        (
          oversized,
          YlSubtitleFormat.pgs,
          YlFailureCodes.subtitleTooLarge,
          YlFailureCategory.resource,
        ),
      ]) {
        try {
          await session.replaceExternalSubtitles([
            replacement,
            YlExternalSubtitle(
              id: 'invalid',
              source: YlFileSource(file.path),
              format: format,
            ),
          ]);
          fail('A batch containing an invalid $format track was accepted');
        } on YlPlayerException catch (error) {
          expect(error.failure.code, code);
          expect(error.failure.category, category);
          expect(error.failure.scope, YlFailureScope.command);
          expect(error.failure.diagnosticId, isNotEmpty);
          final publicText =
              '${error.failure.message} ${error.failure.diagnosticId} $error';
          expect(publicText, isNot(contains(dir.path)));
          expect(publicText, isNot(contains('private-subtitle-marker')));
        }
        final position = player.state.timeline.position;
        await stateWhere(
          player,
          (s) =>
              s.timeline.position >
              position + const Duration(milliseconds: 500),
        );
        expect(player.state.status, YlPlaybackStatus.playing);
        expect(player.state.sessionId, session.id);
        expect(player.state.failure, isNull);
        expect(player.state.subtitles, selected);
        await tester.pump();
        expect(find.text('Original cue', findRichText: true), findsOneWidget);
        expect(find.text('Replacement cue', findRichText: true), findsNothing);
      }
      await session.replaceExternalSubtitles([replacement]);
      await tester.pump();
      expect(find.text('Replacement cue', findRichText: true), findsOneWidget);
      expect(find.text('Original cue', findRichText: true), findsNothing);
      expect(player.state.sessionId, session.id);
      expect(failures, isEmpty);
      await player.stop();
    },
  );
  testWidgets(
    'unavailable ASS font renders fallback glyphs and video continues',
    (tester) async {
      await verifyMissingAssFont(tester, await _video());
    },
  );
}

Future<YlNetworkSource> _video() async {
  final server = await AuthenticatedHlsServer.start(
    sameOrigin: true,
    segmentAsset: 'assets/test_media/hls_cadence_16s.ts',
    codecs: 'avc1.42c00d',
    resolution: '160x90',
    durationSeconds: 16,
  );
  addTearDown(server.close);
  return YlNetworkSource(server.masterUri, format: YlMediaFormat.hls);
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:yl_player/yl_player.dart';

import '../../test/support/pgs_fixture.dart';
import 'support/android_frame_observation.dart';
import 'support/apple_strict_support.dart';
import 'support/gated_android_media_server.dart';
import 'support/range_media_server.dart';
import 'support/subtitle_font_fallback.dart';

const asset = 'assets/test_media/network_seek_h264_aac.mkv';
const probe = MethodChannel('yl_player_example/debug/frame_observation');

YlNetworkSource media(Uri uri) => YlNetworkSource(
  uri,
  format: YlMediaFormat.matroska,
  networkPolicy: strictNetwork,
);

Future<Map<String, int>> sample(
  String id,
  String phase, {
  bool candidate = false,
}) async {
  final observer = AndroidFrameObservation();
  final attached = candidate
      ? await observer.install(id)
      : await observer.installActive(id);
  try {
    final values = (await probe.invokeMapMethod<String, int>('bufferBudget'))!;
    debugPrint(
      'YL_BUDGET phase=$phase owner=${attached['sessionId']} values=${jsonEncode(values)}',
    );
    expect(values['targetBytes'], greaterThan(0));
    expect(
      values['allocatedBytes'],
      inInclusiveRange(0, values['targetBytes']!),
    );
    return values;
  } finally {
    await observer.remove();
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('current and held candidate have observable allocator budgets', (
    tester,
  ) async {
    final first = await RangeMediaServer.start(asset: asset);
    final next = await GatedAndroidMediaServer.start();
    addTearDown(first.close);
    addTearDown(next.close);
    final player = await appleController(tester);
    final old = await player.load(media(first.mediaUri));
    await readyAndPlay(player, old);
    expect(
      (await sample(old.id.value, 'initial'))['allocatedBytes'],
      greaterThan(0),
    );
    await expectLater(
      player.load(
        media(next.uri),
        options: const YlLoadOptions(bufferStrategy: strictBuffer),
      ),
      failureCode(YlFailureCodes.policyUnsupported),
    );
    expect(next.requested.isCompleted, isFalse);
    expect(player.state.sessionId, old.id);
    final loading = player.load(media(next.uri));
    unawaited(loading.then<void>((_) {}, onError: (Object _) {}));
    await next.requested.future.timeout(const Duration(seconds: 10));
    await sample(old.id.value, 'currentDuringLoad');
    await sample(old.id.value, 'beforePrefix', candidate: true);
    next.prefix.complete();
    await next.deliveredPrefix.future.timeout(const Duration(seconds: 10));
    Map<String, int> observed;
    final deadline = Stopwatch()..start();
    do {
      observed = await sample(old.id.value, 'candidatePrefix', candidate: true);
      if (observed['allocatedBytes']! > 0) break;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    } while (deadline.elapsed < const Duration(seconds: 5));
    expect(observed['allocatedBytes'], greaterThan(0));
    expect(player.state.sessionId, old.id);
    next.remainder.complete();
    final winner = await loading;
    await readyAndPlay(player, winner);
    await expectLater(old.play(), failureCode(YlFailureCodes.sessionStale));
    expect(
      (await sample(winner.id.value, 'committed'))['allocatedBytes'],
      greaterThan(0),
    );
    await player.stop();
    expect(player.state.status, YlPlaybackStatus.idle);
  });

  testWidgets(
    'reordered AVC rejects a hard buffer limit before I/O and keeps playing',
    (tester) => verifyReorderedBufferRejection(
      tester,
      'assets/test_media/long_60fps_h264_aac.mkv',
    ),
  );

  if (_legacyAndroid) {
    testWidgets(
      'legacy AVC plays from file without claiming strict hardware support',
      verifyLegacyAvcFile,
    );
  }

  // Some AVC decoders reject the 160x90 fixture before the buffer check.
  // Exercise the same contract separately on a larger stream with B frames.
  testWidgets(
    '320x180 reordered AVC preserves playback after hard buffer rejection',
    (tester) => verifyReorderedBufferRejection(
      tester,
      'assets/test_media/format_matrix/continuous-avc-aac.mkv',
    ),
  );

  testWidgets('interrupted HTTP body resumes at the delivered byte and seeks', (
    tester,
  ) async {
    const cut = 262144;
    const validator = '"owned-v1"';
    final source = await RangeMediaServer.start(
      asset: asset,
      etag: validator,
      // The extractor reads the header and trailer cues, then reopens the media.
      scriptedResponses: const [
        RangeMediaResponse.automatic(),
        RangeMediaResponse.automatic(),
        RangeMediaResponse.truncated(cut),
      ],
    );
    addTearDown(source.close);
    final player = await appleController(tester);
    final session = await player.load(media(source.mediaUri));
    await readyAndPlay(player, session);
    final interrupted = source.requests.singleWhere(
      (r) => r.truncatedAt != null,
    );
    final offset = interrupted.truncatedAt!;
    final expectedRange = 'bytes=$offset-${source.lengthInBytes - 1}';
    final resumed = source.requests.where(
      (r) => r.header('range') == expectedRange,
    );
    final deadline = Stopwatch()..start();
    while (resumed.isEmpty && deadline.elapsed < const Duration(seconds: 8)) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    debugPrint(
      'YL_RANGE cut=$offset requests=${jsonEncode(source.requests.map((r) => [r.header("range"), r.statusCode, r.truncatedAt]).toList())}',
    );
    expect(resumed, hasLength(1));
    expect(
      source.requests.indexOf(resumed.single),
      source.requests.indexOf(interrupted) + 1,
    );
    expect(resumed.single.header('if-range'), validator);
    expect(resumed.single.statusCode, HttpStatus.partialContent);
    await sample(session.id.value, 'reconnected');
    await session.seekTo(const Duration(seconds: 14));
    await stateWhere(
      player,
      (s) => s.timeline.position > const Duration(milliseconds: 14500),
    );
    await sample(session.id.value, 'afterSeek');
    expect(player.state.sessionId, session.id);
    expect(player.state.failure, isNull);
    debugPrint(
      'YL_RESUME total=${source.requests.length} resumes=${resumed.length} offset=$offset afterSeekMs=${player.state.timeline.position.inMilliseconds}',
    );
    await player.stop();
  });

  testWidgets(
    '403 redacts source and credentials without retrying, then recovers',
    (tester) async {
      final source = await RangeMediaServer.start(
        asset: asset,
        scriptedResponses: const [RangeMediaResponse.status(403)],
      );
      addTearDown(source.close);
      final player = await appleController(tester);
      const markers = [
        'owned-private-path',
        'owned-query-value',
        'owned-header-value',
        'owned-auth-value',
      ];
      final rejected = YlNetworkSource(
        source.mediaUri.replace(
          path: '/${markers[0]}',
          queryParameters: {'token': markers[1]},
        ),
        format: YlMediaFormat.matroska,
        networkPolicy: strictNetwork,
        request: YlHttpRequest(
          headers: {'X-Trace': markers[2]},
          credentials: {'Authorization': 'Bearer ${markers[3]}'},
        ),
      );
      try {
        await player.load(rejected);
        fail('A forbidden source must be rejected');
      } on YlPlayerException catch (e) {
        final f = e.failure;
        expect(f.code, YlFailureCodes.networkHttpForbidden);
        expect(f.retryable, isFalse);
        expect(f.diagnosticId, isNotEmpty);
        for (final marker in [...markers, '127.0.0.1']) {
          expect(
            [f.message, f.diagnosticId, f.toString(), e.toString()].join(' '),
            isNot(contains(marker)),
          );
        }
        debugPrint(
          'YL_DIAG code=${f.code} category=${f.category.name} retryable=${f.retryable} checked=${markers.length}',
        );
      }
      expect(source.requests, hasLength(1));
      expect(
        source.requests.single.header('authorization'),
        'Bearer ${markers[3]}',
      );
      expect(player.state.sessionId, isNull);
      final recovered = await player.load(media(source.mediaUri));
      await readyAndPlay(player, recovered);
      await player.stop();
    },
  );

  testWidgets('oversized PGS canvas leaves the current video advancing', (
    tester,
  ) async {
    final source = await RangeMediaServer.start(asset: asset);
    addTearDown(source.close);
    final dir = await Directory.systemTemp.createTemp('owned-pgs-');
    addTearDown(() => dir.delete(recursive: true));
    final sup = await File(
      '${dir.path}/canvas.sup',
    ).writeAsBytes([...pgsPcs(width: 8193), ...pgsEnd()]);
    final player = await YlPlayerController.create(enableTextSubtitles: true);
    addTearDown(player.dispose);
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: YlPlayerView(controller: player),
      ),
    );
    final session = await player.load(media(source.mediaUri));
    await readyAndPlay(player, session);
    await expectLater(
      session.replaceExternalSubtitles([
        YlExternalSubtitle(
          id: 'oversized',
          source: YlFileSource(sup.path),
          format: YlSubtitleFormat.pgs,
        ),
      ]),
      failureCode(YlFailureCodes.subtitleTooLarge),
    );
    final before = player.state.timeline.position;
    await stateWhere(
      player,
      (s) =>
          s.status == YlPlaybackStatus.playing &&
          s.timeline.position > before + const Duration(milliseconds: 500),
    );
    expect(player.state.sessionId, session.id);
    expect(player.state.failure, isNull);
    expect(player.state.subtitles.tracks, isEmpty);
    await player.stop();
  });

  testWidgets(
    'unavailable ASS font renders fallback glyphs and video continues',
    (tester) async {
      final mediaServer = await RangeMediaServer.start(asset: asset);
      addTearDown(mediaServer.close);
      await verifyMissingAssFont(tester, media(mediaServer.mediaUri));
    },
  );
}

const _androidApi = int.fromEnvironment('YL_ANDROID_API');
const _legacyAndroid = _androidApi >= 24 && _androidApi < 29;

Future<void> verifyLegacyAvcFile(WidgetTester tester) async {
  final directory = await Directory.systemTemp.createTemp('yl_small_avc_');
  addTearDown(() => directory.delete(recursive: true));
  final data = await rootBundle.load(
    'assets/test_media/long_60fps_h264_aac.mkv',
  );
  final file = await File('${directory.path}/local.mkv').writeAsBytes(
    data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
  );
  final source = YlFileSource(file.path);
  final player = await appleController(tester);
  final session = await player.load(
    source,
    options: const YlLoadOptions(
      decoderPolicyOverride: YlDecoderPolicy.hardwarePreferred,
    ),
  );
  await readyAndPlay(player, session);
  await _verifyStrictRejection(player, source, file.path);
  await session.seekTo(const Duration(seconds: 8));
  final state = await stateWhere(
    player,
    (s) =>
        s.sessionId == session.id &&
        s.status == YlPlaybackStatus.playing &&
        s.timeline.position > const Duration(milliseconds: 8500),
  );
  expect(state.failure, isNull);
  expect(state.decoderMode, YlDecoderMode.unknown);
  expect(state.videoGeometry?.encodedSize.width, 160);
  expect(state.videoGeometry?.encodedSize.height, 90);
  debugPrint(
    'YL_AVC_FILE decoder=${state.decoderIdentity} '
    'mode=${state.decoderMode.name} afterSeekMs=${state.timeline.position.inMilliseconds}',
  );
  await player.stop();
}

Future<void> _verifyStrictRejection(
  YlPlayerController player,
  YlMediaSource source,
  String locator,
) async {
  final current = player.state.sessionId;
  expect(player.state.decoderMode, YlDecoderMode.unknown);
  try {
    await player.load(
      source,
      options: const YlLoadOptions(
        decoderPolicyOverride: YlDecoderPolicy.hardwareRequired,
      ),
    );
    fail('Strict playback accepted a decoder without hardware evidence');
  } on YlPlayerException catch (error) {
    final failure = error.failure;
    expect(failure.category, YlFailureCategory.decoder);
    expect(failure.code, YlFailureCodes.decoderUnavailable);
    expect(failure.scope, YlFailureScope.command);
    expect(failure.retryable, isFalse);
    expect(failure.diagnosticId, isNotEmpty);
    expect(failure.message, isNot(contains(locator)));
    expect(failure.diagnosticId, isNot(contains(locator)));
  }
  expect(player.state.sessionId, current);
}

Future<void> verifyReorderedBufferRejection(
  WidgetTester tester,
  String reordered,
) async {
  final active = await RangeMediaServer.start(asset: reordered);
  addTearDown(active.close);
  final candidate = await RangeMediaServer.start(asset: reordered);
  addTearDown(candidate.close);
  final player = await appleController(tester);
  final session = await player.load(media(active.mediaUri));
  await readyAndPlay(player, session);
  final source = media(candidate.mediaUri);
  const bounded = YlLoadOptions(bufferStrategy: strictBuffer);
  final assessment = await player.assess(source, options: bounded);
  expect(assessment.outcome, YlSourceAssessmentOutcome.incompatible);
  expect(assessment.rejection?.code, YlFailureCodes.policyUnsupported);
  await expectLater(
    player.load(source, options: bounded),
    failureCode(YlFailureCodes.policyUnsupported),
  );
  expect(candidate.requests, isEmpty);
  expect(player.state.sessionId, session.id);
  // A working vendor decoder on API 24–28 has no positive hardware
  // classification. Retrying this exact source under strict policy must fail.
  if (_legacyAndroid) {
    await _verifyStrictRejection(
      player,
      media(active.mediaUri),
      active.mediaUri.toString(),
    );
  }
  final observer = AndroidFrameObservation();
  await observer.installActive(session.id.value);
  addTearDown(observer.remove);
  final before = await observer.playbackOutput();
  await session.seekTo(const Duration(seconds: 8));
  final state = await stateWhere(
    player,
    (s) =>
        s.sessionId == session.id &&
        s.status == YlPlaybackStatus.playing &&
        s.timeline.position > const Duration(milliseconds: 8500),
  );
  final after = await observer.playbackOutput();
  final rendered = (after['rendered'] as int) - (before['rendered'] as int);
  expect(rendered, greaterThan(0));
  final size = state.videoGeometry!.encodedSize;
  if (reordered == 'assets/test_media/long_60fps_h264_aac.mkv') {
    expect(size.width, 160);
    expect(size.height, 90);
  }
  expect(state.engine, YlPlaybackEngine.media3);
  expect(state.failure, isNull);
  expect(state.metrics.managedBufferedBytes, isNull);
  expect(
    state.metrics.managedBufferedDuration?.inMilliseconds,
    greaterThanOrEqualTo(0),
  );
  debugPrint(
    'YL_REORDER asset=$reordered candidateRequests=${candidate.requests.length} '
    'afterSeekMs=${state.timeline.position.inMilliseconds} '
    'size=${size.width}x${size.height} rendered=$rendered '
    'decoder=${state.decoderIdentity} mode=${state.decoderMode.name}',
  );
  await player.stop();
}

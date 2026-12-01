import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:yl_player/yl_player.dart';

import 'support/apple_strict_support.dart';
import 'support/range_media_server.dart';

/// Owned bitstreams distinguish hardware unavailability from invalid codec
/// configuration and exercise the original hardware session after rejection.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('unavailable AV1 hardware produces the public nonretryable error', (
    tester,
  ) async {
    final directory = await Directory.systemTemp.createTemp(
      'yl_decoder_error_',
    );
    final bytes = await rootBundle.load(
      'assets/test_media/format_matrix/av1-hardware-control.mkv',
    );
    final file = File('${directory.path}/av1.mkv');
    await file.writeAsBytes(
      bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes),
    );
    final player = await YlPlayerController.create(
      options: const YlPlayerOptions(
        decoderPolicy: YlDecoderPolicy.hardwareRequired,
        audioPolicy: YlAudioPolicy.appManaged,
      ),
    );
    try {
      await tester.pumpWidget(
        MaterialApp(home: YlPlayerView(controller: player)),
      );
      YlPlayerException? observed;
      try {
        final session = await player
            .load(YlFileSource(file.path))
            .timeout(const Duration(seconds: 15));
        await session.ready.timeout(const Duration(seconds: 10));
        await session.play();
        await session.firstFrame.timeout(const Duration(seconds: 10));
      } on YlPlayerException catch (error) {
        observed = error;
      }
      // A machine with working AV1 hardware is a positive hardware control,
      // explicitly not evidence that the unavailable-error branch was tested.
      if (observed == null) {
        expect(player.state.decoderMode, YlDecoderMode.hardware);
        debugPrint(
          'YL_DECODER_ERROR_ROW=hardware-available-negative-control-unexercised',
        );
      } else {
        expect(observed.failure.code, YlFailureCodes.decoderUnavailable);
        expect(observed.failure.retryable, isFalse);
        debugPrint('YL_DECODER_ERROR_ROW=actual-unavailable-nonretryable');
      }
    } finally {
      await player.dispose().timeout(const Duration(seconds: 5));
      await tester.pumpWidget(const SizedBox.shrink());
      await directory.delete(recursive: true);
    }
  });

  for (final entry in {
    'AVC_HIGH444': 'avc-high444-10bit.mkv',
    'AV1_PROFESSIONAL': 'av1-professional-12bit.mkv',
  }.entries) {
    testWidgets(
      'strict ${entry.key} replacement renders in hardware or preserves the original session',
      (tester) async {
        final active = await RangeMediaServer.start(
          asset: 'assets/test_media/long_60fps_h264_aac.mkv',
        );
        addTearDown(active.close);
        final candidate = await RangeMediaServer.start(
          asset: 'assets/test_media/format_matrix/${entry.value}',
        );
        addTearDown(candidate.close);
        final player = await appleController(tester);
        const strict = YlLoadOptions(
          decoderPolicyOverride: YlDecoderPolicy.hardwareRequired,
        );
        YlNetworkSource source(RangeMediaServer server) =>
            YlNetworkSource(server.mediaUri, format: YlMediaFormat.matroska);
        final old = await player.load(source(active), options: strict);
        await readyAndPlay(player, old);
        expect(player.state.decoderMode, YlDecoderMode.hardware);
        YlPlaybackSession? accepted;
        try {
          accepted = await player
              .load(source(candidate), options: strict)
              .timeout(const Duration(seconds: 15));
        } on YlPlayerException catch (error) {
          final failure = error.failure;
          expect(failure.code, YlFailureCodes.decoderUnavailable);
          expect(failure.category, YlFailureCategory.decoder);
          expect(failure.scope, YlFailureScope.command);
          expect(failure.retryable, isFalse);
          expect(failure.diagnosticId, isNotEmpty);
          expect(failure.message, contains('required decoder'));
          expect(
            failure.message,
            isNot(contains(candidate.mediaUri.toString())),
          );
        }
        expect(candidate.requests, isNotEmpty);
        if (accepted != null) {
          await readyAndPlay(player, accepted);
          expect(player.state.decoderMode, YlDecoderMode.hardware);
          debugPrint('YL_${entry.key}=hardware-first-frame');
        } else {
          expect(player.state.sessionId, old.id);
          await old.seekTo(const Duration(seconds: 8));
          final advanced = await stateWhere(
            player,
            (s) =>
                s.sessionId == old.id &&
                s.status == YlPlaybackStatus.playing &&
                s.timeline.position > const Duration(milliseconds: 8500),
          );
          expect(advanced.decoderMode, YlDecoderMode.hardware);
          expect(advanced.failure, isNull);
          debugPrint('YL_${entry.key}=decoder.unavailable-retained-avc');
        }
        await player.stop();
      },
    );
  }

  if (Platform.isIOS || Platform.isMacOS) {
    testWidgets('conflicting AV1 profile stays a configuration error', (
      tester,
    ) async {
      final asset = await rootBundle.load(
        'assets/test_media/format_matrix/av1-professional-12bit.mkv',
      );
      final bytes = Uint8List.fromList(
        asset.buffer.asUint8List(asset.offsetInBytes, asset.lengthInBytes),
      );
      // Match the CodecPrivate element and av1C header, leaving its sequence OBU intact.
      final offsets = [
        for (var i = 3; i + 3 < bytes.length; i++)
          if (bytes[i - 3] == 0x63 &&
              bytes[i - 2] == 0xa2 &&
              bytes[i] == 0x81 &&
              bytes[i + 1] == 0x40 &&
              bytes[i + 2] == 0x6c &&
              bytes[i + 3] == 0)
            i,
      ];
      final offset = offsets.single;
      bytes[offset + 1] =
          0; // Declare Main, while the sequence still signals Professional.
      final dir = await Directory.systemTemp.createTemp('yl_conflicting_av1_');
      addTearDown(() => dir.delete(recursive: true));
      final file = await File('${dir.path}/conflict.mkv').writeAsBytes(bytes);
      final player = await appleController(tester);
      await expectLater(
        player.load(
          YlFileSource(file.path),
          options: const YlLoadOptions(
            decoderPolicyOverride: YlDecoderPolicy.hardwareRequired,
          ),
        ),
        failureCode('decoder.video_configuration_invalid'),
      );
    });
  }
}

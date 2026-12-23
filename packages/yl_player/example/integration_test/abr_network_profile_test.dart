import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:yl_player/yl_player.dart';
import 'support/abr_network_series.dart';
import 'support/abr_network_preflight.dart';
import 'support/first_frame_probe.dart';
import 'support/resource_series.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    // Keep the event trace separate from the periodic samples.
    'capture one owned DASH network policy run',
    (tester) async {
      final config = parseAbrConfig({
        'runId': const String.fromEnvironment('YL_ABR_RUN'),
        'mode': const String.fromEnvironment('YL_ABR_MODE'),
        'url': const String.fromEnvironment('YL_ABR_URL'),
        'profileId': const String.fromEnvironment('YL_ABR_PROFILE'),
        'profileHash': const String.fromEnvironment('YL_ABR_PROFILE_SHA256'),
        'mediaHash': const String.fromEnvironment('YL_ABR_MEDIA_SHA256'),
      });
      const readTimeoutMs = int.fromEnvironment(
        'YL_ABR_MANAGED_READ_TIMEOUT_MS',
      );
      const expectSustainedStall = bool.fromEnvironment(
        'YL_ABR_EXPECT_SUSTAINED_STALL',
      );
      const shortBuffer = bool.fromEnvironment('YL_ABR_LOW_LATENCY_BUFFER');
      const fastPlayback = bool.fromEnvironment('YL_ABR_FAST_PLAYBACK');
      const bufferStrategy = shortBuffer
          ? YlBufferStrategy.lowLatency()
          : YlBufferStrategy.automatic();
      final networkPolicy = readTimeoutMs == 0
          ? const YlNetworkPolicy.platformDefault()
          : YlNetworkPolicy.managed(
              readTimeout: Duration(milliseconds: readTimeoutMs),
            );
      final clock = Stopwatch();
      // An opt-in diagnostic programme; the frozen baseline remains 40 seconds.
      const programmeSeconds = int.fromEnvironment(
        'YL_ABR_PROGRAMME_SECONDS',
        defaultValue: 40,
      );
      if (programmeSeconds != 40 && programmeSeconds != 120) {
        throw const FormatException('Unsupported ABR programme duration');
      }
      final probe = FirstFrameProbe(nowUs: () => clock.elapsedMicroseconds);
      YlPlayerController? player;
      AbrNetworkSeries? series;
      StreamSubscription<YlPlayerEvent>? subscription;
      StreamSubscription<YlPlayerState>? transitions;
      var outcome = 'failed';
      var stage = 'preflight';
      String? failureCode;
      int? policyAckUs;
      Map<String, int>? clockAlignment;
      var cleaned = false;
      var cleanupStage = 'subscription';
      try {
        // HEAD does not arm the server. Fail before player creation on identity
        // mismatch or a server already used by another attempt.
        await preflightAbr(config);
        stage = 'create';
        player = await createResourceOwner<YlPlayerController>(
          YlPlayerController.create(),
          timeout: const Duration(seconds: 20),
          release: (p) => p.dispose(),
        );
        await tester.pumpWidget(
          MaterialApp(home: YlPlayerView(controller: player)),
        );
        subscription = player.events.listen((event) {
          if (event is YlFirstFrameEvent) probe.observe(event.sessionId.value);
        });
        clock.start();
        probe.start();
        stage = 'load';
        final session = await player
            .load(
              YlNetworkSource(
                Uri.parse(config['url']!),
                format: YlMediaFormat.dash,
                networkPolicy: networkPolicy,
              ),
              options: YlLoadOptions(
                bufferStrategy: bufferStrategy,
                videoConstraints: config['mode'] == 'caps'
                    ? const YlVideoConstraints(
                        maxWidth: 320,
                        maxHeight: 180,
                        maxBitrate: 350000,
                      )
                    : const YlVideoConstraints(),
              ),
            )
            .timeout(const Duration(seconds: 20));
        probe.bind(session.id.value);
        final capture = AbrNetworkSeries(session.id);
        series = capture;
        transitions = player.states.listen(
          (state) => capture.observe(state, clock.elapsedMicroseconds),
        );
        capture.observe(player.state, clock.elapsedMicroseconds);
        series.add(player.state, clock.elapsedMicroseconds);
        await session.ready.timeout(const Duration(seconds: 20));
        stage = 'policy';
        if (config['mode'] == 'fixed') {
          final tracks = player.state.videoTracks
              .where(
                (t) => t.width == 640 && t.height == 360 && t.bitrate == 700000,
              )
              .toList();
          if (tracks.length != 1) {
            throw StateError('Owned high track unavailable');
          }
          await session
              .selectVideoTrack(tracks.single.id)
              .timeout(const Duration(seconds: 10));
        }
        policyAckUs = clock.elapsedMicroseconds;
        stage = 'play';
        if (fastPlayback) {
          await session.setPlaybackSpeed(1.25);
        }
        await session.play().timeout(const Duration(seconds: 10));
        await session.firstFrame.timeout(const Duration(seconds: 20));
        clockAlignment = await alignAbrClock(
          config,
          nowUs: () => clock.elapsedMicroseconds,
        );
        stage = 'observe';
        while (clock.elapsed < const Duration(seconds: 180)) {
          series.add(player.state, clock.elapsedMicroseconds);
          if (player.state.failure case final failure?) {
            failureCode = failure.code;
            throw StateError('Playback failed');
          }
          if (player.state.status == YlPlaybackStatus.completed) {
            if (player.state.timeline.position <
                const Duration(milliseconds: programmeSeconds * 1000 - 500)) {
              throw StateError('Owned programme ended early');
            }
            outcome = 'completed';
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 250));
        }
        if (outcome != 'completed') outcome = 'timeout';
      } on YlPlayerException catch (error) {
        failureCode = error.failure.code;
        outcome = 'failed';
      } on TimeoutException {
        outcome = 'timeout';
      } catch (_) {
        outcome = 'failed'; // Never print native/URL/track exception contents.
      } finally {
        probe.close();
        try {
          await transitions?.cancel();
          await subscription?.cancel();
          if (player != null) {
            cleanupStage = 'dispose';
            await player.dispose().timeout(const Duration(seconds: 5));
          }
          cleanupStage = 'unmount';
          await tester.pumpWidget(const SizedBox.shrink());
          // A timed-out create may still own a late native value whose cleanup
          // is handled by createResourceOwner, but not yet verified here.
          cleaned = player != null || stage == 'preflight';
        } catch (error) {
          debugPrint(
            'YL_ABR_CLEANUP_FAILURE=${jsonEncode({'stage': cleanupStage, 'kind': error is TimeoutException ? 'timeout' : error.runtimeType.toString()})}',
          );
          cleaned = false;
        }
        for (final sample in series?.samples ?? <Map<String, Object?>>[]) {
          debugPrint(
            'YL_ABR_SAMPLE=${jsonEncode({'runId': config['runId'], ...sample})}',
            wrapWidth: 100000,
          );
        }
        debugPrint(
          'YL_ABR_RESULT=${jsonEncode({
            'schemaVersion': 1,
            for (final key in ['runId', 'mode', 'profileId', 'profileHash', 'mediaHash']) key: config[key],
            'platform': Platform.operatingSystem,
            'buildMode': kReleaseMode ? 'release' : (kProfileMode ? 'profile' : 'debug'),
            'outcome': outcome,
            'networkPolicy': networkPolicy.kind.name,
            'bufferStrategy': bufferStrategy.kind.name,
            'transitionTimes': series?.transitionTimes,
            'managedReadTimeoutMs': networkPolicy.readTimeout?.inMilliseconds,
            'failureCode': failureCode,
            'stage': stage,
            'cleaned': cleaned,
            'sampleCount': series?.samples.length ?? 0,
            'policyAckUs': policyAckUs,
            'firstFrameUs': clock.isRunning ? probe.fields('observation')['firstFrameUs'] : null,
            'endToEndLatencyUs': null,
            'physicalOutputVerified': false,
            'baselineComparable': false,
            'sampleIntervalMs': 250,
            'programmeDurationSeconds': programmeSeconds,
            'clockRelation': clockAlignment == null ? 'load-vs-first-get-unsynchronized' : 'profile-head-bracket',
            'clockAlignment': clockAlignment,
          })}',
          wrapWidth: 100000,
        );
        // Preserve every sample and the result before the test process exits.
        await debugPrintDone.timeout(const Duration(seconds: 30));
      }
      if (expectSustainedStall) {
        expect(stage, 'observe');
        expect(outcome, 'failed');
        expect(failureCode, isIn(['network.read_timeout', 'network.failed']));
        final samples = series!.samples;
        expect(samples.any((s) => s['status'] == 'playing'), isTrue);
        expect(
          series.rebufferedBeforeFailure,
          isTrue,
          reason: 'Expected playing → buffering → failed on this session',
        );
        expect(samples.last['failed'], isTrue);
      } else {
        expect(outcome, 'completed', reason: 'See YL_ABR_RESULT');
        if (Platform.isAndroid &&
            shortBuffer &&
            programmeSeconds == 40 &&
            config['mode'] == 'auto' &&
            config['profileId'] == 'weak-repeat-disconnect-v1' &&
            (readTimeoutMs == 0 || (fastPlayback && readTimeoutMs == 15000))) {
          final samples = series!.samples;
          final visible = samples.where((s) => s['width'] != null);
          expect(
            visible.map((s) => s['width']),
            containsAllInOrder([640, 320, 640]),
          );
          for (final sample in visible) {
            expect(sample['automatic'], isTrue);
            expect(sample['selectedWidth'], sample['width']);
          }
          expect(samples.last['rebufferCount'], 0);
          expect(samples.last['rebufferUs'], 0);
        }
        if (config['profileId'] == 'short-buffer-recovery-v1') {
          final alignment = clockAlignment!;
          final offset =
              alignment['serverUs']! -
              (alignment['beforeUs']! + alignment['afterUs']!) ~/ 2;
          final samples = series!.samples;
          expect(
            samples
                .where((s) => s['status'] == 'playing')
                .every((s) => s['automatic'] == true),
            isTrue,
          );
          bool observed(int start, int end, String status, [int? width]) {
            final matches = samples.where((s) {
              final time = (s['elapsedUs'] as int) + offset;
              return time >= start * 1000000 &&
                  time < end * 1000000 &&
                  s['status'] == status &&
                  (width == null || s['width'] == width);
            });
            if (Platform.isAndroid && width != null) {
              // Both variants are eligible. Only the rendered one is current.
              expect(
                matches.map((s) => s['selectedWidth']),
                everyElement(width),
                reason: 'rendered and selected DASH rendition at $start s',
              );
            }
            return matches.isNotEmpty;
          }

          expect(
            observed(0, 8, 'playing', 640),
            isTrue,
            reason: 'initial high rendition',
          );
          expect(observed(8, 36, 'playing', 320), isTrue, reason: 'downshift');
          expect(observed(36, 55, 'playing', 640), isTrue, reason: 'upshift');
          for (final start in [55, 78]) {
            expect(
              observed(start, start + 9, 'buffering'),
              isTrue,
              reason: 'buffer exhausted after $start s',
            );
            expect(
              observed(start + 9, start + 20, 'playing'),
              isTrue,
              reason: 'recovered after $start s outage',
            );
          }
          expect(observed(101, 150, 'playing'), isTrue, reason: 'reconnected');
        }
      }
      expect(cleaned, isTrue, reason: 'Capture cleanup must finish');
    },
    timeout: const Timeout(Duration(minutes: 4)),
  );
}

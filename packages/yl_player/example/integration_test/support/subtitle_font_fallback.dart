import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yl_player/yl_player.dart';
import 'package:yl_player/src/subtitles/ass_overlay.dart';

import '../../../test/support/ass_fixture.dart';
import 'apple_strict_support.dart';

Future<void> verifyMissingAssFont(
  WidgetTester tester,
  YlMediaSource source,
) async {
  final dir = await Directory.systemTemp.createTemp('owned-ass-');
  addTearDown(() => dir.delete(recursive: true));
  final file = await File('${dir.path}/missing-font.ass').writeAsString(
    assFixture(
      text: 'Fallback',
    ).replaceFirst('Default,Ahem,', 'Default,OwnedAbsentTypeface4091,'),
  );
  final player = await YlPlayerController.create(enableTextSubtitles: true);
  addTearDown(player.dispose);
  await tester.pumpWidget(
    Directionality(
      textDirection: TextDirection.ltr,
      child: YlPlayerView(controller: player),
    ),
  );
  final session = await player.load(source);
  await readyAndPlay(player, session);
  await session.pause();
  await session.replaceExternalSubtitles([
    YlExternalSubtitle(
      id: 'missing-font',
      format: YlSubtitleFormat.ass,
      source: YlFileSource(file.path),
    ),
  ]);
  await session.selectSubtitleTrack('missing-font');
  await session.seekTo(const Duration(milliseconds: 1500));
  final overlay = find.byType(AssSubtitleOverlay);
  final deadline = Stopwatch()..start();
  while (overlay.evaluate().isEmpty &&
      deadline.elapsed < const Duration(seconds: 5)) {
    await tester.pump(const Duration(milliseconds: 100));
  }
  expect(overlay, findsOneWidget);
  final paint = tester.widget<CustomPaint>(
    find.descendant(of: overlay, matching: find.byType(CustomPaint)),
  );
  final recorder = ui.PictureRecorder();
  paint.painter!.paint(ui.Canvas(recorder), const Size(300, 200));
  final picture = recorder.endRecording();
  final image = await picture.toImage(300, 200);
  try {
    final bytes = (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
    var red = 0;
    for (var i = 0; i < bytes.lengthInBytes; i += 4) {
      if (bytes.getUint8(i) > 127 &&
          bytes.getUint8(i + 1) < 64 &&
          bytes.getUint8(i + 2) < 64 &&
          bytes.getUint8(i + 3) > 127) {
        red++;
      }
    }
    expect(red, greaterThan(0));
    debugPrint('YL_FONT fallbackRedPixels=$red');
  } finally {
    image.dispose();
    picture.dispose();
  }
  await session.play();
  await stateWhere(
    player,
    (s) => s.timeline.position > const Duration(seconds: 2),
  );
  expect(player.state.sessionId, session.id);
  expect(player.state.failure, isNull);
  await player.stop();
}

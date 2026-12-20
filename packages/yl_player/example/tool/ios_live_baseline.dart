// Isolated iOS Release measurement entry. The paired host provides only
// loopback media via Flutter's USB port forwarder. No LAN permissions needed.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:yl_player/yl_player.dart';

import '../integration_test/support/live_mode_series.dart';

const _limit = Duration(seconds: 20);

void _require(bool value) {
  if (!value) throw StateError('Unexpected live measurement state');
}

// A host connection is reserved for each player connection. Send a one-byte
// start marker so unused reservations never arm the host's network trace.
class _Peer {
  _Peer(this.host, this.player);

  final ServerSocket host;
  final ServerSocket player;
  final sockets = <Socket>{};
  final waiting = <Socket>[];
  final requests = <Socket>[];
  final connected = Completer<void>();
  bool closed = false;
  int pairs = 0;

  static Future<_Peer> start() async {
    final host = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    try {
      final local = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final peer = _Peer(host, local);
      host.listen((socket) => peer.accept(socket, peer.waiting));
      local.listen((socket) => peer.accept(socket, peer.requests));
      stdout.writeln('YL_USB_PORT=${host.port}');
      await stdout.flush();
      return peer;
    } catch (_) {
      await host.close();
      rethrow;
    }
  }

  void accept(Socket socket, List<Socket> queue) {
    if (closed || sockets.length >= 32) {
      socket.destroy();
      return;
    }
    sockets.add(socket);
    socket.setOption(SocketOption.tcpNoDelay, true);
    queue.add(socket);
    if (waiting.isNotEmpty && !connected.isCompleted) connected.complete();
    if (waiting.isNotEmpty && requests.isNotEmpty) {
      pairs++;
      final remote = waiting.removeAt(0);
      final local = requests.removeAt(0);
      remote.add([1]);
      unawaited(forward(local, remote));
      unawaited(forward(remote, local));
    }
  }

  Future<void> forward(Socket from, Socket to) async {
    try {
      await to.addStream(from);
    } on SocketException {
      // A reader can retire an outstanding request, including on stop.
    } finally {
      for (final socket in [from, to]) {
        if (sockets.remove(socket)) socket.destroy();
      }
    }
  }

  Future<void> close() async {
    closed = true;
    await Future.wait([player.close(), host.close()]);
    for (final socket in sockets.toList()) {
      socket.destroy();
    }
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  try {
    final file = File(
      '${Directory.systemTemp.parent.path}/Documents/trial.json',
    );
    _require(await file.length() <= 4096);
    final job = (jsonDecode(await file.readAsString()) as Map)
        .cast<String, String>();
    await file.delete();
    final peer = await _Peer.start();
    try {
      final path = switch (job['protocol']) {
        'hls' => 'http://127.0.0.1:${peer.player.port}/live.m3u8',
        'flv' => 'http://127.0.0.1:${peer.player.port}/live.flv',
        'rtmp' => 'rtmp://127.0.0.1:${peer.player.port}/live/owned',
        _ => throw const FormatException(),
      };
      final config = parseLiveModeConfig({
        ...job,
        'url': path,
        'owned': 'true',
      });
      await peer.connected.future.timeout(_limit);
      await _measure(config);
    } finally {
      await peer.close();
    }
    stdout.writeln('YL_USB_DONE=${peer.pairs}');
    await stdout.flush();
    exit(0);
  } on Object catch (e) {
    stdout.writeln('YL_USB_FAILED=${e.runtimeType}');
    await stdout.flush();
    exit(1);
  }
}

Future<void> _measure(Map<String, String> config) async {
  final mode = YlLivePlaybackMode.values.byName(config['baselineMode']!);
  final cycle = config['profileId'] == 'short-buffer-recovery-v1';
  const switchSeconds = [20, 57, 82];
  final commits = <Map<String, Object>>[];
  var expectedMode = mode;
  final player = await YlPlayerController.create(
    options: const YlPlayerOptions(audioPolicy: YlAudioPolicy.appManaged),
  ).timeout(_limit);
  final timer = Stopwatch();
  var stage = 'create', outcome = 'failed', cleaned = false;
  LiveModeSeries? series;
  String? id;
  int? firstFrameUs;
  try {
    await player.setVolume(0);
    runApp(
      Directionality(
        textDirection: TextDirection.ltr,
        child: YlPlayerView(controller: player),
      ),
    );
    await WidgetsBinding.instance.endOfFrame.timeout(_limit);
    stage = 'load';
    timer.start();
    final session = await player
        .load(
          YlNetworkSource(
            Uri.parse(config['url']!),
            intent: YlStreamIntent.live,
            format: config['protocol'] == 'hls'
                ? YlMediaFormat.hls
                : YlMediaFormat.flv,
          ),
          options: YlLoadOptions(
            bufferStrategy: mode == YlLivePlaybackMode.lowLatency
                ? const YlBufferStrategy.lowLatency()
                : const YlBufferStrategy.smoothPlayback(),
          ),
        )
        .timeout(_limit);
    id = session.id.value;
    await session.ready.timeout(_limit);
    _require(player.state.livePlayback?.mode == mode);
    series = LiveModeSeries(session.id);
    stage = 'firstFrame';
    await session.play().timeout(_limit);
    await session.firstFrame.timeout(_limit);
    firstFrameUs = timer.elapsedMicroseconds;
    stage = cycle ? 'recovery' : 'baseline';
    final durationUs = cycle ? 135000000 : 36000000;
    var nextPoint = 0;
    while (timer.elapsedMicroseconds - firstFrameUs < durationUs) {
      if (cycle &&
          commits.length < switchSeconds.length &&
          timer.elapsed.inSeconds >= switchSeconds[commits.length]) {
        final before = player.state.revision;
        final started = timer.elapsedMicroseconds;
        expectedMode = expectedMode == YlLivePlaybackMode.smoothPlayback
            ? YlLivePlaybackMode.lowLatency
            : YlLivePlaybackMode.smoothPlayback;
        await session.setLivePlaybackMode(expectedMode).timeout(_limit);
        _require(player.state.revision > before);
        commits.add({
          'mode': expectedMode.name,
          'startedUs': started,
          'elapsedUs': timer.elapsedMicroseconds,
          'revision': player.state.revision,
        });
      }
      final state = player.state;
      _require(
        state.sessionId == session.id &&
            state.failure == null &&
            state.livePlayback?.mode == expectedMode,
      );
      series.add(state, timer.elapsedMicroseconds, stage: stage);
      if (cycle && timer.elapsed.inSeconds >= nextPoint) {
        nextPoint = timer.elapsed.inSeconds + 1;
        stdout.writeln(
          'YL_LIVE_POINT=${jsonEncode({'elapsedUs': timer.elapsedMicroseconds, 'revision': state.revision, 'positionUs': state.timeline.position.inMicroseconds, 'bufferedPositionUs': state.timeline.bufferedPosition.inMicroseconds, 'framePresented': player.isCurrentFramePresented, 'status': state.status.name, 'mode': expectedMode.name, 'reconnects': state.metrics.reconnectCount, 'liveOffsetUs': state.timeline.liveOffset?.inMicroseconds})}',
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    _require(!cycle || commits.length == switchSeconds.length);
    final rows = series.samples;
    int position(Map<String, Object?> s) =>
        (s['mediaClockUs'] ?? s['positionUs']) as int;
    _require(rows.length >= 20 && position(rows.last) > position(rows.first));
    _require(
      rows.last['status'] == 'playing' &&
          player.isCurrentFramePresented &&
          position(rows.last) > position(rows[rows.length - 9]),
    );
    stage = 'stop';
    await player.stop().timeout(_limit);
    if (player.state.status != YlPlaybackStatus.idle) {
      await player.states
          .firstWhere((s) => s.status == YlPlaybackStatus.idle)
          .timeout(_limit);
    }
    _require(player.state.sessionId == null);
    outcome = 'completed';
  } on TimeoutException {
    outcome = 'timeout';
  } finally {
    try {
      await player.dispose().timeout(_limit);
      cleaned = true;
    } finally {
      final samples = series?.samples ?? [];
      for (final row in samples) {
        stdout.writeln(
          'YL_LIVE_SAMPLE=${jsonEncode({'runId': config['runId'], ...row})}',
        );
      }
      final result = <String, Object?>{
        'schemaVersion': 2,
        'scenario': cycle ? 'recovery' : 'baseline',
        'baselineMode': mode.name,
        'sessionId': id,
        'sampleCount': samples.length,
        'runId': config['runId'],
        'protocol': config['protocol'],
        'profileId': config['profileId'],
        'profileHash': config['profileHash'],
        'declaredMediaHash': config['mediaHash'],
        'platform': Platform.operatingSystem,
        'buildMode': const bool.fromEnvironment('dart.vm.product')
            ? 'release'
            : 'other',
        'outcome': outcome,
        'stage': stage,
        'firstFrameUs': firstFrameUs,
        'cleaned': cleaned,
        'commits': commits,
        'rapidSwitchVerified': false,
        'staleStopVerified': false,
        'endToEndLatencyUs': null,
        'evidence': 'public-state-only',
      };
      stdout.writeln('YL_LIVE_RESULT=${jsonEncode(result)}');
      await stdout.flush();
    }
  }
  _require(cleaned && outcome == 'completed');
}

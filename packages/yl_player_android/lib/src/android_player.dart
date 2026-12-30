import 'dart:async';
import 'live_mode_barrier.dart';

import 'package:flutter/foundation.dart';
import 'package:yl_player_platform_interface/yl_player_platform_interface.dart';

import 'android_callbacks.dart';
import 'android_codec.dart';
import 'android_drm.dart';
import 'android_transport.dart';
import 'pigeon/yl_player_android.g.dart';

/// Owns one native identity, its callback reducer and in-flight operations.
final class AndroidPlayer
    implements
        YlPlatformPlayer,
        YlNetworkTrafficPlatformPlayer,
        YlLivePlaybackPlatformPlayer,
        YlVideoTrackSelectionPlatformPlayer,
        YlPlatformDrmSourceAdmission,
        YlPlatformDrmLicenseTransport,
        YlPlatformProtectedVideoSurfaceProvider,
        YlSubtitleReplacementPlatformPlayer,
        YlProtectedSubtitleTimingPlatformPlayer,
        YlPlatformNativeVideoSurfaceProvider {
  AndroidPlayer._(
    this._transport,
    this._suffix,
    this._setupCallbacks,
    this.implementation,
    this.capabilities,
    int texture,
    YlPlayerState initial,
    int sequence,
  ) : _texture = ValueNotifier(texture) {
    _callbacks = AndroidCallbacks(
      initialState: initial,
      initialSequence: sequence,
      onFullState: _receiveState,
      onLiveState: (snapshot) {
        final live = snapshot.livePlayback;
        if (live != null && snapshot.sessionId != null) {
          _liveModes.snapshot(
            snapshot.sessionId!,
            live.committedRequestId,
            snapshot.revision,
            YlLivePlaybackMode.values.byName(live.mode.name),
          );
        }
      },
      onDelta: _receiveDelta,
      onNetworkBytes: _receiveNetworkBytes,
      onAcceptedState: _states.add,
      onEvent: _receiveEvent,
      onInvalid: () =>
          _terminate(AndroidCodec.problem(YlFailureCodes.protocolMismatch)),
    );
  }

  static const _transportDeadline = Duration(seconds: 5);

  static Future<AndroidPlayer> create(
    YlPlayerOptions options, {
    required AndroidFactoryTransport factory,
    required AndroidTransportFactory transportForSuffix,
    required AndroidCallbackSetup setupCallbacks,
    AndroidDrmChannel Function(String, AndroidDrmSupportMessage)? drmFactory,
  }) async {
    final encoded = AndroidCodec.playerOptions(options);
    final AndroidCreateReply reply;
    try {
      reply = await factory.create(
        AndroidCreateRequest(
          schemaMajor: AndroidCodec.schemaMajor,
          options: encoded,
        ),
      );
    } catch (error) {
      throw AndroidCodec.exception(error);
    }
    // Take ownership before interpreting any reply field beyond its routing key.
    final transport = transportForSuffix(reply.channelSuffix);
    AndroidPlayer? player;
    try {
      if (reply.schemaMajor != AndroidCodec.schemaMajor ||
          reply.spiMajor != ylPlayerSpiMajor ||
          reply.channelSuffix.isEmpty) {
        throw AndroidCodec.problem(YlFailureCodes.protocolMismatch);
      }
      AndroidCodec.integer(reply.textureId);
      final initial = AndroidCodec.state(reply.initialState);
      final capabilities = AndroidCodec.capabilities(reply.capabilities);
      player = AndroidPlayer._(
        transport,
        reply.channelSuffix,
        setupCallbacks,
        YlPlatformImplementationInfo(
          name: reply.implementationName,
          version: reply.implementationVersion,
          spiMajor: reply.spiMajor,
        ),
        capabilities,
        reply.textureId,
        initial,
        reply.initialState.sequence,
      );
      if (reply.drmSupport case final support?) {
        if (support.contractVersion != 1 ||
            support.playerId < 0 ||
            support.androidApi < 24) {
          throw AndroidCodec.problem(YlFailureCodes.protocolMismatch);
        }
        player._drm =
            drmFactory?.call(reply.channelSuffix, support) ??
            AndroidDrmChannel(reply.channelSuffix, support);
        player._drm!.onFrameReady = player._flushProtectedFrame;
        AndroidDrmFlutterApi.setUp(
          player._drm,
          messageChannelSuffix: reply.channelSuffix,
        );
      }
      final nativeView = reply.nativeVideoSurfaceViewType;
      if (nativeView != null) {
        if (nativeView != 'yl_player_android/native_video') {
          throw AndroidCodec.problem(YlFailureCodes.protocolMismatch);
        }
        player._nativeSurface = YlNativeVideoSurface(
          viewType: nativeView,
          platform: TargetPlatform.android,
        );
      }
      player._currentRequestId = reply.initialState.loadRequestId;
      setupCallbacks(reply.channelSuffix, player._callbacks);
      await player
          ._run(transport.attach)
          .timeout(
            _transportDeadline,
            onTimeout: () =>
                throw AndroidCodec.problem(YlFailureCodes.protocolMismatch),
          );
      player._checkAlive();
      return player;
    } catch (error) {
      final failure = error is ArgumentError
          ? AndroidCodec.problem(YlFailureCodes.protocolMismatch)
          : AndroidCodec.exception(error);
      if (player != null) {
        await player.dispose();
      } else {
        await _release(transport);
        try {
          setupCallbacks(reply.channelSuffix, null);
        } catch (_) {
          /* Preserve the original failure. */
        }
      }
      throw failure;
    }
  }

  YlNativeVideoSurface? _nativeSurface;
  bool _useNativeSurface = false;
  YlPlaybackSessionId? _adjustedSpeedSession;

  @override
  YlNativeVideoSurface? get nativeVideoSurface {
    if (_useNativeSurface &&
        state.sessionId != null &&
        state.videoGeometry != null) {
      if (state.decoderIdentity == 'c2.android.av1-dav1d.decoder') {
        return const YlNativeVideoSurface(
          viewType: 'yl_player_android/native_video',
          platform: TargetPlatform.android,
        );
      }
      if (state.engine == YlPlaybackEngine.media3 &&
          state.decoderIdentity == 'c2.exynos.hevc.decoder') {
        // The measured overlay path needed at least 63 ms under load.
        // Keep the allowance bounded and disable it at unqualified speeds.
        return _adjustedSpeedSession == state.sessionId
            ? const YlNativeVideoSurface(
                viewType: 'yl_player_android/native_video',
                platform: TargetPlatform.android,
              )
            : const YlNativeVideoSurface(
                viewType: 'yl_player_android/native_video',
                platform: TargetPlatform.android,
                subtitlePresentationLead: Duration(milliseconds: 60),
                // Arm the native sample early enough to wait for the target refresh.
                subtitleReplacementMargin: Duration(milliseconds: 20),
              );
      }
    }
    return state.engine == YlPlaybackEngine.managedFallback
        ? null
        : _nativeSurface;
  }

  AndroidDrmChannel? _drm;
  (YlPlayerEvent, int)? _protectedFrame;
  @override
  int get drmContractVersion => _drm == null ? 0 : 1;
  @override
  void setDrmLicenseExchange(YlDrmLicenseExchange exchange) {
    _drm?.exchange = exchange;
  }

  @override
  YlProtectedVideoSurface? get protectedVideoSurface => _drm?.surface;

  @override
  Duration get protectedSubtitlePresentationLead {
    final surface = protectedVideoSurface;
    if (surface == null ||
        !surface.supportsSubtitleOverlay ||
        surface.sessionId != state.sessionId?.value ||
        _adjustedSpeedSession == state.sessionId ||
        state.decoderIdentity != 'c2.exynos.hevc.decoder.secure') {
      return Duration.zero;
    }
    // The secure SurfaceView and Flutter overlay are composed separately.
    return const Duration(milliseconds: 60);
  }
  @override
  Future<void> attachProtectedView(
    YlProtectedVideoSurface surface,
    int viewId,
  ) async {
    await _drm?.attach(
      surface,
      viewId,
      onFailure: (error) => _terminate(AndroidCodec.exception(error)),
    );
  }

  @override
  Future<void> detachProtectedView(
    YlProtectedVideoSurface surface,
    int viewId,
  ) async {
    // Native view disposal is also an idempotent detach. Replacement may retire it first.
    try {
      await _drm?.detach(surface, viewId);
    } catch (_) {}
  }

  void _flushProtectedFrame() {
    final event = _protectedFrame;
    if (event != null && _drm?.frameReady(event.$1.sessionId.value) == true) {
      _protectedFrame = null;
      _receiveEvent(event.$1, event.$2);
    }
  }

  @override
  void validateDrmSource(YlMediaSource source) {
    if (source is YlNetworkSource && source.drm != null) {
      if (_drm == null) throw ylDrmException(YlFailureCodes.drmUnsupported);
      _drm!.validate(source);
    }
  }

  @override
  void hintSubtitleReplacement(
    YlPlaybackSessionId sessionId,
    Duration sample,
    Duration presentation,
  ) {
    final transport = _transport;
    if (_disposed ||
        _terminal != null ||
        state.sessionId != sessionId ||
        transport is! PigeonAndroidPlayerTransport) {
      return;
    }
    unawaited(
      transport
          .hintSubtitleReplacement(
            sessionId.value,
            (sample.inMicroseconds + 999) ~/ 1000,
            (presentation.inMicroseconds + 999) ~/ 1000,
          )
          .catchError((Object _) {}),
    );
  }

  @override
  void hintSubtitleTiming(
    YlPlaybackSessionId sessionId,
    Duration? nextBoundary, {
    required bool continuous,
  }) {
    final transport = _transport;
    if (_disposed ||
        _terminal != null ||
        state.sessionId != sessionId ||
        transport is! PigeonAndroidPlayerTransport) {
      return;
    }
    // Older native packages keep the 50 ms fallback. A timing hint never
    // participates in the command or playback failure path.
    unawaited(
      transport
          .hintSubtitleTiming(
            sessionId.value,
            nextBoundary == null
                ? null
                : (nextBoundary.inMicroseconds + 999) ~/ 1000,
            continuous,
          )
          .catchError((Object _) {}),
    );
  }

  final AndroidPlayerTransport _transport;
  final String _suffix;
  final AndroidCallbackSetup _setupCallbacks;
  @override
  final YlPlatformImplementationInfo implementation;
  @override
  final YlPlayerCapabilities capabilities;
  final ValueNotifier<int?> _texture;
  @override
  ValueListenable<int?> get textureId => _texture;
  late final AndroidCallbacks _callbacks;
  @override
  YlPlayerState get state => _callbacks.state;
  final _states = StreamController<YlPlayerState>.broadcast();
  final _events = StreamController<YlPlayerEvent>.broadcast();
  @override
  Stream<YlPlayerState> get states => _states.stream;
  @override
  Stream<YlPlayerEvent> get events => _events.stream;

  final _networkBytes = StreamController<int?>.broadcast();
  String? _trafficRequestId;
  int? _latestNetworkBytes;
  late final Stream<int?> _networkBytesStream = Stream<int?>.multi((sink) {
    sink.add(_latestNetworkBytes);
    final subscription = _networkBytes.stream.listen(
      sink.add,
      onError: sink.addError,
      onDone: sink.close,
    );
    sink.onCancel = subscription.cancel;
  }, isBroadcast: true);
  @override
  Stream<int?> get networkBytesReceived => _networkBytesStream;

  void _receiveNetworkBytes(String requestId, int? bytes) {
    if (_disposed || _terminal != null || requestId != _trafficRequestId) {
      return;
    }
    _latestNetworkBytes = bytes;
    _networkBytes.add(bytes);
  }

  void _resetTraffic([String? requestId]) {
    _trafficRequestId = requestId;
    _latestNetworkBytes = null;
    if (!_networkBytes.isClosed) _networkBytes.add(null);
  }

  final _liveModes = LiveModeBarrier();
  int _liveTransports = 0;

  final _commands = <void Function(YlPlayerException)>{};
  // Native assigns a fresh session per load. Only the current snapshot needs
  // a fence while waiting for idle after Stop or a cancelled publication.
  YlPlaybackSessionId? _stoppedSession;

  @visibleForTesting
  int get retainedSessionAuthorityCount =>
      (_currentRequestId == null ? 0 : 1) +
      (_stoppedSession == null ? 0 : 1) +
      (_pending?.states.length ?? 0) +
      (_pending?.reply == null ? 0 : 1);

  _PendingLoad? _pending;
  int _requestCounter = 0;
  String? _currentRequestId;
  YlPlayerException? _terminal;
  bool _disposed = false;
  Future<void>? _disposeFuture;

  YlPlayerException get _cancelled => AndroidCodec.problem(
    YlFailureCodes.loadCancelled,
    category: YlFailureCategory.cancelled,
    scope: YlFailureScope.command,
  );
  void _checkAlive() {
    if (_terminal case final terminal?) throw terminal;
    if (_disposed) {
      throw AndroidCodec.problem(
        YlFailureCodes.playerDisposed,
        category: YlFailureCategory.cancelled,
      );
    }
  }

  /// The error listener remains on the native Future after local cancellation.
  /// Removable registrations retain only currently outstanding Dart commands.
  Future<T> _run<T>(
    Future<T> Function() invoke, {
    _PendingLoad? owner,
    Future<void>? cancelled,
  }) {
    _checkAlive();
    final completion = Completer<T>();
    void cancel(YlPlayerException error) {
      _commands.remove(cancel);
      owner?.commands.remove(cancel);
      if (!completion.isCompleted) completion.completeError(error);
    }

    cancelled?.then<void>(
      (_) {},
      onError: (Object error) {
        cancel(AndroidCodec.exception(error));
      },
    );
    _commands.add(cancel);
    owner?.commands.add(cancel);
    Future<T>.sync(invoke).then(
      (value) {
        _commands.remove(cancel);
        owner?.commands.remove(cancel);
        if (!completion.isCompleted) completion.complete(value);
      },
      onError: (Object error, StackTrace stack) {
        _commands.remove(cancel);
        owner?.commands.remove(cancel);
        final failure = AndroidCodec.exception(error);
        if (!completion.isCompleted) {
          if (failure.failure.scope == YlFailureScope.player) {
            _terminate(failure);
          }
          if (!completion.isCompleted) completion.completeError(failure);
        }
      },
    );
    return completion.future;
  }

  void _settleCommands(YlPlayerException error) {
    final pending = _commands.toList();
    _commands.clear();
    for (final cancel in pending) {
      cancel(error);
    }
  }

  @override
  Future<YlSourceAssessment> assess(
    YlMediaSource source, {
    YlLoadOptions options = const YlLoadOptions(),
  }) async {
    _checkAlive();
    validateDrmSource(source);
    final request = AndroidAssessRequest(
      source: AndroidCodec.source(source, options: options),
      options: AndroidCodec.loadOptions(options),
    );
    return _assess(request);
  }

  Future<YlSourceAssessment> _assess(
    AndroidAssessRequest request, {
    _PendingLoad? owner,
  }) async {
    final reply = await _run(() => _transport.assess(request), owner: owner);
    try {
      return AndroidCodec.assessment(reply);
    } on ArgumentError {
      final error = AndroidCodec.problem(YlFailureCodes.protocolMismatch);
      _terminate(error);
      throw error;
    }
  }

  @override
  Future<YlPlatformLoadResult> load(
    YlMediaSource source, {
    YlLoadOptions options = const YlLoadOptions(),
  }) {
    try {
      _checkAlive();
      validateDrmSource(source);
      final request = AndroidLoadRequest(
        loadRequestId: 'load-${++_requestCounter}',
        source: AndroidCodec.source(source, options: options),
        options: AndroidCodec.loadOptions(options),
      );
      _liveModes.cancelAll(_cancelled);
      _cancelLoad(_cancelled);
      _drm?.begin(request.loadRequestId, source);
      final pending = _PendingLoad(request.loadRequestId);
      _pending = pending;
      _resetTraffic(request.loadRequestId);
      // The public barrier is installed before assessment begins.
      unawaited(_load(pending, request));
      return pending.completion.future;
    } catch (error, stack) {
      return Future.error(error, stack);
    }
  }

  Future<void> _load(_PendingLoad pending, AndroidLoadRequest request) async {
    try {
      final assessment = await _assess(
        AndroidAssessRequest(source: request.source, options: request.options),
        owner: pending,
      );
      if (_pending != pending) return;
      if (assessment.rejection case final rejection?) {
        throw YlPlayerException(rejection);
      }
      pending.sent = true;
      final reply = await _run(() => _transport.load(request), owner: pending);
      if (_pending != pending) return;
      if (reply.loadRequestId != pending.requestId) {
        throw AndroidCodec.problem(YlFailureCodes.protocolMismatch);
      }
      final session = AndroidCodec.session(reply.sessionId);
      if (session == state.sessionId) {
        throw AndroidCodec.problem(YlFailureCodes.protocolMismatch);
      }
      if (_drm == null && reply.protectedSurface != null) {
        throw AndroidCodec.problem(YlFailureCodes.protocolMismatch);
      }
      _drm?.checkReply(
        pending.requestId,
        session.value,
        reply.protectedSurface,
      );
      pending.reply = session;
      _startPairDeadline(pending);
      _completePair(pending);
    } catch (error) {
      if (_pending != pending) return;
      final failure = error is ArgumentError
          ? AndroidCodec.problem(YlFailureCodes.protocolMismatch)
          : AndroidCodec.exception(error);
      if (failure.failure.scope == YlFailureScope.player) {
        _terminate(failure);
      } else {
        _cancelLoad(failure);
      }
    }
  }

  void _startPairDeadline(_PendingLoad pending) {
    pending.deadline ??= Timer(_transportDeadline, () {
      if (_pending == pending) {
        _terminate(AndroidCodec.problem(YlFailureCodes.protocolMismatch));
      }
    });
  }

  void _receiveState(
    YlPlayerState next,
    int sequence,
    String? requestId,
    bool useNativeSurface,
  ) {
    if (_disposed || _terminal != null) return;
    final session = next.sessionId;
    if (session != null && session == _stoppedSession) return;
    final pending = _pending;
    if (session != null) {
      if (session == state.sessionId) {
        if (requestId != _currentRequestId) {
          throw ArgumentError('Session request identity changed.');
        }
      } else if (pending == null ||
          !pending.sent ||
          requestId != pending.requestId) {
        return;
      }
    }
    if (!_callbacks.canAccept(next, sequence)) return;
    final buffered = pending?.states[session];
    if (buffered != null &&
        (next.revision <= buffered.$1.revision || sequence <= buffered.$2)) {
      return;
    }
    if (next.failure?.scope == YlFailureScope.player) {
      _terminate(YlPlayerException(next.failure!));
      return;
    }
    if (session == null || session == state.sessionId) {
      if (session == null) {
        _stoppedSession = null;
        _currentRequestId = null;
      }
      _useNativeSurface = useNativeSurface;
      _callbacks.acceptState(next, sequence);
      if ((next.failure != null && requestId == _trafficRequestId) ||
          (session == null && _pending == null)) {
        _resetTraffic();
      }
      // A retained session may fail while an unrelated candidate is assessed
      // or paired. Only a failure attributed to this candidate cancels it.
      if (next.failure case final failure?) {
        if (pending?.requestId == requestId) {
          _cancelLoad(YlPlayerException(failure));
        }
      }
      return;
    }
    if (pending == null || !pending.sent) return;
    if (AndroidCallbacks.hasReadyEvidence(next)) {
      pending.readySessions.add(session);
    }
    final snapshot = (next, sequence, useNativeSurface);
    pending.firstStates.putIfAbsent(session, () => snapshot);
    if (next.status == YlPlaybackStatus.ready ||
        next.status == YlPlaybackStatus.playing ||
        next.metrics.loadToReady != null) {
      pending.readyStates.putIfAbsent(session, () => snapshot);
    }
    pending.states[session] = snapshot;
    if (next.failure case final failure?) {
      _cancelLoad(YlPlayerException(failure));
      return;
    }
    _startPairDeadline(pending);
    _completePair(pending);
  }

  void _receiveDelta(AndroidStateDeltaMessage delta) {
    final session = YlPlaybackSessionId(delta.sessionId);
    final pending = _pending;
    // Pairing installs authoritative state immediately; retained snapshots are
    // only replay evidence during the cancellable completion turn.
    final buffered = pending?.paired == true ? null : pending?.states[session];
    final base = buffered?.$1 ?? state;
    if (buffered == null &&
        !_callbacks.isNewer(delta.revision, delta.sequence)) {
      return;
    }
    if (base.sessionId != session ||
        delta.previousRevision != base.revision ||
        buffered != null && delta.sequence <= buffered.$2) {
      return;
    }
    _receiveState(
      AndroidCodec.delta(base, delta),
      delta.sequence,
      buffered == null ? _currentRequestId : _pending!.requestId,
      buffered?.$3 ?? _useNativeSurface,
    );
  }

  void _completePair(_PendingLoad pending) {
    if (pending.paired) return;
    final session = pending.reply;
    final match = pending.states[session];
    if (session == null || match == null) return;
    if (!_callbacks.canAccept(match.$1, match.$2)) {
      _liveModes.cancelAll(_cancelled);
      _cancelLoad(_cancelled);
      return;
    }
    if (match.$1.failure case final failure?) {
      _cancelLoad(YlPlayerException(failure));
      return;
    }
    _stoppedSession = null;
    _currentRequestId = pending.requestId;
    _drm?.commit(pending.requestId);
    _protectedFrame = null;
    pending.paired = true;
    pending.deadline?.cancel();
    // Retain only the first, first semantic READY and latest full snapshots.
    // Replaying their real revisions lets the public controller observe Ready
    // even when timing metrics are unknown and the final state is buffering.
    final snapshots = <int, (YlPlayerState, int, bool)>{};
    for (final snapshot in [
      pending.firstStates[session],
      pending.readyStates[session],
      match,
    ]) {
      if (snapshot != null) snapshots[snapshot.$1.revision] = snapshot;
    }
    final ordered = snapshots.values.toList()
      ..sort((a, b) => a.$2.compareTo(b.$2));
    for (final snapshot in ordered) {
      _useNativeSurface = snapshot.$3;
      _callbacks.acceptState(
        snapshot.$1,
        snapshot.$2,
        readyObserved:
            snapshot == match && pending.readySessions.contains(session),
      );
    }
    // Events retain their own ingress order; no combined observer ordering
    // across the two asynchronous public streams is promised.
    for (final event in pending.events) {
      _receiveEvent(event.$1, event.$2);
    }
    // Let the queued state chronology reach asynchronous stream consumers
    // before their await-load continuation reads the final backend snapshot.
    // This waits for no external observer and remains cancellable throughout.
    pending.publication = Timer(Duration.zero, () {
      if (_pending != pending) return;
      _pending = null;
      pending.completion.complete(YlPlatformLoadResult(sessionId: session));
    });
  }

  void _receiveEvent(YlPlayerEvent event, int sequence) {
    if (_disposed || _terminal != null || event.sessionId == _stoppedSession) {
      return;
    }
    if (event.sessionId != state.sessionId) {
      final pending = _pending;
      if (pending != null &&
          pending.sent &&
          (pending.reply == event.sessionId ||
              pending.states.containsKey(event.sessionId))) {
        if (event is YlPlaybackFailedEvent) {
          if (event.failure.scope == YlFailureScope.player) {
            _terminate(YlPlayerException(event.failure));
          } else {
            _cancelLoad(YlPlayerException(event.failure));
          }
        } else {
          pending.events.add((event, sequence));
        }
      }
      return;
    }
    if (event is YlFirstFrameEvent &&
        _drm?.surface?.sessionId == event.sessionId.value &&
        _drm?.frameReady(event.sessionId.value) != true) {
      _protectedFrame = (event, sequence);
      return;
    }
    if (!_callbacks.acceptEvent(event, sequence)) return;
    _events.add(event);
    if (event is YlPlaybackFailedEvent) {
      if (_trafficRequestId == _currentRequestId) _resetTraffic();
      if (event.failure.scope == YlFailureScope.player) {
        _terminate(YlPlayerException(event.failure));
      } else if (_pending?.reply == event.sessionId) {
        _cancelLoad(YlPlayerException(event.failure));
      }
    }
  }

  void _cancelLoad(YlPlayerException error) {
    final pending = _pending;
    if (pending == null) return;
    _pending = null;
    if (_trafficRequestId == pending.requestId) _resetTraffic();
    _drm?.cancel(pending.requestId);
    pending.deadline?.cancel();
    pending.publication?.cancel();
    if (pending.paired && pending.reply == state.sessionId) {
      _stoppedSession = pending.reply;
    }
    for (final cancel in pending.commands.toList()) {
      cancel(error);
    }
    // The native future can outlive cancellation. Drop buffered snapshots now.
    pending.reply = null;
    pending.states.clear();
    pending.firstStates.clear();
    pending.readyStates.clear();
    pending.readySessions.clear();
    pending.events.clear();
    pending.completion.completeError(error);
  }

  Future<void> _sessionCommand(
    YlPlaybackSessionId session,
    Future<void> Function() invoke,
  ) async {
    _checkAlive();
    validateYlPlaybackSessionId(session);
    if (state.sessionId != session || session == _stoppedSession) {
      throw AndroidCodec.problem(
        YlFailureCodes.sessionStale,
        category: YlFailureCategory.cancelled,
        scope: YlFailureScope.command,
      );
    }
    await _run(invoke);
  }

  @override
  Future<void> play(YlPlaybackSessionId sessionId) => _sessionCommand(
    sessionId,
    () => _transport.play(AndroidSessionCommand(sessionId: sessionId.value)),
  );
  @override
  Future<void> pause(YlPlaybackSessionId sessionId) => _sessionCommand(
    sessionId,
    () => _transport.pause(AndroidSessionCommand(sessionId: sessionId.value)),
  );
  @override
  Future<void> seekTo(YlPlaybackSessionId sessionId, Duration position) async {
    validateYlSeekPosition(position);
    await _sessionCommand(
      sessionId,
      () => _transport.seekTo(
        AndroidSeekCommand(
          sessionId: sessionId.value,
          positionMs: position.inMilliseconds,
        ),
      ),
    );
  }

  @override
  Future<void> seekToLiveEdge(YlPlaybackSessionId sessionId) => _sessionCommand(
    sessionId,
    () => _transport.seekToLiveEdge(
      AndroidSessionCommand(sessionId: sessionId.value),
    ),
  );
  @override
  Future<void> setPlaybackSpeed(
    YlPlaybackSessionId sessionId,
    double speed,
  ) async {
    validateYlPlaybackSpeed(speed);
    await _sessionCommand(
      sessionId,
      () => _transport.setPlaybackSpeed(
        AndroidSpeedCommand(sessionId: sessionId.value, speed: speed),
      ),
    );
    if (state.sessionId == sessionId) {
      _adjustedSpeedSession = speed == 1.0 ? null : sessionId;
    }
  }

  @override
  Future<void> selectAudioTrack(
    YlPlaybackSessionId sessionId,
    String trackId,
  ) async {
    validateYlTrackId(trackId);
    await _sessionCommand(
      sessionId,
      () => _transport.selectAudioTrack(
        AndroidTrackCommand(sessionId: sessionId.value, trackId: trackId),
      ),
    );
  }

  @override
  Future<void> selectVideoTrack(
    YlPlaybackSessionId sessionId,
    String? trackId,
  ) async {
    if (trackId != null) validateYlTrackId(trackId);
    await _sessionCommand(
      sessionId,
      () => _transport.selectVideoTrack(
        AndroidVideoTrackCommand(sessionId: sessionId.value, trackId: trackId),
      ),
    );
  }

  @override
  Future<void> setVideoConstraints(
    YlPlaybackSessionId sessionId,
    YlVideoConstraints constraints,
  ) async {
    final encoded = AndroidCodec.constraints(constraints);
    await _sessionCommand(
      sessionId,
      () => _transport.setVideoConstraints(
        AndroidVideoConstraintsCommand(
          sessionId: sessionId.value,
          constraints: encoded,
        ),
      ),
    );
  }

  @override
  Future<void> setLivePlaybackMode(
    YlPlaybackSessionId sessionId,
    YlLivePlaybackMode mode,
  ) async {
    _checkAlive();
    validateYlPlaybackSessionId(sessionId);
    if (state.sessionId != sessionId || sessionId == _stoppedSession) {
      throw AndroidCodec.problem(
        YlFailureCodes.sessionStale,
        category: YlFailureCategory.cancelled,
        scope: YlFailureScope.command,
      );
    }
    if (!capabilities.supportedOperations.contains(
          YlPlayerOperation.livePlaybackMode,
        ) ||
        state.status == YlPlaybackStatus.failed ||
        state.livePlayback?.switchableModes.contains(mode) != true) {
      throw AndroidCodec.problem(
        YlFailureCodes.policyUnsupported,
        category: YlFailureCategory.unsupported,
        scope: YlFailureScope.command,
      );
    }
    if (_liveTransports >= 32) {
      throw AndroidCodec.problem(
        YlFailureCodes.resourceExhausted,
        category: YlFailureCategory.resource,
        scope: YlFailureScope.command,
      );
    }
    final request = _liveModes.begin(sessionId.value, mode, state.revision);
    _liveTransports++;
    unawaited(
      _run(
        () => _transport
            .setLivePlaybackMode(
              AndroidLivePlaybackModeCommand(
                sessionId: sessionId.value,
                requestId: request.id,
                mode: AndroidLivePlaybackMode.values.byName(mode.name),
              ),
            )
            .whenComplete(() {
              _liveTransports--;
            }),
        cancelled: request.future,
      ).then(
        (reply) {
          _liveModes.reply(
            request.id,
            reply.sessionId,
            reply.requestId,
            reply.committedRevision,
          );
        },
        onError: (Object error) {
          _liveModes.fail(request.id, error);
        },
      ),
    );
    await request.future;
  }

  @override
  Future<void> setVolume(double volume) async {
    _checkAlive();
    validateYlVolume(volume);
    await _run(() => _transport.setVolume(volume));
  }

  @override
  Future<void> stop() async {
    _checkAlive();
    final captured = state.sessionId;
    _resetTraffic();
    _liveModes.cancelAll(_cancelled);
    _cancelLoad(_cancelled);
    _drm?.stop();
    _protectedFrame = null;
    await _run(_transport.stop);
    // Only the accepted Stop's captured identity is fenced; idle is authoritative.
    if (captured != null && captured == state.sessionId) {
      _stoppedSession = captured;
    }
  }

  void _terminate(YlPlayerException error) {
    if (_terminal != null || _disposed) return;
    _terminal = error;
    final revisionExhausted = state.revision == 0x7fffffffffffffff;
    _callbacks.state = state.copyWith(
      revision: revisionExhausted ? state.revision : state.revision + 1,
      status: YlPlaybackStatus.failed,
      failure: error.failure,
    );
    _states.add(state);
    if (revisionExhausted) {
      // No higher valid revision exists. Stream termination still settles
      // revision-filtering consumers immediately, before native release.
      unawaited(_states.close());
      unawaited(_events.close());
    }
    _cancelLoad(error);
    _liveModes.cancelAll(error);
    _settleCommands(error);
    unawaited(dispose());
  }

  static Future<void> _release(AndroidPlayerTransport transport) async {
    try {
      await Future<void>.sync(transport.dispose).timeout(_transportDeadline);
    } catch (_) {
      /* Cleanup is bounded best effort. */
    }
  }

  @override
  Future<void> dispose() {
    if (_disposeFuture case final result?) return result;
    _disposed = true;
    _resetTraffic();
    _drm?.close();
    _protectedFrame = null;
    _callbacks.close();
    final error =
        _terminal ??
        AndroidCodec.problem(
          YlFailureCodes.playerDisposed,
          category: YlFailureCategory.cancelled,
        );
    _cancelLoad(error);
    _liveModes.cancelAll(error);
    _settleCommands(error);
    _currentRequestId = null;
    _stoppedSession = null;
    return _disposeFuture = _dispose();
  }

  Future<void> _dispose() async {
    await _release(_transport);
    try {
      _setupCallbacks(_suffix, null);
      if (_drm != null) {
        AndroidDrmFlutterApi.setUp(null, messageChannelSuffix: _suffix);
      }
    } catch (_) {
      /* Never strand owned Dart resources. */
    }
    // Closing paused broadcast streams may wait for outside observers forever.
    unawaited(_states.close());
    unawaited(_events.close());
    unawaited(_networkBytes.close());
    _texture.value = null;
    _texture.dispose();
  }
}

final class _PendingLoad {
  _PendingLoad(this.requestId);
  final String requestId;
  final commands = <void Function(YlPlayerException)>{};
  final completion = Completer<YlPlatformLoadResult>();
  bool sent = false;
  bool paired = false;
  YlPlaybackSessionId? reply;
  final states = <YlPlaybackSessionId, (YlPlayerState, int, bool)>{};
  final firstStates = <YlPlaybackSessionId, (YlPlayerState, int, bool)>{};
  final readyStates = <YlPlaybackSessionId, (YlPlayerState, int, bool)>{};
  final events = <(YlPlayerEvent, int)>[];
  final readySessions = <YlPlaybackSessionId>{};
  Timer? deadline;
  Timer? publication;
}

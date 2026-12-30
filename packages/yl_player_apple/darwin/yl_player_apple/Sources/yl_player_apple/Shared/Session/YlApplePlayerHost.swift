import yl_player_media_core
import Foundation
import AVFoundation

/// Only this boundary projects private Pigeon records to native compatibility
/// commands and encodes native measurements back to generated callback records.
final class YlApplePlayerHost: ApplePlayerHostApi {
  let playerId: Int64
  let suffix: String
  let positionUpdateIntervalMs: Int64
  private let options: ApplePlayerOptionsMessage
  private let services: YlPlatformServices
  private let callbacks: ApplePlayerFlutterApiProtocol
  private let reducer: YlAppleStateReducer
  private let outbound = YlAppleOutboundQueue()
  private var terminalFailure: (identity: YlAppleSessionIdentity, message: AppleFailureMessage)?
  private var coordinator: YlAppleSessionCoordinator!
  private var textureOwner: YlAppleTextureOwner!
  lazy var mediaDelivery = YlMediaDeliveryManager(configuration: PlayerConfiguration(positionEventIntervalMs: positionUpdateIntervalMs), service: services.mediaDeliveryService)
  private var attached = false
  private(set) var disposed = false
  private var lastLiveModeRequestId: Int64 = 0
  private var liveModeCommands: [Int64: (Result<AppleLivePlaybackModeReply, Error>) -> Void] = [:]
  private func cancelLiveModeCommands() {
    let pending = liveModeCommands
    liveModeCommands.removeAll()
    pending.values.forEach { $0(.failure(YlOpenCancellationToken.cancellationError())) }
  }
  private var suspended = false
  private var playbackIntentVersion: UInt64 = 0
  private var restorationVersion: UInt64 = 0
  private var restoring = false
  private var stagedSnapshot: (YlAppleSessionIdentity, YlNativeBackendCallback)?
  private var committedStreamIntent: AppleStreamIntent = .automatic
  private var resumePlayback = false
  private var restoreOnResume = false
  var willCommit: ((Bool) -> Void)?
  var didCommit: (() -> Void)?
  var didRollback: (() -> Void)?
  var didDispose: (() -> Void)?
  var onAirPlayChanged: (([String: Any]) -> Void)?
  var onAirPlayLifecycleChanged: (() -> Void)?
  private var interruptedAirPlayRoute: String?
  private var backgroundAudioEnabled: Bool {
    (Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String])?.contains("audio") == true
  }
  func suspendForAudioInterruption() {
    interruptedAirPlayRoute = keepsAirPlayInBackground ? services.externalAudioRouteIdentity() : nil
    suspend()
  }
  var canRestoreAirPlayInBackground: Bool {
    YlAirPlayPolicy.resumeAfterInterruption(enabled: coordinator.airPlayEnabled,
      backgroundAudio: backgroundAudioEnabled, previousRoute: interruptedAirPlayRoute,
      currentRoute: services.externalAudioRouteIdentity())
  }
  private var airPlayRevision: Int64 = 0
  private var publishedAirPlay: (String?, Bool, Bool)?
  var airPlayPlayer: AVPlayer? { coordinator.airPlayPlayer }
  var keepsAirPlayInBackground: Bool {
    YlAirPlayPolicy.keepInBackground(enabled: coordinator.airPlayEnabled,
      active: coordinator.airPlayActive,
      backgroundAudio: backgroundAudioEnabled)
  }
  var airPlayState: [String: Any] {
    refreshAirPlayState()
    let state = publishedAirPlay ?? (nil, false, false)
    return ["version": 1, "revision": airPlayRevision,
      "sessionId": state.0.map { $0 as Any } ?? NSNull(), "enabled": state.1, "active": state.2]
  }
  private func refreshAirPlayState() {
    let next = (disposed ? nil : coordinator.identity?.sessionId,
      !disposed && coordinator.airPlayEnabled, !disposed && coordinator.airPlayActive)
    if let prior = publishedAirPlay, prior == next { return }
    publishedAirPlay = next
    if next.2 { interruptedAirPlayRoute = nil }
    airPlayRevision += 1
    onAirPlayChanged?(["version": 1, "revision": airPlayRevision,
      "sessionId": next.0.map { $0 as Any } ?? NSNull(), "enabled": next.1, "active": next.2])
    onAirPlayLifecycleChanged?()
  }

  init(playerId: Int64, suffix: String, options: ApplePlayerOptionsMessage,
       services: YlPlatformServices, callbacks: ApplePlayerFlutterApiProtocol,
       avPlayer: AVPlayer = AVPlayer(), commandCoordinator: YlAsyncCommandCoordinator = YlAsyncCommandCoordinator(),
       automaticDashRecoveryEnabled: Bool = true,
       dashRecoveryController: YlDashAutoRecoveryController = YlDashAutoRecoveryController(),
       afterDashRecoveryPreparation: ((YlOpenCancellationToken) -> Void)? = nil,
       makeAvPlayerVideoOutput: @escaping ([String: Any]) -> AVPlayerItemVideoOutput = { AVPlayerItemVideoOutput(pixelBufferAttributes: $0) },
       beforeFallbackConstruction: ((YlPlaybackBackend) throws -> Void)? = nil,
       slotCompatibility: YlAppleCompatibility? = nil,
       bufferLedger: YlManagedBufferLedger = YlManagedBufferLedger(),
       videoSessionFactory: YlVTSessionFactory? = nil,
       audioRendererFactory: any YlAudioRendererMaking = YlPlatformAudioRendererFactory(),
       audioTerminalCandidateEnabled: Bool = false,
       hardwareEvidenceStage: YlHardwareEvidencePreparation = .init(),
       audioOwnership: YlPlayerAudioOwnership? = nil,
       clock: @escaping () -> Int64 = YlAppleSafeDiagnostics.nowMilliseconds) {
    self.playerId = playerId
    self.suffix = suffix
    self.options = options
    self.positionUpdateIntervalMs = options.positionUpdateIntervalMs
    self.services = services
    self.callbacks = callbacks
    reducer = YlAppleStateReducer(playerId: playerId, clock: clock)
    textureOwner = YlAppleTextureOwner(output: services.textureOutput, onFailure: { [weak self] identity, error in
      guard let self, !self.disposed, self.reducer.identity == identity else { return }
      try? self.coordinator.executeSynchronous(.pause)
      self.receive(.init(generation: 0, event: .failure(error)), identity: identity)
    }) { [weak self] identity in
      guard let self, !self.disposed, !self.suspended, !self.restoring else { return }
      self.reducer.publicFrame(identity: identity)
    }
    let audio = audioOwnership ?? (options.audioPolicy == .pluginManagedMediaPlayback
      ? YlPlayerAudioOwnership(coordinator: .shared, key: .init(registry: UUID(), player: suffix)) : nil)
    coordinator = YlAppleSessionCoordinator(playerId: playerId, services: services,
      configuration: PlayerConfiguration(positionEventIntervalMs: options.positionUpdateIntervalMs),
      textureOwner: textureOwner, avPlayer: avPlayer, commandCoordinator: commandCoordinator,
      automaticDashRecoveryEnabled: automaticDashRecoveryEnabled,
      dashRecoveryController: dashRecoveryController,
      afterDashRecoveryPreparation: afterDashRecoveryPreparation,
      makeAvPlayerVideoOutput: makeAvPlayerVideoOutput, beforeFallbackConstruction: beforeFallbackConstruction, slotCompatibility: slotCompatibility, bufferLedger: bufferLedger,
      videoSessionFactory: videoSessionFactory, audioRendererFactory: audioRendererFactory,
      audioTerminalCandidateEnabled: audioTerminalCandidateEnabled, hardwareEvidenceStage: hardwareEvidenceStage, audioOwnership: audio) { [weak self] identity, callback in
        self?.receive(callback, identity: identity)
      }
    coordinator.onAirPlayChanged = { [weak self] in self?.refreshAirPlayState() }
    coordinator.onNetworkBytesReceived = { [weak self] requestId, bytes in
      guard let self, self.attached, !self.disposed else { return }
      self.outbound.enqueue { [callbacks = self.callbacks] in
        try await callbacks.onNetworkBytesReceived(loadRequestId: requestId, bytes: bytes)
      }
    }
    reducer.onOutput = { [weak self] output in self?.send(output) }
    reducer.onExhausted = { [weak self] in self?.close() }
    outbound.onFailure = { [weak self] in self?.close() }
  }

  func bindDrm(_ bridge: YlFairPlayBridge) {
    coordinator.drmBridge = bridge
    bridge.cancelLoad = { [weak self] id in self?.coordinator.cancelProtectedLoad(id) }
  }
  var initialState: AppleStateMessage { encode(reducer.state) }
  var managesAudio: Bool { options.audioPolicy == .pluginManagedMediaPlayback }
  var isActive: Bool { coordinator.isActive }
  var playbackIntent: Bool { coordinator.currentPlaybackIntent }
  #if DEBUG
  var diagnosticProxySnapshot: [String: Double] { coordinator.diagnosticProxySnapshot }
  var diagnosticResumeSeekPending: Bool { coordinator.diagnosticResumeSeekPending }
  #endif
  var onDashRecoveryEvent: (([String: Any]) -> Void)? {
    get { coordinator.onDashRecoveryEvent }
    set { coordinator.onDashRecoveryEvent = newValue }
  }
  var onDashRecoveryDecision: (([String: Any]) -> Void)? {
    get { coordinator.onDashRecoveryDecision }
    set { coordinator.onDashRecoveryDecision = newValue }
  }
  var dashRecoveryDecision: [String: Any] { coordinator.dashRecoveryDecision }
  var dashRecoveryEvents: [[String: Any]] { coordinator.dashRecoveryEvents }
  var dashRecoveryAttempts: Int { coordinator.dashRecoveryAttempts }
  var acknowledgedTransportRevision: UInt64 { coordinator.acknowledgedTransportRevision }
  var acceptedVideoConstraints: YlAppleVideoConstraints { coordinator.acceptedVideoConstraints }
  var sessionId: String? { reducer.identity?.sessionId }

  func attach() throws {
    try alive()
    guard !attached else { return }
    attached = true
    send(.state(reducer.state))
  }
  func assess(request: AppleAssessRequest) throws -> AppleAssessmentReply {
    try assess(request: request, airPlay: false)
  }
  func prepareMediaDelivery(id: String, request: AppleAssessRequest,
                            reply: @escaping (Result<[String: Any], Error>) -> Void) throws {
    let source = try admitMediaDelivery(request: request)
    mediaDelivery.prepare(id: id, source: source, reply: reply)
  }
  /// Validates the exact prepare request without touching the pending or accepted resource.
  func admitMediaDelivery(request: AppleAssessRequest) throws -> YlAppleSourceDescriptor {
    try alive()
    let recipe = try YlAppleNativeInput.load(source: request.source, options: request.options, defaults: options, loadRequestId: nil)
    let load = request.options
    guard recipe.source.intent != .onDemand, (load.startPositionMs ?? 0) == 0,
      load.videoConstraints.maxWidth == nil, load.videoConstraints.maxHeight == nil,
      load.videoConstraints.maxBitrate == nil,
      load.bufferStrategy.kind == .automatic || load.bufferStrategy.kind == .smoothPlayback else {
      throw YlAppleFailureMapper.unsupported
    }
    try mediaDelivery.validateAdmission(source: recipe.source)
    return recipe.source
  }
  func assessAirPlay(request: AppleAssessRequest) throws -> AppleAssessmentReply {
    try assess(request: request, airPlay: true)
  }
  private func assess(request: AppleAssessRequest, airPlay: Bool) throws -> AppleAssessmentReply {
    try alive()
    do {
      let recipe = try YlAppleNativeInput.load(source: request.source, options: request.options,
        defaults: options, loadRequestId: nil)
      var source = recipe.source
      source.airPlay = airPlay
      let assessment = YlEngineRouter.assess(source)
      let outcome: AppleAssessmentOutcome
      switch assessment.outcome {
      case .compatible: outcome = .compatible
      case .incompatible: outcome = .incompatible
      case .requiresInspection: outcome = .requiresInspection
      }
      return AppleAssessmentReply(outcome: outcome,
        candidateEngine: assessment.engine.map(Self.engine),
        satisfiedRequirements: assessment.satisfiedRequirements.map(\.rawValue),
        limitations: assessment.limitations.map(\.rawValue),
        rejection: assessment.rejection.map { YlAppleFailureMapper.message($0, scope: .command) })
    } catch {
      return AppleAssessmentReply(outcome: .incompatible, candidateEngine: nil,
        satisfiedRequirements: [], limitations: [], rejection: YlAppleFailureMapper.message(error, scope: .command))
    }
  }
  func load(request: AppleLoadRequest) async throws -> AppleLoadReply {
    try await load(request: request, airPlay: false)
  }
  func loadAirPlay(request: AppleLoadRequest) async throws -> AppleLoadReply {
    try await load(request: request, airPlay: true)
  }
  private func load(request: AppleLoadRequest, airPlay: Bool) async throws -> AppleLoadReply {
    try await onMain { completion in
      do {
        try self.alive()
        guard !request.loadRequestId.isEmpty else { throw YlAppleFailureMapper.invalid() }
        let recipe = try YlAppleNativeInput.load(source: request.source, options: request.options,
          defaults: self.options, loadRequestId: request.loadRequestId)
        var source = recipe.source
        source.airPlay = airPlay
        let airPlayRecipe = YlAppleLoadRecipe(source: source)
        if let rejection = YlEngineRouter.assess(source).rejection { throw rejection }
        #if DEBUG && YL_BOUND_AV
        try YlBoundFlutterProbe.current?.verifySource(request.source, host: self)
        #endif
        // Validation precedes cancellation, identity allocation and saved intent.
        guard !self.suspended else { throw YlOpenCancellationToken.cancellationError() }
        self.cancelLiveModeCommands()
        self.restorationVersion &+= 1
        self.restoring = false
        self.stagedSnapshot = nil
        let identity = self.reducer.makeIdentity(loadRequestId: request.loadRequestId)
        self.coordinator.load(airPlayRecipe, identity: identity,
          willCommit: { self.willCommit?($0) },
          didCommit: {
            self.interruptedAirPlayRoute = nil
            self.committedStreamIntent = request.source.intent
            self.reducer.commit(identity, deferInitialPublication: recipe.source.loadOptions?.decoderPolicy == .hardwareRequired)
            self.resumePlayback = request.options.autoplay
            self.refreshAirPlayState()
            self.didCommit?()
          }, didRollback: { self.didRollback?() }, completion: { result in
            completion(result.map { AppleLoadReply(loadRequestId: identity.loadRequestId,
              sessionId: identity.sessionId, protectedSurface: self.coordinator.protectedSurface) }.mapError { $0 as Error })
          })
      } catch { completion(.failure(error)) }
    }
  }
  func play(command: AppleSessionCommand) async throws {
    try await onMain { completion in
      do {
        try self.session(command.sessionId)
        self.playbackIntentVersion &+= 1
        if self.suspended { self.resumePlayback = true; self.restoreOnResume = true; completion(.success(())); return }
        self.restore(forcePlay: true, completion: completion)
      } catch { completion(.failure(error)) }
    }
  }
  func pause(command: AppleSessionCommand) throws {
    try session(command.sessionId)
    try runSynchronous(.pause)
    playbackIntentVersion &+= 1
    resumePlayback = false
    reducer.projectPaused()
  }
  func seekTo(command: AppleSeekCommand) throws {
    try session(command.sessionId)
    guard command.positionMs >= 0, command.positionMs <= Int64.max / 1000 else { throw YlAppleFailureMapper.command(YlAppleFailureMapper.invalid()) }
    do { try coordinator.validateTimeSeek() }
    catch { throw YlAppleFailureMapper.command(error) }
    if let snapshot = reducer.state.snapshot, snapshot.engine == .managedFallback {
      do {
        try YlFallbackSeekPolicy(isSeekable: snapshot.isSeekable) { _ in }
          .seek(toUs: command.positionMs * 1_000)
      } catch {
        throw YlAppleFailureMapper.command(error)
      }
    }
    try runSynchronous(.seek(command.positionMs))
  }
  func seekToLiveEdge(command: AppleSessionCommand) async throws {
    try await perform(sessionId: command.sessionId, command: .liveEdge)
  }
  func setPlaybackSpeed(command: AppleSpeedCommand) throws {
    try session(command.sessionId)
    guard command.speed.isFinite, (0.25...4).contains(command.speed) else {
      throw YlAppleFailureMapper.command(YlAppleFailureMapper.invalid())
    }
    try runSynchronous(.speed(command.speed))
  }
  func selectAudioTrack(command: AppleTrackCommand) async throws {
    try await onMain { completion in
      do {
        try self.session(command.sessionId)
        guard !command.trackId.isEmpty else { throw YlAppleFailureMapper.invalid() }
        guard self.reducer.state.snapshot?.audioTracks.contains(where: { $0.id == command.trackId }) == true else {
          throw NativePlayerError(category: "source", code: "track.not_found", message: "The requested audio track is unavailable.")
        }
        self.coordinator.execute(.track(command.trackId)) { completion($0.mapError { $0 as Error }) }
      } catch { completion(.failure(error)) }
    }
  }
  func selectVideoTrack(command: AppleVideoTrackCommand) async throws {
    try await onMain { completion in
      do {
        try self.session(command.sessionId)
        if command.trackId?.isEmpty == true { throw YlAppleFailureMapper.invalid() }
        self.coordinator.execute(.videoTrack(command.trackId)) { completion($0.mapError { $0 as Error }) }
      } catch { completion(.failure(error)) }
    }
  }
  func setVideoConstraints(command: AppleVideoConstraintsCommand) async throws {
    try await onMain { completion in
      do {
        try self.session(command.sessionId)
        let constraints = try YlAppleNativeInput.constraints(command.constraints)
        self.coordinator.execute(.constraints(constraints)) { completion($0.mapError { $0 as Error }) }
      } catch { completion(.failure(error)) }
    }
  }
  // Preserve Pigeon main-actor arrival order through command admission.
  // A nonisolated async hop can let the next request overtake this one.
  @MainActor
  func setLivePlaybackMode(command: AppleLivePlaybackModeCommand) async throws -> AppleLivePlaybackModeReply {
    try await onMain { completion in
      do {
        try self.session(command.sessionId)
        guard command.requestId > self.lastLiveModeRequestId, command.requestId > 0 else {
          throw YlAppleFailureMapper.invalid("protocol.mismatch")
        }
        self.lastLiveModeRequestId = command.requestId
        guard self.liveModeCommands.count < 32, !self.suspended, !self.restoring else {
          throw NativePlayerError(category: "resource", code: "resource.exhausted", message: "Live playback command is unavailable.")
        }
        let mode: YlNativeLiveMode = command.mode == .lowLatency ? .lowLatency : .smoothPlayback
        guard self.reducer.state.snapshot?.livePlayback?.switchableModes.contains(mode) == true else {
          throw YlNativeLivePlayback.unsupported
        }
        self.liveModeCommands[command.requestId] = completion
        var revision: Int64?
        self.coordinator.setLivePlaybackMode(mode, requestId: command.requestId, validate: {
          try self.session(command.sessionId)
          guard self.liveModeCommands[command.requestId] != nil, !self.suspended, !self.restoring,
                self.reducer.revision < Int64.max else { throw YlOpenCancellationToken.cancellationError() }
        }, willCommit: { self.willCommit?($0) }, didCommit: { self.didCommit?() },
        didRollback: { self.didRollback?() }, commit: { value, snapshot in
          try self.session(command.sessionId)
          guard self.liveModeCommands[command.requestId] != nil, !self.suspended, !self.restoring else {
            throw YlOpenCancellationToken.cancellationError()
          }
          revision = try self.reducer.commitLivePlayback(value, replacing: snapshot)
        }, completion: { result in
          guard let finish = self.liveModeCommands.removeValue(forKey: command.requestId) else { return }
          switch result {
          case .success:
            guard let revision else { finish(.failure(YlAppleFailureMapper.invalid("protocol.mismatch"))); return }
            finish(.success(AppleLivePlaybackModeReply(sessionId: command.sessionId,
              requestId: command.requestId, committedRevision: revision)))
          case .failure(let error): finish(.failure(error))
          }
        })
      } catch { completion(.failure(error)) }
    }
  }
  func setVolume(volume: Double) throws {
    try alive()
    guard volume.isFinite, (0...1).contains(volume) else {
      throw YlAppleFailureMapper.command(YlAppleFailureMapper.invalid())
    }
    try runSynchronous(.volume(volume))
  }
  func stop() async throws {
    try await onMain { completion in
      do {
        try self.alive()
        self.cancelLiveModeCommands()
        self.restorationVersion &+= 1
        self.restoring = false
        self.stagedSnapshot = nil
        self.resumePlayback = false
        self.interruptedAirPlayRoute = nil
        self.reducer.stop()
        #if os(iOS)
        self.pausedVod = nil
        #endif
        self.coordinator.stop()
        self.refreshAirPlayState()
        completion(.success(()))
      } catch { completion(.failure(error)) }
    }
  }
  func dispose() async throws {
    await withCheckedContinuation { continuation in
      DispatchQueue.main.async { self.close(); continuation.resume() }
    }
  }
  func close() {
    guard !disposed else { return }
    cancelLiveModeCommands()
    disposed = true
    restorationVersion &+= 1
    stagedSnapshot = nil
    outbound.close()
    mediaDelivery.close()
    coordinator.dispose()
    refreshAirPlayState()
    textureOwner.dispose()
    didDispose?()
  }
  func setExternalPlaybackActive(_ active: Bool) {
    coordinator.setExternalPlaybackActive(active)
  }
  #if os(iOS)
  // An eligible item stays paused, with no background playback entitlement.
  // Recheck its actual contiguous reserve when the app returns. A timer
  // alone cannot enforce expiry while the process is frozen.
  struct PausedVod {
    private weak var item: AVPlayerItem?
    let start: Date
    let lifetime: TimeInterval
    private let forwardBuffer: TimeInterval
    private let recovering: Bool

    init(item: AVPlayerItem, start: Date, recovering: Bool, bufferedHigh: Bool = false) {
      self.item = item
      self.start = start
      lifetime = Self.lifetime(for: item)
      // Avoid starting a speculative transfer just as iOS freezes the app.
      // Trimming prefetch must not erase the need to recheck selection if
      // the high buffer disappears during suspension.
      self.recovering = recovering
      forwardBuffer = !recovering || bufferedHigh ? item.preferredForwardBufferDuration : 0
    }

    private static func lifetime(for item: AVPlayerItem) -> TimeInterval {
      let ahead = YlDashAutoRecoveryPolicy.contiguousAhead(position: item.currentTime().seconds,
        ranges: item.loadedTimeRanges.map {
          ($0.timeRangeValue.start.seconds, CMTimeRangeGetEnd($0.timeRangeValue).seconds)
        })
      return ahead > 0 ? 120 : 1
    }

    // A speculative read left open when iOS freezes the process can
    // time out on return, discarding an otherwise healthy high buffer.
    // Leave the existing media in place and stop asking for more.
    func limitPrefetch() {
      guard lifetime > 1, let item, forwardBuffer > 1,
            item.preferredForwardBufferDuration == forwardBuffer else { return }
      item.preferredForwardBufferDuration = 1
    }

    func restorePrefetch() {
      guard lifetime > 1, let item, forwardBuffer > 1,
            item.preferredForwardBufferDuration == 1 else { return }
      item.preferredForwardBufferDuration = forwardBuffer
    }

    func needsFreshSelection(at now: Date) -> Bool {
      recovering && now.timeIntervalSince(start) >= 1
    }

    // iOS can discard the decoder's loaded ranges without invalidating
    // this session's prepared master. Never extend the original deadline.
    func canReuseSession(_ current: AVPlayerItem?, at now: Date) -> Bool {
      guard let item, current === item else { return false }
      return (0..<lifetime).contains(now.timeIntervalSince(start))
    }

    func canResume(_ current: AVPlayerItem?, at now: Date) -> Bool {
      guard let current, canReuseSession(current, at: now) else { return false }
      return now.timeIntervalSince(start) < Self.lifetime(for: current)
    }
  }
  private var pausedVod: PausedVod?

  private func releasePausedVod() {
    guard pausedVod != nil else { return }
    pausedVod = nil
    coordinator.deactivate()
  }
  #endif

  func suspend(briefBackground: Bool = false) {
    guard !disposed, !suspended else { return }
    restoreOnResume = coordinator.isActive
    cancelLiveModeCommands()
    suspended = true
    restorationVersion &+= 1
    restoring = false
    stagedSnapshot = nil
    resumePlayback = coordinator.currentPlaybackIntent
    #if os(iOS)
    if briefBackground, resumePlayback, let playback = coordinator.pauseForBackground() {
      let start = Date()
      let paused = PausedVod(item: playback.item, start: start,
        recovering: playback.recovering, bufferedHigh: playback.bufferedHigh)
      pausedVod = paused
      paused.limitPrefetch()
      DispatchQueue.main.asyncAfter(deadline: .now() + paused.lifetime) { [weak self] in
        guard let self, !self.disposed, self.suspended, self.pausedVod?.start == start else { return }
        self.releasePausedVod()
      }
    } else {
      coordinator.deactivate()
    }
    #else
    coordinator.deactivate()
    #endif
    reducer.projectPaused()
    refreshAirPlayState()
  }
  func handleMemoryWarning() {
    guard !disposed else { return }
    cancelLiveModeCommands()
    restorationVersion &+= 1
    restoring = false
    stagedSnapshot = nil
    #if os(iOS)
    pausedVod = nil
    #endif
    coordinator.handleMemoryWarning()
    reducer.projectPaused()
  }
  func cancelAutomaticResume() {
    interruptedAirPlayRoute = nil
    resumePlayback = false
    try? coordinator.executeSynchronous(.pause)
  }
  func resume() {
    guard suspended, !disposed else { return }
    #if os(iOS)
    if let paused = pausedVod {
      let now = Date()
      let item = coordinator.reusableVodItem
      let canContinue = paused.canResume(item, at: now)
      let refreshed = resumePlayback && paused.canReuseSession(item, at: now) &&
        coordinator.refreshPausedVod(elapsed: now.timeIntervalSince(paused.start),
          recovering: paused.needsFreshSelection(at: now), reserveLost: !canContinue)
      // Restoring the target on the retiring item can start a new
      // batch of requests immediately before its media URLs expire.
      if canContinue && !refreshed { paused.restorePrefetch() }
      if canContinue || refreshed { pausedVod = nil }
      else { releasePausedVod() }
    }
    #endif
    suspended = false
    let shouldRestore = restoreOnResume
    restoreOnResume = false
    guard shouldRestore, reducer.identity != nil else { return }
    restore(forcePlay: resumePlayback) { [weak self] result in
      if case .failure(let error) = result,
         (error as? NativePlayerError)?.code != "network.cancelled" {
        self?.reducer.fail(error as? NativePlayerError ?? YlAppleFailureMapper.invalid("platform.restoration_failed"))
      }
    }
  }
  func refreshState() { coordinator.emitState() }
  func deactivateForPeer() { coordinator.deactivate(); reducer.projectPaused() }
  func quiesce() { coordinator.quiesceForHardwareDecoderLease(); reducer.projectPaused() }
  func restorePeer() { coordinator.restoreAfterHardwareDecoderRollback() }

  private func restore(forcePlay: Bool, completion: @escaping (Result<Void, Error>) -> Void) {
    guard let identity = reducer.identity else { completion(.failure(YlOpenCancellationToken.cancellationError())); return }
    restorationVersion &+= 1
    let version = restorationVersion
    let requestedIntentVersion = playbackIntentVersion
    restoring = true
    coordinator.beginActivation(forcePlay: forcePlay,
      willCommit: { self.willCommit?($0) }, didCommit: { self.didCommit?() },
      didRollback: { self.didRollback?() }, completion: { result in
        guard !self.disposed, !self.suspended, self.restorationVersion == version,
          self.reducer.identity == identity else {
          completion(.failure(YlOpenCancellationToken.cancellationError())); return
        }
        switch result {
        case .success:
          // A Pause accepted while preparation was held supersedes the captured
          // resume intent. Reconcile before releasing the staged public snapshot.
          func settlePlaybackIntent() {
            let acceptedVersion = self.playbackIntentVersion
            let shouldPlay = acceptedVersion == requestedIntentVersion ? forcePlay : self.resumePlayback
            self.coordinator.execute(shouldPlay ? .play : .pause) { result in
              guard !self.disposed, !self.suspended, self.restorationVersion == version,
                self.reducer.identity == identity else {
                completion(.failure(YlOpenCancellationToken.cancellationError())); return
              }
              guard self.playbackIntentVersion == acceptedVersion else {
                settlePlaybackIntent(); return
              }
              if case .success = result {
                self.resumePlayback = shouldPlay
                self.coordinator.emitState()
              }
              self.restoring = false
              if case .success = result, let staged = self.stagedSnapshot, staged.0 == identity {
                self.reducer.accept(staged.1, identity: identity)
              }
              self.stagedSnapshot = nil
              completion(result.mapError { $0 as Error })
            }
          }
          settlePlaybackIntent()
        case .failure(let error):
          self.restoring = false
          self.stagedSnapshot = nil
          completion(.failure(error))
        }
      })
  }
  private func receive(_ callback: YlNativeBackendCallback, identity: YlAppleSessionIdentity) {
    guard !disposed, reducer.identity == identity else { return }
    if case .failure = callback.event { coordinator.releaseAudioAfterFailure(identity: identity) }
    if restoring || suspended {
      if case .state = callback.event { stagedSnapshot = (identity, callback) }
      return
    }
    reducer.accept(callback, identity: identity)
    if case .firstFrame = callback.event, coordinator.protectedSurface != nil {
      reducer.publicFrame(identity: identity)
    }
  }
  private func alive() throws {
    if disposed { throw YlAppleFailureMapper.command(NativePlayerError(category: "resource",
      code: "player.disposed", message: "Player is disposed.")) }
  }
  private func session(_ sessionId: String) throws {
    try alive()
    guard !sessionId.isEmpty, reducer.identity?.sessionId == sessionId else {
      throw YlAppleFailureMapper.command(NativePlayerError(category: "cancelled",
        code: "session.stale", message: "Session is no longer current."))
    }
    guard reducer.state.failure == nil else {
      throw YlAppleFailureMapper.command(NativePlayerError(category: "resource", code: "session.failed", message: "Session has failed."))
    }
  }
  private func runSynchronous(_ command: YlApplePlaybackCommand) throws {
    do { try coordinator.executeSynchronous(command) }
    catch { throw YlAppleFailureMapper.command(error) }
  }
  private func perform(sessionId: String, command: YlApplePlaybackCommand) async throws {
    try await onMain { completion in
      do {
        try self.session(sessionId)
        if case .liveEdge = command {
          guard self.committedStreamIntent != .onDemand,
            self.committedStreamIntent == .live || self.reducer.state.snapshot?.isLive == true else {
            throw NativePlayerError(category: "source", code: "source.not_live", message: "The current source is not live.")
          }
        }
        self.coordinator.execute(command) { completion($0.mapError { $0 as Error }) }
      } catch { completion(.failure(error)) }
    }
  }
  @MainActor
  private func onMain<T>(_ operation: @escaping (@escaping (Result<T, Error>) -> Void) -> Void) async throws -> T {
    do {
      return try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.main.async { operation { continuation.resume(with: $0) } }
      }
    } catch { throw YlAppleFailureMapper.command(error) }
  }
}

enum YlAppleNativeInput {
  static func policyInt(_ value: Int64?, positive: Bool, required: Bool = false) throws {
    guard let value else {
      if required { throw YlAppleFailureMapper.invalid() }
      return
    }
    guard value >= (positive ? 1 : 0), value <= Int64(Int32.max) else {
      throw YlAppleFailureMapper.invalid()
    }
  }
  static func constraints(_ value: AppleVideoConstraintsMessage) throws -> YlAppleVideoConstraints {
    try [value.maxWidth, value.maxHeight, value.maxBitrate].forEach { try policyInt($0, positive: true) }
    return YlAppleVideoConstraints(maxWidth: value.maxWidth.map(Int.init),
      maxHeight: value.maxHeight.map(Int.init), maxBitrate: value.maxBitrate.map(Int.init))
  }
  static func load(source: AppleSourceMessage, options: AppleLoadOptionsMessage,
    defaults: ApplePlayerOptionsMessage, loadRequestId: String?) throws -> YlAppleLoadRecipe {
    let limits = try constraints(options.videoConstraints)
    if let position = options.startPositionMs, position < 0 || position > Int64.max / 1000 { throw YlAppleFailureMapper.invalid() }
    let buffer = options.bufferStrategy
    try policyInt(buffer.minDurationMs, positive: false, required: buffer.kind == .bounded)
    try policyInt(buffer.maxDurationMs, positive: false, required: buffer.kind == .bounded)
    try policyInt(buffer.maxManagedBytes, positive: true, required: buffer.kind == .bounded)
    if let low = buffer.minDurationMs, let high = buffer.maxDurationMs, low > high {
      throw YlAppleFailureMapper.invalid()
    }
    if let network = source.networkPolicy {
      try policyInt(network.connectTimeoutMs, positive: true, required: network.kind == .managed)
      try policyInt(network.readTimeoutMs, positive: true, required: network.kind == .managed)
      try policyInt(network.maxRetries, positive: false, required: network.kind == .managed)
      try policyInt(network.baseRetryDelayMs, positive: false, required: network.kind == .managed)
      try policyInt(network.maxRetryDelayMs, positive: false, required: network.kind == .managed)
      try policyInt(network.maxRedirects, positive: false, required: network.kind == .managed)
      if let low = network.baseRetryDelayMs, let high = network.maxRetryDelayMs, low > high {
        throw YlAppleFailureMapper.invalid()
      }
    }
    guard !source.locator.isEmpty,
      source.locator.rangeOfCharacter(from: .controlCharacters) == nil else { throw YlAppleFailureMapper.invalid() }
    let uri: String
    switch source.kind {
    case .file:
      guard source.locator.hasPrefix("/") else { throw YlAppleFailureMapper.invalid() }
      uri = URL(fileURLWithPath: source.locator).absoluteString
    case .network:
      guard let url = URLComponents(string: source.locator),
        ["http", "https", "rtmp", "rtmps"].contains(url.scheme?.lowercased()), let host = url.host, !host.isEmpty,
        !host.contains(" "), url.user == nil, url.password == nil,
        url.port == nil || (1...65535).contains(url.port!) else { throw YlAppleFailureMapper.invalid() }
      if ["rtmp", "rtmps"].contains(url.scheme?.lowercased() ?? "") {
        _ = try YlRtmpAddress(source.locator)
      }
      uri = source.locator
    case .content: throw YlAppleFailureMapper.invalid("source.invalid")
    }
    let request = source.request
    let headers = request?.headers ?? [:]
    let credentials = request?.credentials ?? [:]
    try YlHttpHeaderAdmission.validate(headers: headers, credentials: credentials)
    let format: YlSourceFormat
    switch source.format {
    case .automatic: format = .automatic
    case .hls: format = .hls
    case .mp4: format = .mp4
    case .mov: format = .mov
    case .matroska: format = .matroska
    case .webm: format = .webm
    case .mpegTs: format = .mpegTs
    case .mpegPs: format = .mpegPs
    case .flv: format = .flv
    case .avi: format = .avi
    case .dash: format = .dash
    }
    let strategy: YlBufferGoal
    switch buffer.kind {
    case .automatic: strategy = .automatic
    case .lowLatency: strategy = .lowLatency
    case .smoothPlayback: strategy = .smoothPlayback
    case .bounded: strategy = .bounded
    }
    let decoder: YlDecoderPolicy
    switch options.decoderPolicyOverride ?? defaults.decoderPolicy {
    case .systemDefault: decoder = .systemDefault
    case .hardwarePreferred: decoder = .hardwarePreferred
    case .hardwareRequired: decoder = .hardwareRequired
    }
    let intent: YlSourceIntent
    switch source.intent {
    case .automatic: intent = .automatic
    case .onDemand: intent = .onDemand
    case .live: intent = .live
    }
    let drm = source.drm.map { YlFairPlayConfiguration(certificate: $0.certificate.data,
      contentId: $0.contentId.data, timeoutMs: $0.timeoutMs) }
    return YlAppleLoadRecipe(source: YlAppleSourceDescriptor(uri: uri,
      kind: source.kind == .file ? .file : .network, formatHint: format, intent: intent,
      headers: headers, credentials: credentials,
      networkPolicy: source.networkPolicy?.kind == .managed ? .managed : .platformDefault,
      networkConfiguration: source.networkPolicy.map { network in
        YlAppleNetworkOptions(connectTimeoutMs: network.connectTimeoutMs ?? 10_000,
          readTimeoutMs: network.readTimeoutMs ?? 15_000, maxRetries: Int(network.maxRetries ?? 3),
          baseRetryDelayMs: network.baseRetryDelayMs ?? 500,
          maxRetryDelayMs: network.maxRetryDelayMs ?? 8_000, maxRedirects: Int(network.maxRedirects ?? 5))
      },
      loadOptions: YlAppleLoadOptions(autoplay: options.autoplay,
        startPositionMs: options.startPositionMs, bufferStrategy: strategy,
        minDurationMs: buffer.minDurationMs, maxDurationMs: buffer.maxDurationMs,
        maxManagedBytes: buffer.maxManagedBytes.map(Int.init), videoConstraints: limits, decoderPolicy: decoder),
      drm: drm, loadRequestId: loadRequestId))
  }
}

extension YlApplePlayerHost {
  static func engine(_ engine: YlNativeEngine?) -> AppleEngine {
    switch engine {
    case .avPlayer: .avPlayer
    case .managedFallback: .managedFallback
    case nil: .unknown
    }
  }
  // The reducer permits one terminal failure per session. Project it once so
  // snapshots and the failure event share a diagnostic ID. Retries are separate.
  private func terminalMessage(_ error: NativePlayerError, for identity: YlAppleSessionIdentity?) -> AppleFailureMessage {
    if let cached = terminalFailure, cached.identity == identity { return cached.message }
    let message = YlAppleFailureMapper.message(error, scope: .session)
    if let identity { terminalFailure = (identity, message) }
    return message
  }

  func encode(_ state: YlAppleReducedState) -> AppleStateMessage {
    let value = state.snapshot
    let status: ApplePlaybackStatus
    if state.failure != nil { status = .failed }
    else if state.identity == nil { status = .idle }
    else {
      switch value?.status {
      case "ready": status = .ready
      case "playing": status = .playing
      case "paused": status = .paused
      case "buffering": status = .buffering
      case "completed": status = .completed
      case "error": status = .failed
      default: status = .loading
      }
    }
    var window: AppleDvrWindowMessage?
    if let start = value?.dvrStartMs, let end = value?.dvrEndMs, start >= 0, end >= start {
      window = AppleDvrWindowMessage(startMs: start, endMs: end)
    }
    return AppleStateMessage(loadRequestId: state.identity?.loadRequestId,
      sessionId: state.identity?.sessionId, revision: state.revision, sequence: state.sequence,
      status: status, timeline: AppleTimelineMessage(positionMs: max(0, value?.positionMs ?? 0),
        durationMs: value?.durationMs.map { max(0, $0) },
        bufferedPositionMs: max(0, value?.bufferedPositionMs ?? 0),
        isSeekable: value?.isSeekable ?? false, isLive: value?.isLive ?? false,
        isAtLiveEdge: value?.isLive == true ? value?.isAtLiveEdge : nil,
        liveOffsetMs: YlAppleTimeline.liveOffset(value?.liveOffsetMs), dvrWindow: window),
      geometry: value?.geometry?.message, audioTracks: value?.audioTracks.map(Self.track) ?? [],
      videoTracks: value?.videoTracks.map(Self.track) ?? [], engine: Self.engine(value?.engine),
      decoderMode: YlMetricsCollector.decoderMode(state: value),
      decoderIdentity: value?.decoderName, metrics: Self.metrics(value?.metrics ?? .init()),
      failure: state.failure.map { terminalMessage($0, for: state.identity) },
      videoSelection: AppleVideoSelectionMessage(fixedTrackId: value?.videoSelection.fixedTrackId,
        reason: value?.videoSelection.reason ?? "initial"),
      livePlayback: value?.livePlayback.map { live in
        AppleLivePlaybackStateMessage(mode: live.mode == .lowLatency ? .lowLatency : .smoothPlayback,
          switchableModes: live.switchableModes.map { $0 == .lowLatency ? .lowLatency : .smoothPlayback },
          committedRequestId: live.committedRequestId)
      })
  }
  static func track(_ value: YlNativeTrack) -> AppleTrackMessage {
    AppleTrackMessage(id: value.id, kind: value.kind == .audio ? .audio : .video,
      label: value.label, language: value.language, codec: value.codec,
      bitrate: value.bitrate.map(Int64.init), width: value.width.map(Int64.init),
      height: value.height.map(Int64.init), isSelected: value.isSelected)
  }
  static func metrics(_ value: YlNativeMetrics) -> AppleMetricsMessage {
    AppleMetricsMessage(loadToReadyMs: value.openDurationMs,
      loadToFirstFrameMs: value.firstFrameDurationMs,
      rebufferCount: value.rebufferCount.map(Int64.init), rebufferDurationMs: value.rebufferDurationMs,
      droppedVideoFrames: value.droppedVideoFrames.map(Int64.init),
      audioUnderruns: value.audioUnderruns.map(Int64.init),
      managedBufferedDurationMs: value.bufferedDurationMs,
      managedBufferedBytes: value.bufferedBytes.map(Int64.init),
      liveOffsetMs: YlAppleTimeline.liveOffset(value.liveOffsetMs), reconnectCount: value.reconnectCount.map(Int64.init),
      networkBytesReceived: value.networkBytesReceived)
  }
  func send(_ output: YlAppleReducerOutput) {
    guard attached, !disposed else { return }
    let call: () async throws -> Void
    switch output {
    case .state(let value):
      let state = encode(value)
      call = { [callbacks] in try await callbacks.onState(state: state) }
    case let .delta(meta, previous, value):
      let m = Self.metrics(value.metrics)
      let delta = AppleStateDeltaMessage(sessionId: meta.identity.sessionId,
        previousRevision: previous, revision: meta.revision, sequence: meta.sequence,
        positionMs: max(0, value.positionMs), bufferedPositionMs: max(0, value.bufferedPositionMs),
        hasIsAtLiveEdge: true, isAtLiveEdge: value.isAtLiveEdge,
        hasLiveOffsetMs: true, liveOffsetMs: YlAppleTimeline.liveOffset(value.liveOffsetMs),
        metrics: AppleMetricsDeltaMessage(hasLoadToReadyMs: true, loadToReadyMs: m.loadToReadyMs,
          hasLoadToFirstFrameMs: true, loadToFirstFrameMs: m.loadToFirstFrameMs,
          hasRebufferCount: true, rebufferCount: m.rebufferCount,
          hasRebufferDurationMs: true, rebufferDurationMs: m.rebufferDurationMs,
          hasDroppedVideoFrames: true, droppedVideoFrames: m.droppedVideoFrames,
          hasAudioUnderruns: true, audioUnderruns: m.audioUnderruns,
          hasEstimatedBitrate: false, hasManagedBufferedDurationMs: true,
          managedBufferedDurationMs: m.managedBufferedDurationMs,
          hasManagedBufferedBytes: true, managedBufferedBytes: m.managedBufferedBytes,
          hasLiveOffsetMs: true, liveOffsetMs: m.liveOffsetMs,
          hasNetworkBytesReceived: true,
          hasReconnectCount: true, reconnectCount: m.reconnectCount, networkBytesReceived: m.networkBytesReceived))
      call = { [callbacks] in try await callbacks.onStateDelta(delta: delta) }
    case .firstFrame(let m):
      let event = AppleFirstFrameMessage(sessionId: m.identity.sessionId,
        revision: m.revision, sequence: m.sequence, occurredAtMs: m.occurredAtMs)
      call = { [callbacks] in try await callbacks.onFirstFrame(event: event) }
    case let .retry(m, attempt, delay, error):
      let event = AppleRetryScheduledMessage(sessionId: m.identity.sessionId, revision: m.revision,
        sequence: m.sequence, occurredAtMs: m.occurredAtMs, retryIndex: Int64(attempt),
        delayMs: delay, failure: YlAppleFailureMapper.message(error, scope: .session))
      call = { [callbacks] in try await callbacks.onRetryScheduled(event: event) }
    case let .engineChanged(m, previous, current):
      let event = AppleEngineChangedMessage(sessionId: m.identity.sessionId,
        revision: m.revision, sequence: m.sequence, occurredAtMs: m.occurredAtMs,
        previousEngine: Self.engine(previous), engine: Self.engine(current))
      call = { [callbacks] in try await callbacks.onEngineChanged(event: event) }
    case let .failed(m, error):
      let event = ApplePlaybackFailedMessage(sessionId: m.identity.sessionId,
        revision: m.revision, sequence: m.sequence, occurredAtMs: m.occurredAtMs,
        failure: terminalMessage(error, for: m.identity))
      call = { [callbacks] in try await callbacks.onPlaybackFailed(event: event) }
    }
    outbound.enqueue(call)
  }
}

/// Distinct Pigeon callback channels share one acknowledged FIFO and deadline.
final class YlAppleOutboundQueue {
  private var pending: [() async throws -> Void] = []
  private var sending = false
  private var closed = false
  private var token: UInt64 = 0
  private var timeout: DispatchWorkItem?
  private var task: Task<Void, Never>?
  private let acknowledgementTimeout: TimeInterval
  var onFailure: (() -> Void)?
  init(acknowledgementTimeout: TimeInterval = 5) { self.acknowledgementTimeout = acknowledgementTimeout }
  func enqueue(_ call: @escaping () async throws -> Void) {
    guard !closed else { return }
    guard pending.count < 128 else { fail(); return }
    pending.append(call)
    pump()
  }
  private func pump() {
    guard !closed, !sending, !pending.isEmpty else { return }
    sending = true
    token &+= 1
    let expected = token
    let call = pending.removeFirst()
    let timer = DispatchWorkItem { [weak self] in
      guard let self, self.sending, self.token == expected else { return }
      self.fail()
    }
    timeout = timer
    DispatchQueue.main.asyncAfter(deadline: .now() + acknowledgementTimeout, execute: timer)
    task = Task { @MainActor [weak self] in
      do {
        try await call()
        guard let self, !self.closed, self.token == expected else { return }
        self.timeout?.cancel()
        self.sending = false
        self.task = nil
        self.pump()
      } catch { self?.fail() }
    }
  }
  private func fail() { guard !closed else { return }; close(); onFailure?() }
  func close() {
    guard !closed else { return }
    closed = true
    pending.removeAll()
    timeout?.cancel()
    timeout = nil
    task?.cancel()
    task = nil
  }
}

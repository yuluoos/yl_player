import yl_player_media_core
import AVFoundation
import CoreVideo
import QuartzCore
#if os(iOS)
import UIKit
#endif

enum YlAvPlayerStatePolicy {
  static func hlsRecoveryPeak(rate: Float, minimum: Double, lastLoss: TimeInterval?, now: TimeInterval) -> Double {
    guard rate > 1, YlHlsMediaProxy.recoveringVideo(lastLoss: lastLoss, now: now) else { return 0 }
    return minimum
  }

  // Give adaptive selection a short observation window before expanding
  // the speed reserve. Keep the full recovery target after a video loss.
  static func hlsOpeningTarget(_ target: Double, position: Double, rate: Float) -> Double {
    #if os(macOS)
    // Give the selected rendition half a media second of lead time.
    // At higher rates keep the longer initial observation window.
    let end = rate <= 1.5 ? 3.5 : 4.0
    #else
    let end = 4.0
    #endif
    guard rate > 1, position >= 0, position < end else { return target }
    // Reserve at least two seconds of wall time at higher playback rates.
    return min(target, max(3, 2 * Double(rate)))
  }

  // At the opening boundary, let AVPlayer re-evaluate a low start before
  // it issues the larger batch of requests. Release the bitrate advice
  // first, while there is still space to choose the next rendition.
  enum OpeningStep { case normal, finishLowRead, selectVariant }

  static func openingStep(position: Double, rate: Float, intervalMs: Int64,
                          displayed: CGSize, low: CGSize?, alternateAudio: Bool = false) -> OpeningStep {
    guard rate > 1, rate <= 1.5, intervalMs <= 250, let low, displayed == low else { return .normal }
    // Separate audio competes with the selected video during refill. Give
    // the last low read half a media second of lead and release at 4 seconds.
    if alternateAudio {
      guard (3.375..<4).contains(position) else { return .normal }
      return position < 3.625 ? .finishLowRead : .selectVariant
    }
    guard (3.875..<4.5).contains(position) else { return .normal }
    return position < 4.125 ? .finishLowRead : .selectVariant
  }

  #if os(iOS)
  static func recoveryReserve(rate: Float, position: Double, ranges: [(Double, Double)])
    -> (ahead: Double, pausePrefetch: Bool)? {
    guard rate > 1, rate <= 1.5 else { return nil }
    let ahead = YlDashAutoRecoveryPolicy.contiguousAhead(position: position, ranges: ranges)
    guard ahead > 0 else { return nil }
    return (ahead, ahead >= YlHlsMediaProxy.videoRecoveryWindow * Double(rate))
  }

  // A pause can outlast the network loss timer. Leave space for the
  // first high refill to finish before coasting on the new timeline.
  // Never enlarge the normal target or extend it across a new loss.
  static func fillingResumedHigh(start: Double?, position: Double, rate: Float, ahead: Double,
                                 target: Double) -> Bool {
    guard let start, rate > 1, rate <= 1.5, ahead > 0, ahead < target - 1 else { return false }
    let elapsed = (position - start) / Double(rate)
    return (0..<YlHlsMediaProxy.videoRecoveryWindow).contains(elapsed)
  }

  // Keep observations local to the current seek and playback timeline.
  struct FallbackRefill {
    private var observedRefill = false
    private var firstHighAt: TimeInterval?
    var sawHigh: Bool { firstHighAt != nil }
    private var coasting = false
    private var releasedLoss: TimeInterval?

    // The low cap protects the first retry. Once low is on screen
    // and has refilled, leaving the cap set can let the fallback run
    // to the end of the asset. Release only that loss, without changing
    // the retry or alternate-audio windows. Never force a rendition.
    mutating func releasePeak(loss: TimeInterval?, low: Bool, rate: Float,
                              ahead: Double, now: TimeInterval) -> Bool {
      guard !resumingHigh, sawHigh, low, let loss, loss != releasedLoss,
            rate > 1, rate <= 1.5, ahead.isFinite, ahead >= 2 * Double(rate),
            (2..<YlHlsMediaProxy.videoRecoveryWindow).contains(now - loss) else { return false }
      releasedLoss = loss
      return true
    }

    func peakLoss(_ loss: TimeInterval?) -> TimeInterval? {
      loss == releasedLoss ? nil : loss
    }

    private let resumingHigh: Bool
    private let rebuildWindow: TimeInterval
    private let rebuildUntil: TimeInterval
    private var openingCoast: TimeInterval?
    private var openingDrained = false

    init(resumingHigh: Bool = false, rebuildWindow: TimeInterval = 0, rebuildUntil: TimeInterval = 0) {
      self.resumingHigh = resumingHigh
      self.rebuildWindow = rebuildWindow
      self.rebuildUntil = rebuildUntil
    }

    // A replacement item has no playable reserve yet. A large first
    // batch lets alternate audio run far ahead of the stalled video.
    // Restore normal headroom after the first high read has had time to
    // finish, or at the original deadline even if high never appears.
    func initialResumeLimit(rate: Float, now: TimeInterval) -> Double? {
      guard resumingHigh, rate > 1, rate <= 1.5, now < rebuildUntil,
            firstHighAt.map({ (0..<2).contains(now - $0) }) ?? true else { return nil }
      return YlHlsMediaProxy.videoRecoveryWindow * Double(rate)
    }

    func canResumeRefill(rate: Float, now: TimeInterval, reason: AVPlayer.WaitingReason?,
                         position: Double, ranges: [(Double, Double)]) -> Bool {
      guard resumingHigh, now < rebuildUntil, rate > 1, rate <= 1.5,
            reason == .toMinimizeStalls else { return false }
      let ahead = YlDashAutoRecoveryPolicy.contiguousAhead(position: position, ranges: ranges)
      // Once a playing tick confirms the new timeline, keep two
      // seconds for a transfer plus half a second for observation lag.
      // Before that, keep the original three-second reserve.
      return ahead >= (observedRefill ? 2.5 : 3) * Double(rate)
    }

    // Let the first high picture and its next request through. Only
    // then can a deep opening batch cover the retry window, another
    // segment and the audio competing for the same connection.
    mutating func drainOpening(position: Double, rate: Float, ahead: Double,
                               now: TimeInterval) -> Bool {
      let window = YlHlsMediaProxy.videoRecoveryWindow
      guard !resumingHigh, !openingDrained, let firstHighAt,
            (0.5..<window).contains(now - firstHighAt), rate > 1, rate <= 1.5,
            ahead.isFinite, (0..<(2 * window)).contains(position / Double(rate)) else { return false }
      let seconds = ahead / Double(rate)
      if openingCoast == nil {
        guard seconds >= window + 4 else { return false }
        openingCoast = now
      } else if seconds < window + 2.5 {
        openingDrained = true
        return false
      }
      return true
    }

    func pausedAfterOpening(now: TimeInterval, elapsed: TimeInterval) -> Bool {
      let window = YlHlsMediaProxy.videoRecoveryWindow
      guard let openingCoast, elapsed >= window else { return false }
      return (0..<(2 * window)).contains(now - elapsed - openingCoast)
    }

    // The first high picture can precede admission of the next GET
    // by one tick. Cutting the target there can leave both tracks idle
    // for several seconds. Keep normal refill through the first two
    // position updates, without repeating the grace on later switches.
    func allowsFastLimit(high: Bool, now: TimeInterval) -> Bool {
      guard high else { return true }
      guard let firstHighAt else { return false }
      // On a fresh timeline, several fast reads are needed to rebuild
      // the lost reserve. A quiet link at suspension says nothing about
      // how much of the previous high batch the new item can play.
      // After a deep batch was left behind on the retiring item,
      // cutting the target a second time can idle video through the
      // next bandwidth change. Preserve the normal read window.
      let grace = resumingHigh ? max(YlHlsMediaProxy.videoRecoveryWindow, rebuildWindow) : 0.5
      return now - firstHighAt >= grace
    }

    // Preserve the first transfer and normal startup. After a loss,
    // a deep opening batch can already cover the retry window. Avoid
    // requesting another batch until the margin drains or the high
    // rendition has been playing for one recovery window.
    func canCoastAfterLoss(recoveringHigh: Bool, now: TimeInterval, rate: Float, ahead: Double) -> Bool {
      let window = YlHlsMediaProxy.videoRecoveryWindow
      guard recoveringHigh, !resumingHigh, let firstHighAt, (0.5..<window).contains(now - firstHighAt),
            rate > 1, rate <= 1.5, ahead.isFinite else { return false }
      return ahead >= (window + 2) * Double(rate)
    }

    mutating func target(high: Bool, low: Bool, rate: Float, ahead: Double,
                         now: TimeInterval, refillingUpgrade: Bool = false) -> Double? {
      if resumingHigh && now < rebuildUntil && (high || low) { observedRefill = true }
      if high && !sawHigh { firstHighAt = now }
      // A replacement after a high pause may start on low. The old
      // picture already proves this is a fallback. Waiting for high
      // on the new item can let low fetch to the end of the asset.
      let returningHigh = resumingHigh && rebuildWindow > 0
      // A confirmed fast switch should finish its normal refill, even
      // while the player is displaying the low frames ahead of it.
      guard sawHigh || returningHigh, !high, low, !(sawHigh && refillingUpgrade),
            rate > 1, rate <= 1.5, ahead.isFinite else {
        coasting = false
        return nil
      }
      let seconds = ahead / Double(rate)
      // Stop a large burst at eight playable seconds. Release *above*
      // the reduced target, so AVPlayer can measure several consecutive
      // transfers instead of topping up one segment at a time.
      let window = YlHlsMediaProxy.videoRecoveryWindow
      coasting = seconds >= (coasting ? window : window + 2)
      return coasting ? (window - 1) * Double(rate) : nil
    }
  }

  // An app can remain inactive under Control Center or return to the
  // foreground without becoming active immediately. Only coast on the
  // way out, for one second, with a full recovery window in reserve.
  static func leavingForegroundTarget(_ target: Double, ahead: Double, rate: Float,
                                      sinceActive: TimeInterval) -> Double {
    let window = YlHlsMediaProxy.videoRecoveryWindow
    guard (0..<1).contains(sinceActive), rate > 1, rate <= 1.5, ahead.isFinite,
          ahead >= window * Double(rate) else { return target }
    return min(target, (window - 1) * Double(rate))
  }
  #endif

  // Let quality recover on the normal schedule. With separate audio,
  // avoid a simultaneous refill burst for one more recovery window.
  static func limitAudioRefill(rate: Float, lastLoss: TimeInterval?, now: TimeInterval) -> Bool {
    guard rate > 1, rate <= 1.5, let lastLoss else { return false }
    return (0..<YlHlsMediaProxy.audioRecoveryWindow).contains(now - lastLoss)
  }

  // The normal refill cycle leaves a one-second margin for segment
  // boundaries. Recovery takes precedence over the steady-state targets.
  static func hlsRefillTarget(high: Double, minimum: Double, current: Double, ahead: Double,
                              recovering: Bool = false, limitAlternateAudio: Bool = false,
                              highWithAudio: Bool = false, slowHighRead: Bool = false,
                              readWindow: Double = 0, refillingUpgrade: Bool = false) -> Double {
    let low = max(minimum, high * 2 / 3)
    // While recovering at modest playback rates, keep separate audio
    // from prefetching too far ahead of the interrupted video. Keep the
    // configured reserve, and the larger speed margin at higher rates.
    if limitAlternateAudio { return min(high, minimum) }
    if recovering { return min(high, low) }
    // The high transfer is ahead of the displayed low frames. Keep the
    // normal read window plus its one-second boundary margin until the
    // picture catches up or the recent high transfer is no longer fast.
    if refillingUpgrade { return min(PlayerConfiguration.smoothBufferSeconds, high + 1) }
    if highWithAudio {
      let threshold = high * 5 / 6
      // Leave room for both tracks to restart together. With three
      // seconds above the normal low watermark, coast for two, then
      // give audio an extra second of headroom during the video refill.
      let wide = threshold - low >= 3
      let coast = threshold - (wide ? 2 : 1)
      let step = threshold + (wide ? 1 : 0)
      if slowHighRead, minimum > 0 {
        // Keep audio filling alongside a slow response when the
        // intermediate target is still backed by enough playable media.
        if wide, current == step, ahead > coast { return step }
        return min(high, minimum)
      }
      if coast >= minimum, step < high {
        let release = max(minimum, coast - 1)
        // After a slower completion, refill as the normal read window
        // runs out. Never start a new cycle above the entry threshold.
        if wide, current == coast, ahead > coast, ahead <= min(readWindow, threshold - 0.5) { return step }
        // A segment already in flight can finish just after the first
        // high frame. Keep coasting through that overshoot, but preserve
        // the normal one-second margin near the full target.
        if wide, current == coast, ahead > coast, ahead < high - 1 { return coast }
        if ahead >= threshold + 1 || (current == step && ahead > release) { return step }
        // A segment can finish between position updates. Allow two
        // quarter-second ticks of drift on entry from full refill, but
        // leave the read in progress when the reserve is a segment short.
        let entry = wide && current == high ? threshold - 0.5 : threshold
        if ahead >= entry || (current == coast && ahead > coast) { return coast }
        return current == coast && ahead > release ? step : high
      }
    }
    guard low < high - 1 else { return high }
    return ahead >= high - 1 || (current == low && ahead > low) ? low : high
  }

  static func status(
    wantsToPlay: Bool,
    itemReady: Bool,
    rate: Float,
    waiting: Bool
  ) -> String {
    guard itemReady else { return "opening" }
    guard wantsToPlay else { return "paused" }
    return rate > 0 && !waiting ? "playing" : "buffering"
  }
}

final class YlAvPlayerStallWatchdog {
  typealias Scheduler = (TimeInterval, @escaping () -> Void) -> Void

  private enum Phase: String {
    case firstFrame
    case rebuffer
  }

  private let schedule: Scheduler
  private var generation: UInt64 = 0
  private var armedPhase: Phase?

  init(_ schedule: @escaping Scheduler = { delay, action in
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: action)
  }) {
    self.schedule = schedule
  }

  func update(
    active: Bool,
    wantsToPlay: Bool,
    hasCurrentItem: Bool,
    timeControlStatus: AVPlayer.TimeControlStatus,
    playbackStatus: String,
    firstFrameSent: Bool,
    timeoutMs: Int64,
    waitingReason: String?,
    onTimeout: @escaping (NativePlayerError) -> Void
  ) {
    guard active, wantsToPlay, hasCurrentItem,
          playbackStatus != "completed", playbackStatus != "error" else {
      cancel()
      return
    }

    let phase: Phase
    let code: String
    let message: String
    if !firstFrameSent {
      phase = .firstFrame
      code = "avplayer.first_frame_timeout"
      message = "AVPlayer did not render the first frame before the read timeout."
    } else if timeControlStatus != .playing {
      // AVPlayer can pause internally while playback is still requested.
      phase = .rebuffer
      code = "avplayer.stall_timeout"
      message = "AVPlayer remained stalled beyond the read timeout."
    } else {
      cancel()
      return
    }
    guard armedPhase != phase else { return }

    generation &+= 1
    let scheduledGeneration = generation
    armedPhase = phase

    let timeout = max(0, timeoutMs)
    let reason = waitingReason?.isEmpty == false ? waitingReason ?? "none" : "none"
    let error = NativePlayerError(
      category: "network",
      code: code,
      message: message,
      diagnostic: "AVPlayer(phase=\(phase.rawValue), timeoutMs=\(timeout), waitingReason=\(reason))"
    )
    schedule(TimeInterval(timeout) / 1_000) { [weak self] in
      guard let self, self.generation == scheduledGeneration else { return }
      self.armedPhase = nil
      onTimeout(error)
    }
  }

  func cancel() {
    generation &+= 1
    armedPhase = nil
  }
}

final class YlAvPlayerBackend: NSObject, YlPlaybackBackend {
  private struct StagedHls {
    let source: YlAppleSourceDescriptor
    let prepared: YlPreparedHlsAsset
    let resume: Bool
  }

  let playerId: Int64
  var textureId: Int64 { services.textureOutput.textureId }
  var isActive: Bool { active }

  private let services: YlPlatformServices
  private let configuration: PlayerConfiguration
  private final class CallbackBinding {
    let emit: (YlNativeBackendCallback) -> Void
    init(_ emit: @escaping (YlNativeBackendCallback) -> Void) { self.emit = emit }
  }
  private var callbackBinding: CallbackBinding
  #if DEBUG && YL_BOUND_AV
  private var boundAudio: YlBoundAvPlayerAudio?
  #endif
  private let player: AVPlayer
  private let notificationCenter: NotificationCenter
  #if os(iOS)
  private var audioRouteObserver: NSObjectProtocol?
  private var liveStallObserver: NSObjectProtocol?
  private var liveInterruptionObserver: NSObjectProtocol?
  private var liveRefillObservation: NSKeyValueObservation?
  #endif
  var onAirPlayChanged: (() -> Void)?
  private var airPlayObservation: NSKeyValueObservation?
  var airPlayEnabled: Bool { !disposed && !stopped && lastSource?.airPlay == true }
  var airPlayActive: Bool { airPlayEnabled && active && player.isExternalPlaybackActive }
  var airPlayPlayer: AVPlayer { player }
  private final class FramePolicy {
    let output: AVPlayerItemVideoOutput
    let generation: UInt64
    let constraints: YlAppleVideoConstraints
    var rotation: Int
    var blocked = false
    var awaitingResumeSeek = false
    var seekRevision: UInt64 = 0
    var measuredGeometry: YlVideoGeometry? = nil
    var fixedTrack: YlNativeTrack?
    var catalog: YlDashVideoCatalog?
    init(output: AVPlayerItemVideoOutput, generation: UInt64,
      constraints: YlAppleVideoConstraints, rotation: Int) {
      self.output = output; self.generation = generation
      self.constraints = constraints; self.rotation = rotation
    }
  }
  private let framePolicyLock = NSLock()
  private var framePolicy: FramePolicy?
  private var userSeekRevision: UInt64 = 0
  private let makePlayerItem: (AVURLAsset) -> AVPlayerItem
  private let makeVideoOutput: ([String: Any]) -> AVPlayerItemVideoOutput
  private let errorLogCollector = YlAvPlayerErrorLogCollector()
  private var videoOutput = AVPlayerItemVideoOutput(
    pixelBufferAttributes: [
      kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
      kCVPixelBufferIOSurfacePropertiesKey as String: [:],
    ]
  )
  private var videoOutputConfigured = true
  private var videoOutputPixelFormat = kCVPixelFormatType_32BGRA
  private var displayLink: (any YlDisplayDriving)?
  private var periodicObserver: Any?
  private var itemStatusObservation: NSKeyValueObservation?
  private var liveWindowObservation: NSKeyValueObservation?
  private var timeControlObservation: NSKeyValueObservation?
  private var endObserver: NSObjectProtocol?
  private var failedObserver: NSObjectProtocol?
  private var audioOptions: [String: AVMediaSelectionOption] = [:]
  private var audioIdentityRegistry = YlAudioSelectionIdentityRegistry()
  private var dashAudioCatalog: [YlNativeTrack]?
  private var audioTracks: [YlNativeTrack] = []
  private var videoTracks: [YlNativeTrack] = []
  private var dashVideoCatalog: YlDashVideoCatalog?
  private(set) var videoSelection = YlNativeVideoSelection()
  private var automaticDashCandidate: YlPreparedHlsAsset?
  private var confirmedDashPositionUs: Int64 = 0
  private var unconfirmedFixedLanding = false
  private var fixedRecoveryDeadline: DispatchWorkItem?
  var onDashRecoveryInvalidated: (() -> Void)?
  var onAutomaticFallback: (() -> Void)?
  var confirmedVideoTracks: [YlNativeTrack] {
    dashVideoCatalog?.tracks(at: confirmedPositionUs()) ?? []
  }
  private func confirmedPositionUs() -> Int64 {
    if pendingRuntimeResume != nil || (videoSelection.fixedTrackId != nil && (pendingUserSeek != nil || unconfirmedFixedLanding)) {
      return confirmedDashPositionUs
    }
    return active ? (microseconds(player.currentTime()) ?? confirmedDashPositionUs) : confirmedDashPositionUs
  }
  func acceptVideoSelection(_ selection: YlNativeVideoSelection) {
    videoSelection = selection
    emitState()
  }
  private var videoGeometry: YlVideoGeometry?
  private var audioGroup: AVMediaSelectionGroup?
  private var metadataTask: Task<Void, Never>?
  private var automaticLiveCatchUpAllowed = true
  private var lastLiveCatchUpSeek: TimeInterval?
  private var livePausedAt: TimeInterval?
  private var liveCatchUpRate = false
  private var liveMode: YlNativeLiveMode?
  private var liveModeRequestId: Int64?
  private var effectiveConfiguration: PlayerConfiguration {
    var result = configuration.forLoad(lastSource)
    if let liveMode { result = result.forLiveMode(liveMode) }
    return result
  }
  private func livePlaybackState(_ live: Bool) -> YlNativeLivePlayback? {
    // A new HLS item has no duration yet. Do not latch the live buffer
    // policy for an automatic VOD while AVFoundation reads its playlist.
    guard live, let source = lastSource, source.intent != .onDemand,
          source.isLive || player.currentItem?.status == .readyToPlay,
          source.loadOptions?.bufferStrategy != .bounded,
          source.drm == nil, let url = source.url,
          YlEngineRouter.resolvedFormat(source, url: url) == .hls, dashVideoCatalog == nil else { return nil }
    if liveMode == nil {
      liveMode = source.loadOptions?.bufferStrategy == .lowLatency ? .lowLatency : .smoothPlayback
      applyLiveBufferPolicy()
    }
    return YlNativeLivePlayback(mode: liveMode!, switchableModes: [.smoothPlayback, .lowLatency],
      committedRequestId: liveModeRequestId)
  }
  private func applyLiveBufferPolicy() {
    let policy = effectiveConfiguration
    player.currentItem?.preferredForwardBufferDuration = policy.preferredForwardBufferDuration
    player.automaticallyWaitsToMinimizeStalling = policy.bufferMode != "lowLatency"
    if liveCatchUpRate, player.rate != 0 { player.rate = desiredRate }
    liveCatchUpRate = false
  }
  func setLivePlaybackMode(_ mode: YlNativeLiveMode, requestId: Int64) throws -> YlNativeLivePlayback {
    try checkAlive()
    guard isActive, !stopped, currentError == nil,
          livePlaybackState(sourceIsLive || isIndefinite(player.currentItem?.duration)) != nil else {
      throw YlNativeLivePlayback.unsupported
    }
    #if os(iOS)
    let restoreWaiting = liveMode == .lowLatency && mode == .smoothPlayback
    #endif
    liveMode = mode
    lastSource?.loadOptions?.bufferStrategy = mode == .lowLatency ? .lowLatency : .smoothPlayback
    lastSource?.livePlaybackRequestId = requestId
    liveModeRequestId = requestId
    applyLiveBufferPolicy()
    #if os(iOS)
    // Disabling automatic waiting can leave AVPlayer paused at an underrun.
    // Enabling it again does not restore the requested rate. Resume preroll
    // only for a confirmed stall, retaining its original timeout and KVO.
    if restoreWaiting, let item = player.currentItem,
       canRecoverLiveStall(item, generation: itemGeneration), player.timeControlStatus == .paused {
      try? startOutput()
    }
    #endif
    return YlNativeLivePlayback(mode: mode, switchableModes: [.smoothPlayback, .lowLatency], committedRequestId: requestId)
  }
  private var sourceIsLive = false
  private var status = "idle"
  private var stopped = false
  private var resetting = false
  private var disposed = false
  #if os(iOS)
  private var lastActiveRefill: TimeInterval?
  private var resumedHighStart: Double?
  private var fallbackRefill = YlAvPlayerStatePolicy.FallbackRefill()
  private var vodInterruptionObserver: NSObjectProtocol?
  private var vodDepartureObserver: NSObjectProtocol?
  private var vodInterrupted = false
  private var vodPauseCheck: UUID?
  private var vodRefillObservation: NSKeyValueObservation?
  private var vodRestartPosition: Double?
  #endif
  private var firstFrameSent = false
  private var recoveryOutputWindow = YlDashPublishedOutputWindow()
  private var recoveryOutputIntent: UInt64?
  private var recoveryOutputCredential: UInt64?
  private var playRequested = false
  // AVPlayer rate observations may arrive after pause/item retirement. Native
  // output cannot recreate playback intent once this backend is inactive.
  var playbackIntent: Bool { playRequested || (active && player.rate > 0) }
  var requiresExternalRollbackActivation: Bool {
    guard services.compatibility.retainsReplacementHls == false || videoSelection.fixedTrackId != nil,
          let source = lastSource else { return false }
    return [YlAppleSourceRoute.headeredHls, .dashHls].contains(YlSourceRouter.route(source))
  }
  private var desiredRate: Float = 1
  private var openStartedAt: CFTimeInterval?
  private var openDurationMs: Int64?
  private var firstFrameDurationMs: Int64?
  private var metricsCollector = YlMetricsCollector()
  private var awaitingReconnectFrame: UInt64?
  private var hasBeenReady = false
  private var currentError: NativePlayerError?
  private let failureGate = YlAvPlayerFailureGate()
  private let stallWatchdog = YlAvPlayerStallWatchdog()
  private let videoProgressProbe = YlAvPlayerVideoProgressProbe()
  private var active = false
  private var lastSource: YlAppleSourceDescriptor?
  private var savedPositionMs: Int64 = 0
  private var savedPositionUs: Int64 = 0
  #if DEBUG
  var diagnosticProxySnapshot: [String: Double] { hlsResourceLoader?.diagnosticProxySnapshot ?? [:] }
  var diagnosticResumeSeekPending: Bool { pendingRuntimeResume != nil }
  #endif
  private var pendingRuntimeResume: (id: UUID, positionUs: Int64)?
  private let scheduleRuntimeResumeTimeout: YlAvPlayerStallWatchdog.Scheduler
  // Only replacement consumes this intent; ordinary publication uses the clock.
  private var pendingUserSeek: (id: UUID, generation: UInt64, positionUs: Int64)?
  private var itemGeneration: UInt64 = 0
  private var channelGeneration = YlBackendGeneration.next()
  private var qualityConstraint = YlAppleVideoConstraints.unconstrained
  private var selectedAudioTrackId: String?
  private var resumeAtLiveEdge = false
  private var hlsResourceLoader: YlHlsResourceLoader?
  private var stagedHls: StagedHls?
  // iOS retains actual source ownership only across the synchronous slot transaction.
  private var replacementHls: (asset: AVURLAsset, loader: YlHlsResourceLoader, shouldPlay: Bool)?
  private var liveReconnectController: YlLiveReconnectController
  private var pendingLiveReconnect: DispatchWorkItem?

  init(
    playerId: Int64,
    services: YlPlatformServices,
    configuration: PlayerConfiguration,
    player: AVPlayer = AVPlayer(),
    notificationCenter: NotificationCenter = .default,
    makePlayerItem: @escaping (AVURLAsset) -> AVPlayerItem = { AVPlayerItem(asset: $0) },
    makeVideoOutput: @escaping ([String: Any]) -> AVPlayerItemVideoOutput = { AVPlayerItemVideoOutput(pixelBufferAttributes: $0) },
    scheduleRuntimeResumeTimeout: @escaping YlAvPlayerStallWatchdog.Scheduler = { delay, action in
      DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: action)
    },
    emit: @escaping (YlNativeBackendCallback) -> Void
  ) {
    self.playerId = playerId
    self.services = services
    self.player = player
    self.notificationCenter = notificationCenter
    self.makePlayerItem = makePlayerItem
    self.makeVideoOutput = makeVideoOutput
    self.scheduleRuntimeResumeTimeout = scheduleRuntimeResumeTimeout
    self.liveReconnectController = YlLiveReconnectController(configuration: configuration.network)
    self.configuration = configuration
    self.callbackBinding = CallbackBinding(emit)
    super.init()

    player.allowsExternalPlayback = false
    airPlayObservation = player.observe(\.isExternalPlaybackActive, options: [.new]) { [weak self] _, _ in
      DispatchQueue.main.async {
        guard let self, !self.disposed else { return }
        self.videoProgressProbe.reset()
        self.refreshStallWatchdog()
        self.onAirPlayChanged?()
      }
    }
    player.automaticallyWaitsToMinimizeStalling = configuration.bufferMode != "lowLatency"
    installCallbackObservers()
  }

  /// Rebind permanent observers with an immutable authority captured before delivery.
  /// Retired periodic/display/observation closures cannot relabel queued old work.
  func bindCallbacks(_ emit: @escaping (YlNativeBackendCallback) -> Void) {
    videoProgressProbe.reset()
    callbackBinding = CallbackBinding(emit)
    timeControlObservation?.invalidate()
    removeAudioRouteObserver()
    if let periodicObserver { player.removeTimeObserver(periodicObserver) }
    periodicObserver = nil
    displayLink?.invalidate()
    installCallbackObservers()
    displayLink?.isPaused = !active
  }

  private func installCallbackObservers() {
    let binding = callbackBinding
    #if os(iOS)
    // A full GET can start between resigning active and the next
    // periodic callback. Signal departure before that admission. The
    // ordinary activity sample still releases a transient interruption.
    vodDepartureObserver = notificationCenter.addObserver(forName: UIApplication.willResignActiveNotification,
      object: nil, queue: .main) { [weak self] _ in
        guard let self, self.callbackBinding === binding, self.playRequested,
              self.player.timeControlStatus == .playing, !self.player.isExternalPlaybackActive,
              self.player.audiovisualBackgroundPlaybackPolicy == .automatic,
              let item = self.reusableVodItem, self.automaticHighVideo(size: item.presentationSize),
              self.effectiveConfiguration.bufferMode == "automatic",
              self.effectiveConfiguration.maxBufferBytes == nil, self.lastSource?.loadOptions?.bufferStrategy != .bounded,
              let loader = self.hlsResourceLoader, loader.hasAlternateAudio,
              loader.openingVideoSize == nil else { return }
        let ahead = YlDashAutoRecoveryPolicy.contiguousAhead(position: item.currentTime().seconds,
          ranges: item.loadedTimeRanges.map {
            ($0.timeRangeValue.start.seconds, CMTimeRangeGetEnd($0.timeRangeValue).seconds)
          })
        _ = loader.noteHighReserve(seconds: ahead / Double(self.desiredRate), leaving: true)
      }
    // App-managed audio can receive an interruption without an explicit
    // pause command. Only a subsequent play request may lift that veto.
    vodInterruptionObserver = notificationCenter.addObserver(forName: AVAudioSession.interruptionNotification,
      object: nil, queue: .main) { [weak self] notification in
        guard let self, self.callbackBinding === binding else { return }
        // The end of a background interruption can arrive after play()
        // has renewed intent. It neither begins an interruption nor
        // authorizes resuming one that is still awaiting a play command.
        let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
        if raw == AVAudioSession.InterruptionType.ended.rawValue { return }
        self.vodInterrupted = true
        self.vodRefillObservation = nil
        self.vodPauseCheck = nil
      }
    // AVPlayer pauses on route removal even when the app owns AVAudioSession.
    // Mirror that privacy pause into transport intent; it is not a network stall.
    audioRouteObserver = notificationCenter.addObserver(forName: AVAudioSession.routeChangeNotification,
      object: nil, queue: .main) { [weak self] notification in
        guard let self, self.callbackBinding === binding,
          let raw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
          AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable,
          self.active, !self.disposed, !self.stopped,
          self.status != "completed", self.status != "error",
          self.playRequested || self.player.rate > 0 else { return }
        self.recordPlaybackDiagnostic(event: "audioRouteLoss")
        try? self.pause()
        self.status = "paused"
        self.emitState()
      }
    #endif
    timeControlObservation = player.observe(\.timeControlStatus, options: [.new]) {
      [weak self] _, _ in
      guard let self, self.callbackBinding === binding else { return }
      let generation = self.itemGeneration
      DispatchQueue.main.async { [weak self] in
        guard let self, self.callbackBinding === binding, self.itemGeneration == generation, !self.stopped else { return }
        self.handleTimeControlChange()
      }
    }
    periodicObserver = player.addPeriodicTimeObserver(
      forInterval: CMTime(
        milliseconds: configuration.positionEventIntervalMs,
        preferredTimescale: 1_000
      ),
      queue: .main
    ) { [weak self] _ in
      guard let self, self.callbackBinding === binding else { return }
      if self.firstFrameSent, self.desiredRate > 1, let item = self.player.currentItem,
         self.isAdaptiveHls, self.playRequested, self.player.timeControlStatus == .playing {
        self.updateForwardBuffer(item, checkAhead: true)
      }
      self.emitStateDelta()
    }
    let link = services.makeDisplayDriver { [weak self] in
      guard let self, self.callbackBinding === binding else { return }
      self.displayLinkTick()
    }
    link.isPaused = true
    displayLink = link
  }

  private func removeAudioRouteObserver() {
    #if os(iOS)
    if let observer = audioRouteObserver { notificationCenter.removeObserver(observer) }
    audioRouteObserver = nil
    if let observer = vodInterruptionObserver { notificationCenter.removeObserver(observer) }
    vodInterruptionObserver = nil
    if let observer = vodDepartureObserver { notificationCenter.removeObserver(observer) }
    vodDepartureObserver = nil
    vodPauseCheck = nil
    #endif
  }

  private func checkAlive() throws {
    guard !disposed else {
      throw NativePlayerError(category: "resource", code: "\(YlApplePlatform.current.rawValue).player_disposed",
        message: "The Apple player has been disposed.")
    }
  }
  var beforeAudioOutput: () throws -> Void = {}

  private func startOutput() throws {
    try beforeAudioOutput()
    #if os(iOS)
    hlsResourceLoader?.setHighPrefetchPaused(false)
    #endif
    if let item = player.currentItem { updateHlsRecovery(item) }
    let mode = effectiveConfiguration.bufferMode
    let localAutomatic = services.platform == .ios && lastSource?.kind == .file && mode == "automatic"
    if hlsResourceLoader == nil && (mode == "stable" || localAutomatic) {
      // Setting rate lets AVPlayer finish preroll, including audio queue startup.
      player.rate = desiredRate
    } else {
      player.playImmediately(atRate: desiredRate)
    }
  }

  func play() throws {
    try checkAlive(); guard !stopped else { return }
    let window = player.currentItem?.seekableTimeRanges.last?.timeRangeValue
    if active, pendingLiveReconnect == nil, pendingUserSeek == nil,
       let source = lastSource,
       YlAvPlayerRecoveryPolicy.isDirectLiveHls(source, usesResourceLoader: hlsResourceLoader != nil),
       YlLiveResumePolicy.requiresHlsRefresh(lowLatency: liveMode == .lowLatency,
         live: sourceIsLive, pausedAt: livePausedAt, now: CACurrentMediaTime(),
         automaticEdgeAllowed: automaticLiveCatchUpAllowed, requestedRate: desiredRate,
         positionMs: milliseconds(player.currentTime()),
         startMs: window.flatMap { milliseconds($0.start) },
         endMs: window.flatMap { milliseconds(CMTimeRangeGetEnd($0)) }) {
      let exhausted = NativePlayerError(category: "network", code: "network.retry_exhausted",
        message: "Live reconnect attempts were exhausted.")
      guard liveReconnectController.canRetry else { throw exhausted }
      try beforeAudioOutput()
      let previousIntent = playRequested
      playRequested = true
      guard scheduleLiveReconnect(source: source, retainingAttempt: true) else {
        playRequested = previousIntent
        throw exhausted
      }
      livePausedAt = nil
      return
    }
    try startOutput()
    #if os(iOS)
    vodInterrupted = false
    vodPauseCheck = nil
    if !playRequested { vodRestartPosition = nil }
    #endif
    livePausedAt = nil
    playRequested = true
    status = services.platform == .ios
      ? (player.timeControlStatus == .playing ? "playing" : "buffering")
      : YlAvPlayerStatePolicy.status(wantsToPlay: true,
        itemReady: player.currentItem?.status == .readyToPlay, rate: player.rate,
        waiting: player.timeControlStatus == .waitingToPlayAtSpecifiedRate)
    emitState()
    refreshStallWatchdog()
  }
  func pause() throws {
    onDashRecoveryInvalidated?()
    try checkAlive(); guard !stopped else { return }
    if playRequested { livePausedAt = CACurrentMediaTime() }
    playRequested = false
    #if os(iOS)
    vodRefillObservation = nil
    liveRefillObservation = nil
    vodPauseCheck = nil
    lastActiveRefill = nil
    #endif
    videoProgressProbe.reset()
    stallWatchdog.cancel()
    player.pause()
  }
  func seek(toMs milliseconds: Int64, cancellationToken: YlOpenCancellationToken? = nil) throws {
    onDashRecoveryInvalidated?()
    try checkAlive(); guard !stopped else { return }
    try cancellationToken?.throwIfCancelled()
    automaticLiveCatchUpAllowed = YlLiveCatchUpPolicy.endAutomaticCatchUp(
      requestedRate: desiredRate, playing: active && playRequested && player.rate != 0) { player.rate = $0 }
    liveCatchUpRate = false
    videoProgressProbe.reset()
    resumeAtLiveEdge = false
    if active {
      let generation = itemGeneration
      let binding = callbackBinding
      fixedRecoveryDeadline?.cancel(); fixedRecoveryDeadline = nil
      let seekId = UUID()
      let targetUs = Self.microsecondsFromMilliseconds(milliseconds)
      if videoSelection.fixedTrackId != nil { confirmedDashPositionUs = confirmedPositionUs() }
      #if os(iOS)
      vodPauseCheck = nil
      vodRestartPosition = nil
      vodRefillObservation = nil
      hlsResourceLoader?.discardPlaybackBuffer()
      hlsResourceLoader?.setHighPrefetchPaused(false)
      resumedHighStart = nil
      fallbackRefill = .init()
      #endif
      userSeekRevision &+= 1
      pendingUserSeek = (seekId, generation, targetUs)
      unconfirmedFixedLanding = videoSelection.fixedTrackId != nil
      refreshFramePolicy()
      let resumeId = pendingRuntimeResume.map { _ in seekId }
      if let resumeId {
        pendingRuntimeResume = (resumeId, targetUs)
        armRuntimeResumeTimeout()
      }
      #if DEBUG && YL_BOUND_AV
      boundAudio?.install(targetUs: targetUs)
      #endif
      player.seek(to: CMTime(milliseconds: milliseconds, preferredTimescale: 1_000),
        toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
          DispatchQueue.main.async {
            guard let self, self.itemGeneration == generation, self.callbackBinding === binding,
                  self.active, !self.stopped, self.pendingUserSeek?.id == seekId else { return }
            if !finished, let resumeId, self.pendingRuntimeResume?.id == resumeId,
               self.videoSelection.fixedTrackId == nil {
              self.failRuntimeResume()
              return
            }
            self.pendingUserSeek = nil
            if finished {
              self.unconfirmedFixedLanding = false
              self.confirmedDashPositionUs = microseconds(self.player.currentTime()) ?? self.confirmedDashPositionUs
              // Completion belongs to the old end position. AVPlayer remains
              // paused after a paused seek and may emit no time-control change,
              // so publish the successful interior landing explicitly. Preserve
              // EOF for a seek to the end and never restart paused output.
              if self.status == "completed", !self.playRequested,
                 let landed = microseconds(self.player.currentTime()),
                 let duration = microseconds(self.player.currentItem?.duration),
                 landed < duration {
                self.status = "paused"
              }
            } else if self.videoSelection.fixedTrackId != nil { self.unconfirmedFixedLanding = true }
            if let resumeId, self.pendingRuntimeResume?.id == resumeId {
              self.pendingRuntimeResume = nil
              self.refreshFramePolicy()
              self.refreshStallWatchdog()
            }
            self.refreshFramePolicy()
            // A cancelled fixed seek has no landing authority. Keep its last
            // coherent catalog and gate output until a guarded landing succeeds.
            if finished || self.videoSelection.fixedTrackId == nil { self.emitState() }
            else { self.recoverFixedLanding() }
          }
        }
    } else {
      savedPositionMs = max(0, milliseconds)
      savedPositionUs = Self.microsecondsFromMilliseconds(savedPositionMs)
      emitState()
    }
  }
  /// One recovery attempt owns an item generation and a seek UUID. A cancelled
  /// landing must neither manufacture PD-01 nor leave output gated indefinitely.
  private func recoverFixedLanding() {
    guard active, !stopped, let fixedId = videoSelection.fixedTrackId else { return }
    let generation = itemGeneration, seekId = UUID(), binding = callbackBinding
    let target = confirmedDashPositionUs
    pendingUserSeek = (seekId, generation, target)
    unconfirmedFixedLanding = true
    refreshFramePolicy()
    let fail = { [weak self] in
      guard let self, self.itemGeneration == generation, self.callbackBinding === binding,
            self.pendingUserSeek?.id == seekId, self.active, !self.stopped else { return }
      self.pendingUserSeek = nil
      self.fixedRecoveryDeadline?.cancel(); self.fixedRecoveryDeadline = nil
      self.failVideoConstraints(generation: generation, error: NativePlayerError(category: "source",
        code: "source.seek_failed", message: "The playback position could not be restored."))
    }
    fixedRecoveryDeadline?.cancel()
    let deadline = DispatchWorkItem(block: fail)
    fixedRecoveryDeadline = deadline
    DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: deadline)
    player.seek(to: CMTime(value: target, timescale: 1_000_000), toleranceBefore: .zero,
      toleranceAfter: .zero) { [weak self] finished in
      DispatchQueue.main.async {
        guard let self, self.itemGeneration == generation, self.callbackBinding === binding,
              self.pendingUserSeek?.id == seekId, self.active, !self.stopped else { return }
        let measured = microseconds(self.player.currentTime())
        guard finished, let measured,
              self.dashVideoCatalog?.tracks(at: measured).contains(where: { $0.id == fixedId }) == true else {
          fail(); return
        }
        self.fixedRecoveryDeadline?.cancel(); self.fixedRecoveryDeadline = nil
        self.pendingUserSeek = nil
        self.unconfirmedFixedLanding = false
        self.confirmedDashPositionUs = measured
        self.refreshFramePolicy()
        self.emitState()
      }
    }
  }

  func setPlaybackSpeed(_ speed: Float) throws {
    try checkAlive()
    guard speed >= 0.25, speed <= 4 else {
      throw NativePlayerError(category: "source", code: "playback.speed_invalid",
        message: "Playback speed must be between 0.25 and 4.0.")
    }
    #if os(iOS)
    if speed != desiredRate { hlsResourceLoader?.discardPlaybackBuffer() }
    #endif
    desiredRate = speed
    if let item = player.currentItem { updateForwardBuffer(item) }
    if player.rate != 0 { player.rate = speed }
  }
  func setVolume(_ volume: Float) throws { try checkAlive(); player.volume = min(max(volume, 0), 1) }

  func validateOpen(_ source: YlAppleSourceDescriptor) throws {
    let assessment = YlEngineRouter.assess(source)
    if let rejection = assessment.rejection { throw rejection }
    guard assessment.candidate == .avPlayer else {
      throw NativePlayerError(category: "container", code: "container.native_fallback_required",
        message: "This source requires a controlled preparation route.")
    }
  }

  func stagePreparedHls(
    source: YlAppleSourceDescriptor,
    prepared: YlPreparedHlsAsset,
    resume: Bool
  ) throws {
    guard !disposed else {
      throw NativePlayerError(
        category: "resource",
        code: "\(YlApplePlatform.current.rawValue).player_disposed",
        message: "The \(YlApplePlatform.current.displayName) player has been disposed."
      )
    }
    if source.loadOptions?.autoplay == true || (resume && playRequested) { try beforeAudioOutput() }
    stagedHls?.prepared.discard()
    stagedHls = StagedHls(source: source, prepared: prepared, resume: resume)
  }

  /// Preparation has succeeded. All fallible checks precede item/output mutation.
  /// Installation retains the session generation and samples transport intent now.
  func replaceActiveDash(source: YlAppleSourceDescriptor, prepared: YlPreparedHlsAsset, selection requestedSelection: YlNativeVideoSelection? = nil) throws {
    try checkAlive()
    guard active, YlSourceRouter.route(source) == .dashHls else {
      throw YlAppleVideoConstraints.reloadRequired
    }
    let shouldPlay = playRequested
    if shouldPlay { try beforeAudioOutput() }
    let coherentPosition = confirmedPositionUs()
    var selection = requestedSelection ?? videoSelection
    var chosen = prepared
    if let id = selection.fixedTrackId,
       prepared.loader.videoCatalog?.tracks(at: coherentPosition).contains(where: { $0.id == id }) != true {
      guard let automatic = prepared.takeAutomaticCandidate() else { throw YlNativeVideoSelection.unsupported }
      chosen = automatic
      selection = .init(reason: "trackUnavailable")
    }
    let loader = try chosen.takeLoader()
    let pendingSeekUs = pendingUserSeek.flatMap { $0.generation == itemGeneration ? $0.positionUs : nil }
    let positionUs = pendingSeekUs ?? currentPositionUs()
    // A verified same-session automatic rebuild may hold the last published
    // frame while the new item's exact seek lands. This does not publish an old
    // frame again or open the new generation's seek gate. Policy/source changes
    // and explicit transport intents retain the normal clearing behavior.
    let oldSnapshot = hlsResourceLoader?.dashSnapshot
    let newSnapshot = loader.dashSnapshot
    let retainsFrame = shouldPlay && firstFrameSent && currentError == nil && status != "completed"
      && pendingUserSeek == nil && pendingRuntimeResume == nil
      && !source.isLive && !source.airPlay && source.drm == nil
      && source.uri == lastSource?.uri
      && source.managedRequestIntent === lastSource?.managedRequestIntent
      && source.credentialContext === lastSource?.credentialContext
      && source.headers == lastSource?.headers && source.credentials == lastSource?.credentials
      && qualityConstraint == .unconstrained && loader.videoConstraints == .unconstrained
      && videoSelection.fixedTrackId == nil && selection.fixedTrackId == nil
      && oldSnapshot != nil && newSnapshot != nil
      && oldSnapshot?.data == newSnapshot?.data && oldSnapshot?.effectiveURL == newSnapshot?.effectiveURL
    resetOpenState(source, resume: true, clearOutput: !retainsFrame)
    savedPositionUs = positionUs
    savedPositionMs = positionUs / 1_000
    playRequested = shouldPlay
    qualityConstraint = loader.videoConstraints
    videoSelection = selection
    confirmedDashPositionUs = coherentPosition
    automaticDashCandidate = chosen.takeAutomaticCandidate()
    hlsResourceLoader = loader
    installItem(asset: chosen.asset, positionMs: savedPositionMs, resumePositionUs: positionUs,
      anchorRuntimeResume: true, forceResumeSeek: pendingSeekUs != nil)
    // Ready/status callbacks resume output using the preserved rate and intent.
    emitState()
  }

  func commitStagedHlsIfActive() throws {
    guard active else { return }
    try installStagedHls()
  }

  private func configureAudioSession() throws {
    guard configuration.managesAudioSession else { return }
    do {
      try services.activateAudioSession()
    } catch {
      throw NativePlayerError(
        category: "resource",
        code: "ios.audio_session_failed",
        message: "The playback audio session could not be activated.",
        diagnostic: YlAppleSafeDiagnostics.diagnostic(error)
      )
    }
  }

  func activate() throws {
    guard !disposed, !active, !stopped || stagedHls != nil else { return }
    var activated = false
    defer { if !activated { finishReplacement() } }
    if services.platform == .ios { try configureAudioSession() }
    active = true
    liveReconnectController = YlLiveReconnectController(
      configuration: configuration.network
    )
    if stagedHls != nil {
      try installStagedHls()
      activated = true
      return
    }
    if let retained = replacementHls {
      replacementHls = nil
      hlsResourceLoader = retained.loader
      playRequested = retained.shouldPlay
      installItem(asset: retained.asset, positionMs: savedPositionMs, resumePositionUs: savedPositionUs)
      if retained.shouldPlay { try startOutput() }
    } else if let source = lastSource {
      try installItem(source, positionMs: savedPositionMs)
    } else {
      activated = true
      emitState()
      return
    }
    activated = true
    status = "opening"
    emitState()
  }

  func stop() {
    clearMediaForStop()
    emitState()
  }

  // Used by the slot owner to clear an inactive AV source without a second event.
  func clearMediaForStop() {
    videoSelection = .init()
    confirmedDashPositionUs = 0
    guard !disposed else { return }
    resetting = true
    stopped = true
    active = false
    playRequested = false
    cancelLiveReconnect()
    stallWatchdog.cancel()
    player.currentItem?.cancelPendingSeeks()
    player.currentItem?.asset.cancelLoading()
    removeCurrentItem()
    player.pause()
    stagedHls?.prepared.discard()
    stagedHls = nil
    lastSource = nil
    player.allowsExternalPlayback = false
    onAirPlayChanged?()
    liveMode = nil
    liveModeRequestId = nil
    qualityConstraint = .unconstrained
    channelGeneration = YlBackendGeneration.next()
    savedPositionMs = 0
    savedPositionUs = 0
    resumeAtLiveEdge = false
    livePausedAt = nil
    sourceIsLive = false
    selectedAudioTrackId = nil
    audioOptions.removeAll()
    audioTracks.removeAll()
    videoTracks.removeAll()
    firstFrameSent = false
    hasBeenReady = false
    metricsCollector = YlMetricsCollector(); awaitingReconnectFrame = nil
    openStartedAt = nil
    openDurationMs = nil
    firstFrameDurationMs = nil
    currentError = nil
    status = "idle"
    resetting = false
  }

  func quiesceForReplacement() {
    deactivate(retainingHlsForReplacement: services.compatibility.retainsReplacementHls && videoSelection.fixedTrackId == nil)
  }

  func finishReplacement() {
    guard let retained = replacementHls else { return }
    replacementHls = nil
    retained.asset.cancelLoading()
    retained.loader.cancelAll()
  }

  #if os(iOS)
  // A paused item can still start another high GET before iOS freezes
  // the process. Only trim with a full recovery window in hand.
  func pauseBufferedHighPrefetch(_ item: AVPlayerItem) -> Bool {
    guard effectiveConfiguration.bufferMode == "automatic",
          effectiveConfiguration.maxBufferBytes == nil,
          automaticHighVideo(size: item.presentationSize),
          let loader = hlsResourceLoader, loader.openingVideoSize == nil else { return false }
    let position = item.currentTime().seconds
    guard let reserve = YlAvPlayerStatePolicy.recoveryReserve(rate: desiredRate, position: position,
      ranges: item.loadedTimeRanges.map {
        ($0.timeRangeValue.start.seconds, CMTimeRangeGetEnd($0.timeRangeValue).seconds)
      }) else { return false }
    // A small reserve still belongs to this playback. Keep it without
    // stopping the next GET unless there is a full recovery window.
    loader.freezePlaybackBuffer(position: position, ahead: reserve.ahead)
    if reserve.pausePrefetch { loader.setHighPrefetchPaused(true) }
    return reserve.pausePrefetch
  }

  // After a read timeout AVPlayer can backtrack through several seconds
  // of already played media. An interrupted high rendition can also stay
  // pinned to the fallback after a shorter pause. Seek on a fresh timeline
  // in those cases without repeating the master preflight.
  func refreshPausedVod(elapsed: TimeInterval, recovering: Bool, reserveLost: Bool) -> Bool {
    guard let item = reusableVodItem, let asset = item.asset as? AVURLAsset,
          let loader = hlsResourceLoader, let source = lastSource,
          qualityConstraint == .unconstrained, videoSelection.fixedTrackId == nil,
          !playbackIntent, elapsed >= 1 else { return false }
    let readWindow = TimeInterval(effectiveConfiguration.network.readTimeoutMs) / 1_000
    guard desiredRate > 1, desiredRate <= 1.5, configuration.positionEventIntervalMs <= 250,
          let highSize = loader.refillVideoSize else { return false }
    // A short loss can leave the item on the fallback even after the
    // advice expires. Re-evaluate only if high was already requested.
    // The first low read may arrive while iOS is suspending an item
    // that still shows high. A fallback is not always a transport error.
    let switchingAtPause = fallbackRefill.sawHigh && loader.hasAlternateAudio &&
      loader.fallbackNearPause(pausedFor: elapsed)
    let expiredFallback = (recovering || switchingAtPause) && loader.openingVideoSize == nil &&
      elapsed >= YlHlsMediaProxy.videoRecoveryWindow
    // A fast, complete high read can look stale purely because we
    // stopped prefetching. Preserve normal resume and its high-first
    // hint in that case, even when the app was suspended for a while.
    let afterOpening = item.presentationSize == highSize &&
      fallbackRefill.pausedAfterOpening(now: ProcessInfo.processInfo.systemUptime, elapsed: elapsed) &&
      !loader.canLimitFastRefill(coasting: true)
    guard reserveLost || expiredFallback || afterOpening ||
          (recovering ? item.presentationSize == highSize : elapsed >= readWindow) else { return false }
    let position = currentPositionUs()
    guard position > 0 else { return false }
    // A new item on the old AVURLAsset can start reading at zero before
    // the seek lands. Give it a fresh timeline, reusing the loader's
    // prepared master, network policy and existing accounting scope.
    let resumedAsset = AVURLAsset(url: asset.url)
    resumedAsset.resourceLoader.setDelegate(loader, queue: loader.resourceLoaderQueue)
    let preferHigh = item.presentationSize == highSize
    // Flutter removes the platform view if geometry disappears. Keep the
    // last frame and its layout together until this same source updates it.
    let displayedGeometry = videoGeometry
    hlsResourceLoader = nil
    resetOpenState(source, resume: true, clearOutput: false)
    videoGeometry = displayedGeometry
    savedPositionUs = position
    savedPositionMs = position / 1_000
    hlsResourceLoader = loader
    let rebuilding = afterOpening && elapsed >= readWindow && loader.hasAlternateAudio &&
      effectiveConfiguration.bufferMode == "automatic" && effectiveConfiguration.maxBufferBytes == nil
    let rebuildUntil = rebuilding ? ProcessInfo.processInfo.systemUptime + readWindow : 0
    if preferHigh && (recovering || switchingAtPause || afterOpening || elapsed >= readWindow) {
      fallbackRefill = .init(resumingHigh: true, rebuildWindow: afterOpening ? readWindow : 0,
                             rebuildUntil: rebuildUntil)
      resumedHighStart = Double(position) / 1_000_000
    }
    // A burst that was fast at startup may already have slowed before
    // suspension. In that case use the loader's recent transfer evidence
    // for the startup hint. Both renditions remain available immediately.
    let highFirst = loader.prepareVodResume(preferHigh: preferHigh && !afterOpening,
                                            pausedFor: elapsed, rebuildUntil: rebuildUntil)
    installItem(asset: resumedAsset, positionMs: savedPositionMs,
                resumePositionUs: position, anchorRuntimeResume: true, preferFirstOnResume: highFirst)
    if rebuilding, let replacement = player.currentItem {
      observeVodRefill(replacement, generation: itemGeneration, until: rebuildUntil)
    }
    return true
  }

  var recoveringVod: Bool { hlsResourceLoader?.canPaceHighVideo != true }

  var reusableVodItem: AVPlayerItem? {
    guard active, !stopped, !disposed, firstFrameSent, currentError == nil,
          pendingUserSeek == nil, pendingRuntimeResume == nil,
          let source = lastSource, source.intent == .onDemand, source.kind == .network,
          !source.hasHeaders, !source.airPlay, source.drm == nil, !sourceIsLive,
          isAdaptiveHls, hlsResourceLoader?.isDirectVod == true, dashVideoCatalog == nil,
          let item = player.currentItem, item.status == .readyToPlay, item.error == nil, item.duration.isNumeric,
          item.duration.seconds > 0, status != "completed", status != "error" else { return nil }
    return item
  }
  #endif

  func deactivate() {
    deactivate(retainingHlsForReplacement: false)
  }

  private func deactivate(retainingHlsForReplacement: Bool) {
    if !retainingHlsForReplacement { finishReplacement() }
    guard !disposed, active else { return }
    if retainingHlsForReplacement,
       let loader = hlsResourceLoader, let asset = player.currentItem?.asset as? AVURLAsset {
      replacementHls = (asset, loader, playRequested || player.rate > 0)
      hlsResourceLoader = nil
    }
    cancelLiveReconnect()
    savedPositionUs = currentPositionUs()
    savedPositionMs = savedPositionUs / 1_000
    // A finite seekable tail is not a live edge. Static DASH is always finite,
    // and an unavailable duration alone cannot establish live playback.
    let live = dashVideoCatalog == nil && (sourceIsLive || player.currentItem?.duration.isIndefinite == true)
    if !live {
      resumeAtLiveEdge = false
    } else if let range = player.currentItem?.seekableTimeRanges.last?.timeRangeValue,
       let position = milliseconds(player.currentTime()),
       let end = milliseconds(CMTimeRangeGetEnd(range)),
       end - position <= 2_000 {
      resumeAtLiveEdge = true
    }
    finishBuffering()
    active = false
    playRequested = false
    livePausedAt = nil
    player.pause()
    removeCurrentItem(releaseReplacement: !retainingHlsForReplacement, preserveDashCatalog: true, preserveAudioIdentity: true)
    if status != "error" && status != "completed" && status != "idle" {
      status = "paused"
    }
    emitState()
  }

  func reportRestorationFailure(_ error: NativePlayerError) {
    guard !disposed else { return }
    stallWatchdog.cancel()
    if active { deactivate() }
    active = false
    playRequested = false
    status = "error"
    let details = NativePlayerError(
      category: error.category,
      code: error.code,
      message: error.message,
      diagnostic: error.diagnostic
    )
    currentError = details
    emit(.failure(details))
    emitState(error: details)
  }

  func open(_ source: YlAppleSourceDescriptor, videoConstraints: YlAppleVideoConstraints? = nil) throws {
    try checkAlive()
    try validateOpen(source)
    if let videoConstraints { _ = try YlFallbackQualityConstraint(validating: videoConstraints) }
    if source.loadOptions?.autoplay == true { try beforeAudioOutput() }
    if stopped && services.platform == .ios { try configureAudioSession() }
    channelGeneration = YlBackendGeneration.next()
    resetOpenState(source, resume: false)
    if let videoConstraints { qualityConstraint = videoConstraints }
    try installItem(source, positionMs: source.loadOptions?.startPositionMs ?? 0)
    emitState()
  }

  private func resetOpenState(_ source: YlAppleSourceDescriptor, resume: Bool, clearOutput: Bool = true) {
    livePausedAt = nil
    stopped = false
    cancelLiveReconnect()
    liveReconnectController = YlLiveReconnectController(configuration: configuration.network)
    removeCurrentItem(clearOutput: clearOutput, preserveAudioIdentity: resume)
    lastSource = source
    player.allowsExternalPlayback = source.airPlay
    liveMode = nil
    liveModeRequestId = source.livePlaybackRequestId
    let loadOptions = source.loadOptions
    if !resume, source.loadOptions != nil {
      qualityConstraint = loadOptions?.videoConstraints ?? .unconstrained
    }
    if !resume {
      automaticLiveCatchUpAllowed = true
      lastLiveCatchUpSeek = nil
      videoSelection = .init()
      confirmedDashPositionUs = 0
      savedPositionMs = 0
      savedPositionUs = 0
      resumeAtLiveEdge = false
      selectedAudioTrackId = nil
    }
    active = true
    sourceIsLive = source.isLive
    status = "opening"
    playRequested = !resume && (loadOptions?.autoplay ?? false)
    firstFrameSent = false
    hasBeenReady = false
    if !resume { metricsCollector = YlMetricsCollector(); awaitingReconnectFrame = nil }
    openStartedAt = CACurrentMediaTime()
    openDurationMs = nil
    firstFrameDurationMs = nil
    currentError = nil
  }

  private func installStagedHls() throws {
    guard let stagedHls else {
      throw NativePlayerError(
        category: "internal",
        code: "internal.fallback_invariant",
        message: "No prepared HLS asset is staged."
      )
    }
    self.stagedHls = nil
    if !stagedHls.resume {
      channelGeneration = YlBackendGeneration.next()
    }
    let positionMs = stagedHls.resume ? savedPositionMs : (stagedHls.source.loadOptions?.startPositionMs ?? 0)
    let resumePositionUs = stagedHls.resume ? savedPositionUs : nil
    let loader = try stagedHls.prepared.takeLoader()
    resetOpenState(stagedHls.source, resume: stagedHls.resume)
    // DASH's projection is immutable. Ordinary HLS restoration instead keeps
    // preferences successfully changed while its manifest was being prepared.
    if !stagedHls.resume || YlSourceRouter.route(stagedHls.source) == .dashHls {
      qualityConstraint = loader.videoConstraints
    }
    hlsResourceLoader = loader
    automaticDashCandidate = stagedHls.prepared.takeAutomaticCandidate()
    installItem(asset: stagedHls.prepared.asset, positionMs: positionMs, resumePositionUs: resumePositionUs,
      anchorRuntimeResume: videoSelection.fixedTrackId != nil,
      forceResumeSeek: stagedHls.resume && videoSelection.fixedTrackId != nil)
    emitState()
  }

  private func installItem(_ source: YlAppleSourceDescriptor, positionMs: Int64) throws {
    guard let url = source.url else {
      throw NativePlayerError(
        category: "source",
        code: "source.invalid_uri",
        message: "A valid media URI is required."
      )
    }
    let asset: AVURLAsset
    if #available(macOS 14.0, iOS 17.0, *), [YlSourceFormat.mp4, .mov].contains(source.formatHint) {
      // Preserve the explicit or inspected format when the URL has no usable
      // extension. AVFoundation otherwise rejects even a validated MP4/MOV prefix.
      asset = AVURLAsset(url: url, options: [AVURLAssetOverrideMIMETypeKey: source.formatHint == .mov ? "video/quicktime" : "video/mp4"])
    } else {
      asset = AVURLAsset(url: url)
    }
    installItem(asset: asset, positionMs: positionMs)
  }

  #if os(iOS)
  private func automaticHighVideo(size: CGSize) -> Bool {
    desiredRate > 1 && desiredRate <= 1.5 && configuration.positionEventIntervalMs <= 250 &&
      qualityConstraint == .unconstrained && videoSelection.fixedTrackId == nil &&
      hlsResourceLoader?.refillVideoSize == size
  }
  #endif

  @discardableResult
  private func updateHlsRecovery(_ item: AVPlayerItem) -> Bool {
    guard let loader = hlsResourceLoader, let minimum = loader.recoveryPeak,
          qualityConstraint == .unconstrained, videoSelection.fixedTrackId == nil,
          effectiveConfiguration.bufferMode == "automatic" else { return false }
    // An interrupted high rendition can otherwise be requested repeatedly
    // across a switch. Let AVPlayer pick freely again once the loss expires.
    #if os(iOS)
    let loss = fallbackRefill.peakLoss(loader.lossForPeak)
    #else
    let loss = loader.lossForPeak
    #endif
    let peak = YlAvPlayerStatePolicy.hlsRecoveryPeak(rate: desiredRate, minimum: minimum,
      lastLoss: loss, now: ProcessInfo.processInfo.systemUptime)
    if item.preferredPeakBitRate != peak { item.preferredPeakBitRate = peak }
    return peak > 0
  }

  private func updateForwardBuffer(_ item: AVPlayerItem, checkAhead: Bool = false,
                                   publishedHighFrame: Bool = false) {
    let recovering = updateHlsRecovery(item)
    let policy = effectiveConfiguration
    var target = policy.preferredForwardBufferDuration
    if policy.bufferMode == "automatic", policy.maxBufferBytes == nil,
       policy.network.maxRetries > 0, let source = lastSource, source.kind == .network,
       source.intent != .live, source.drm == nil, !source.airPlay,
       source.loadOptions?.bufferStrategy != .bounded,
       dashVideoCatalog != nil || (isAdaptiveHls && (source.intent == .onDemand ||
         (item.status == .readyToPlay && item.duration.isNumeric && item.duration.seconds > 0))) {
      // AVPlayer counts media seconds. Keep one read window of playback in
      // reserve across a retry, including when alternate audio stalls video.
      let readWindow = TimeInterval(policy.network.readTimeoutMs) / 1_000
      // Speed changes during preroll must not inflate the first-frame wait.
      // Audio-only items can start playback without publishing a picture.
      if firstFrameSent || (item === player.currentItem && player.timeControlStatus == .playing && item.presentationSize == .zero) {
        target = min(PlayerConfiguration.smoothBufferSeconds,
          max(target, readWindow) * max(1, Double(desiredRate)))
        #if os(iOS)
        let automaticAudio = hlsResourceLoader?.recoveryPeak != nil && qualityConstraint == .unconstrained &&
          videoSelection.fixedTrackId == nil && desiredRate > 1 && desiredRate <= 1.5 &&
          hlsResourceLoader?.hasAlternateAudio == true
        let limitAudio = automaticAudio && YlAvPlayerStatePolicy.limitAudioRefill(rate: desiredRate,
            lastLoss: hlsResourceLoader?.alternateAudioRecoveryTime, now: ProcessInfo.processInfo.systemUptime)
        #else
        let limitAudio = false
        #endif
        if checkAhead || recovering || limitAudio {
          let measureAhead = checkAhead && (!recovering || limitAudio)
          let ahead = !measureAhead ? 0 : YlDashAutoRecoveryPolicy.contiguousAhead(position: item.currentTime().seconds,
            ranges: item.loadedTimeRanges.map { ($0.timeRangeValue.start.seconds, CMTimeRangeGetEnd($0.timeRangeValue).seconds) })
          #if os(iOS)
          // A second loss can arrive while refill pacing is disabled.
          // Keep tracking the displayed rendition and its playable reserve.
          let displayingHigh = checkAhead && (publishedHighFrame || automaticHighVideo(size: item.presentationSize))
          let highWithAudio = displayingHigh && hlsResourceLoader?.canPaceHighVideo == true
          // Keep the recovery target through the first refill after
          // the suffix. Dropping to the minimum as soon as the GET
          // reopens can stall the next high read for several seconds.
          let recoveringHigh = displayingHigh && limitAudio && !recovering &&
            hlsResourceLoader?.recoveringHigh == true
          if recovering || limitAudio { resumedHighStart = nil }
          let fillingHigh = automaticAudio && highWithAudio && YlAvPlayerStatePolicy.fillingResumedHigh(
            start: resumedHighStart, position: item.currentTime().seconds, rate: desiredRate, ahead: ahead,
            target: target)
          if highWithAudio && ahead >= target - 1 { resumedHighStart = nil }
          let protectWindow = highWithAudio && hlsResourceLoader?.needsHighHeadroom == true
          let state = UIApplication.shared.applicationState
          let now = ProcessInfo.processInfo.systemUptime
          let leaving = state == .inactive && player.audiovisualBackgroundPlaybackPolicy == .automatic &&
            !player.isExternalPlaybackActive && lastActiveRefill.map { (0..<1).contains(now - $0) } == true
          let trackFallback = checkAhead && automaticAudio && configuration.positionEventIntervalMs <= 250 &&
            hlsResourceLoader?.isDirectVod == true && hlsResourceLoader?.openingVideoSize == nil
          if trackFallback { hlsResourceLoader?.notePlayback(position: item.currentTime().seconds) }
          let lowSize = trackFallback ? hlsResourceLoader?.fallbackVideoSize : nil
          let upgrading = !displayingHigh && fallbackRefill.sawHigh && lowSize == item.presentationSize &&
            hlsResourceLoader?.refillingUpgrade(at: now) == true
          // Playable time protects a new high GET even while earlier
          // low frames are on screen. Do not publish a high frame here.
          let protectTransfer = displayingHigh || (upgrading && !recovering && !limitAudio)
          let slowHighRead = checkAhead &&
            hlsResourceLoader?.noteHighReserve(seconds: protectTransfer ? ahead / Double(desiredRate) : 0,
              leaving: leaving && automaticAudio && displayingHigh) == true
          // An audio retry can outlive the video recovery window. Report
          // playable time independently, without changing the refill target.
          if checkAhead, let loader = hlsResourceLoader, loader.hasAlternateAudio {
            loader.noteAudioReserve(seconds: automaticAudio ? ahead / Double(desiredRate) : 0)
          }
          #else
          let highWithAudio = false, slowHighRead = false, protectWindow = false, recoveringHigh = false
          let fillingHigh = false, upgrading = false
          #endif
          target = YlAvPlayerStatePolicy.hlsRefillTarget(high: target, minimum: policy.preferredForwardBufferDuration,
            current: item.preferredForwardBufferDuration, ahead: ahead, recovering: recovering || recoveringHigh,
            limitAlternateAudio: limitAudio && !recoveringHigh,
            highWithAudio: highWithAudio && (!fillingHigh || slowHighRead || protectWindow),
            slowHighRead: slowHighRead, readWindow: protectWindow ? readWindow : 0,
            refillingUpgrade: upgrading)
          #if os(iOS)
          if let low = lowSize, let loader = hlsResourceLoader {
            if recovering, fallbackRefill.releasePeak(loss: loader.lossForPeak,
                low: !displayingHigh && item.presentationSize == low, rate: desiredRate, ahead: ahead, now: now) {
              updateHlsRecovery(item)
            }
            if let fallback = fallbackRefill.target(high: displayingHigh,
                low: item.presentationSize == low, rate: desiredRate, ahead: ahead, now: now,
                refillingUpgrade: upgrading) {
              target = min(target, fallback)
            }
            // Low startup retains the existing read window.
            // Preserve the first post-resume refill and recovery targets.
            let minimum = policy.preferredForwardBufferDuration
            let limit = displayingHigh ? minimum : max(minimum * Double(desiredRate), readWindow)
            let coasting = item.preferredForwardBufferDuration == limit &&
              ahead >= max(YlHlsMediaProxy.videoRecoveryWindow * Double(desiredRate), limit - 1)
            let fast = !upgrading && !slowHighRead && !protectWindow && !recovering && !limitAudio &&
              fallbackRefill.allowsFastLimit(high: displayingHigh, now: now) &&
              loader.canLimitFastRefill(coasting: coasting)
            if fast { target = min(target, limit) }
            let drain = highWithAudio && !recovering && !limitAudio &&
              fallbackRefill.drainOpening(position: item.currentTime().seconds,
                rate: desiredRate, ahead: ahead, now: now)
            if drain || fallbackRefill.canCoastAfterLoss(recoveringHigh: recoveringHigh, now: now,
                                                         rate: desiredRate, ahead: ahead) {
              target = min(target, (YlHlsMediaProxy.videoRecoveryWindow - 1) * Double(desiredRate))
            }
            // A high GET started on the way out can outlive the reader
            // and leave bytes in flight when its timeline is retired.
            // With a full playable window, coast on departure even if
            // a recent loss prevented the fast-read optimization.
            if fast || displayingHigh {
              if state == .active {
                lastActiveRefill = now
              } else if leaving, let lastActiveRefill {
                target = YlAvPlayerStatePolicy.leavingForegroundTarget(target, ahead: ahead,
                  rate: desiredRate, sinceActive: now - lastActiveRefill)
              }
            }
          }
          #endif
        }
        #if os(iOS)
        if automaticAudio, let limit = fallbackRefill.initialResumeLimit(rate: desiredRate,
            now: ProcessInfo.processInfo.systemUptime) {
          target = min(target, limit)
        }
        #endif
        if firstFrameSent, !recovering, hlsResourceLoader?.recoveryPeak != nil,
           qualityConstraint == .unconstrained, videoSelection.fixedTrackId == nil {
          let position = item.currentTime().seconds
          #if os(iOS)
          let reserve = target
          #endif
          target = YlAvPlayerStatePolicy.hlsOpeningTarget(target, position: position, rate: desiredRate)
          #if os(iOS)
          if checkAhead, let loader = hlsResourceLoader, loader.lastVodLossTime == nil,
             let minimum = loader.recoveryPeak, position < 4.5 {
            let alternateAudio = loader.hasAlternateAudio
            let step = YlAvPlayerStatePolicy.openingStep(position: position, rate: desiredRate,
              intervalMs: configuration.positionEventIntervalMs, displayed: item.presentationSize,
              low: loader.openingVideoSize, alternateAudio: alternateAudio)
            switch step {
            case .finishLowRead:
              // updateHlsRecovery clears this one-tick hint on the next update.
              item.preferredPeakBitRate = minimum
              target = min(reserve, alternateAudio ? 4 : 3)
            case .selectVariant: target = min(target, 3)
            case .normal: break
            }
          }
          #endif
        }
      } else {
        target = min(target, 2)
      }
    } else if checkAhead { return }
    if item.preferredForwardBufferDuration != target {
      item.preferredForwardBufferDuration = target
    }
  }

  private func installItem(asset: AVURLAsset, positionMs: Int64, resumePositionUs: Int64? = nil, anchorRuntimeResume: Bool = false, forceResumeSeek: Bool = false, preferFirstOnResume: Bool = false) {
    dashVideoCatalog = hlsResourceLoader?.videoCatalog
    // Empty explicit catalog retains the legacy AV asset-audio path (including
    // in-band audio). Only declared alternate renditions require NAME matching.
    dashAudioCatalog = hlsResourceLoader?.audioCatalog.flatMap { $0.isEmpty ? nil : $0 }
    // A pending or retired item's edge intent cannot override static DASH time.
    if dashVideoCatalog != nil { resumeAtLiveEdge = false }
    itemGeneration &+= 1
    if anchorRuntimeResume, let positionUs = resumePositionUs, positionUs > 0 || forceResumeSeek {
      pendingRuntimeResume = (UUID(), positionUs)
    }
    let generation = itemGeneration
    let item = makePlayerItem(asset)
    if qualityConstraint == .unconstrained, videoSelection.fixedTrackId == nil,
       preferFirstOnResume || (hlsResourceLoader?.prefersFirstVariant == true && positionMs == 0 && resumePositionUs == nil) {
      item.startsOnFirstEligibleVariant = true
    }
    #if DEBUG && YL_BOUND_AV
    boundAudio = YlBoundFlutterProbe.current?.observeAvPlayer(player, item: item)
    #endif
    let effectiveConfiguration = self.effectiveConfiguration
    updateForwardBuffer(item)
    player.automaticallyWaitsToMinimizeStalling = effectiveConfiguration.bufferMode != "lowLatency"
    applyQualityConstraint(qualityConstraint, to: item)
    // HLS may start decoding before asynchronous asset metadata is available.
    // Install its 10-bit output before playback so low-latency streams do not
    // lose their first frames when metadata later selects the same precision.
    let adaptiveNativeOutput = services.nativeViewType != nil && isAdaptiveHls
    videoOutputPixelFormat = adaptiveNativeOutput
      ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_32BGRA
    videoOutput = makeVideoOutput([
      kCVPixelBufferPixelFormatTypeKey as String: videoOutputPixelFormat,
      kCVPixelBufferIOSurfacePropertiesKey as String: [:],
    ])
    videoOutputConfigured = services.nativeViewType == nil || adaptiveNativeOutput
    item.add(videoOutput)
    refreshFramePolicy()
    player.replaceCurrentItem(with: item)
    displayLink?.isPaused = false
    observe(item, generation: generation)
    if let media = lastSource?.airPlayMedia {
      let binding = callbackBinding
      media.observeFailure { [weak self, weak media] error in
        DispatchQueue.main.async {
          guard let self, let media, !self.disposed, !self.stopped, self.active,
            self.itemGeneration == generation, self.callbackBinding === binding,
            self.lastSource?.airPlayMedia === media else { return }
          self.reportRestorationFailure(error)
        }
      }
    }
    // DASH Period boundaries can fall between milliseconds. Preserve the saved
    // program time through either restoration route; ordinary sources and new
    // Load start positions retain their existing millisecond seek contract.
    let exactResumeUs = dashVideoCatalog == nil ? nil : resumePositionUs
    if (forceResumeSeek || (exactResumeUs.map { $0 > 0 } ?? (positionMs > 0))) && !resumeAtLiveEdge {
      let position = exactResumeUs.map { CMTime(value: $0, timescale: 1_000_000) }
        ?? CMTime(milliseconds: positionMs, preferredTimescale: 1_000)
      if let pending = pendingRuntimeResume {
        armRuntimeResumeTimeout()
        player.seek(to: position, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
          DispatchQueue.main.async {
            guard let self, self.isCurrent(item, generation: generation),
                  self.pendingRuntimeResume?.id == pending.id else { return }
            if !finished, self.videoSelection.fixedTrackId == nil {
              self.failRuntimeResume()
              return
            }
            self.pendingRuntimeResume = nil
            if finished {
              self.unconfirmedFixedLanding = false
              self.confirmedDashPositionUs = microseconds(self.player.currentTime()) ?? self.confirmedDashPositionUs
            } else if self.videoSelection.fixedTrackId != nil { self.unconfirmedFixedLanding = true }
            self.refreshFramePolicy()
            self.refreshStallWatchdog()
            if finished || self.videoSelection.fixedTrackId == nil { self.emitState() }
            else { self.recoverFixedLanding() }
          }
        }
      } else {
        player.seek(to: position, toleranceBefore: .zero, toleranceAfter: .zero)
      }
    }
  }

  private func armRuntimeResumeTimeout() {
    guard let pending = pendingRuntimeResume, let item = player.currentItem else { return }
    let generation = itemGeneration
    let timeoutMs = configuration.network.readTimeoutMs
    // Position restoration remains an operation while paused. Only its current
    // item and seek own this deadline; pauses or subscriber rebinding cannot
    // cancel or restart it when a failed Load leaves the old item installed.
    stallWatchdog.cancel()
    scheduleRuntimeResumeTimeout(TimeInterval(timeoutMs) / 1_000) { [weak self, weak item] in
      guard let self, let item, self.isCurrent(item, generation: generation),
        self.active, !self.stopped,
        self.pendingRuntimeResume?.id == pending.id else { return }
      self.recordPlaybackDiagnostic(event: "resumeSeekTimeout")
      self.failRuntimeResume(timeoutMs: timeoutMs)
    }
  }

  private func failRuntimeResume(timeoutMs: Int64? = nil) {
    // The replacement already owns the item. A failed exact landing has no
    // authority to publish its default timeline, even after a public seek.
    reportRestorationFailure(NativePlayerError(category: "source", code: "source.seek_failed",
      message: "The playback position could not be restored.",
      diagnostic: timeoutMs.map { "AVPlayer(phase=resumeSeek, timeoutMs=\($0))" }))
  }

  private func observe(_ item: AVPlayerItem, generation: UInt64) {
    if let source = lastSource, services.compatibility.reconnectsAvPlayer,
       YlAvPlayerRecoveryPolicy.isDirectLiveHls(source, usesResourceLoader: hlsResourceLoader != nil) {
      #if os(iOS)
      if services.platform == .ios, source.drm == nil, !source.airPlay,
         source.loadOptions?.bufferStrategy != .bounded {
        observeLiveStall(item, generation: generation)
      }
      #endif
      // A stalled media clock need not fire the periodic catch-up observer.
      liveWindowObservation = item.observe(\.seekableTimeRanges, options: [.new]) { [weak self] item, _ in
        DispatchQueue.main.async { [weak self] in
          self?.recoverExpiredWindow(item, generation: generation)
        }
      }
    }
    itemStatusObservation = item.observe(\.status, options: [.initial, .new]) {
      [weak self] item, _ in
      DispatchQueue.main.async { self?.handleItemStatus(item, generation: generation) }
    }
    endObserver = NotificationCenter.default.addObserver(
      forName: .AVPlayerItemDidPlayToEndTime,
      object: item,
      queue: .main
    ) { [weak self] _ in
      guard self?.isCurrent(item, generation: generation) == true else { return }
      self?.stallWatchdog.cancel()
      #if os(iOS)
      self?.hlsResourceLoader?.discardPlaybackBuffer()
      #endif
      self?.status = "completed"
      self?.emitState()
    }
    failedObserver = NotificationCenter.default.addObserver(
      forName: .AVPlayerItemFailedToPlayToEndTime,
      object: item,
      queue: .main
    ) { [weak self] notification in
      guard self?.isCurrent(item, generation: generation) == true else { return }
      let error = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
      self?.handleFailure(error, item: item, generation: generation)
    }
  }

  #if os(iOS)
  // AVPlayer can stay paused after a low-latency underrun, or wait until a
  // short sliding playlist has already moved past the playhead. Only an
  // actual stall may arm a restart. A pause or a range update alone cannot.
  private func observeLiveStall(_ item: AVPlayerItem, generation: UInt64) {
    liveInterruptionObserver = notificationCenter.addObserver(
      forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
    ) { [weak self] _ in
      guard let self, self.itemGeneration == generation else { return }
      self.liveRefillObservation = nil
    }
    liveStallObserver = notificationCenter.addObserver(
      forName: .AVPlayerItemPlaybackStalled, object: item, queue: .main
    ) { [weak self, weak item] _ in
      guard let self, let item, self.isCurrent(item, generation: generation),
            self.firstFrameSent, self.playRequested, self.liveRefillObservation == nil else { return }
      self.liveRefillObservation = item.observe(\.loadedTimeRanges, options: [.initial, .new]) {
        [weak self] item, _ in
        DispatchQueue.main.async { [weak self] in
          self?.resumeRefilledLiveItem(item, generation: generation)
        }
      }
    }
  }

  private func canRecoverLiveStall(_ item: AVPlayerItem, generation: UInt64) -> Bool {
    liveRefillObservation != nil && isCurrent(item, generation: generation) &&
      !stopped && !airPlayActive && currentError == nil && firstFrameSent && playRequested &&
      awaitingReconnectFrame == nil && pendingRuntimeResume == nil &&
      pendingUserSeek == nil && pendingLiveReconnect == nil && automaticLiveCatchUpAllowed &&
      desiredRate == 1 && status == "buffering" && item.status == .readyToPlay
  }

  @discardableResult
  private func resumeRefilledLiveItem(_ item: AVPlayerItem, generation: UInt64,
    windowExpired: Bool = false) -> Bool {
    guard canRecoverLiveStall(item, generation: generation),
          !item.isPlaybackBufferEmpty, let liveMode,
          Self.canResumeLiveItem(mode: liveMode, control: player.timeControlStatus,
            reason: player.reasonForWaitingToPlay, position: item.currentTime(),
            ranges: item.loadedTimeRanges.map(\.timeRangeValue),
            windowStart: item.seekableTimeRanges.first?.timeRangeValue.start,
            windowExpired: windowExpired)
    else { return false }
    liveRefillObservation = nil
    do { try beforeAudioOutput() } catch { return false }
    player.playImmediately(atRate: desiredRate)
    return true
  }

  static func canResumeLiveItem(mode: YlNativeLiveMode, control: AVPlayer.TimeControlStatus,
    reason: AVPlayer.WaitingReason?, position: CMTime, ranges: [CMTimeRange],
    windowStart: CMTime? = nil, windowExpired: Bool = false) -> Bool {
    let reserve: Int64
    switch mode {
    case .smoothPlayback:
      guard control == .waitingToPlayAtSpecifiedRate, reason == .toMinimizeStalls else { return false }
      reserve = 3
    case .lowLatency:
      guard control == .paused else { return false }
      // At window expiry use the last buffered second before discarding the
      // item. Otherwise wait for the normal low-latency forward buffer.
      reserve = windowExpired ? 1 : 2
    }
    // A sliding playlist may trim the front of the loaded range just as
    // the reserve arrives. Allow at most one second of that trim, only at
    // the advertised start. Never seek or sum segments across a gap.
    guard position.isNumeric else { return false }
    return ranges.contains { range in
      guard range.start.isNumeric, range.end.isNumeric,
            CMTimeSubtract(range.end, position) >= CMTime(value: reserve, timescale: 1)
      else { return false }
      if range.containsTime(position) { return true }
      return mode == .smoothPlayback && range.start == windowStart &&
        range.start > position && CMTimeSubtract(range.start, position) <= CMTime(value: 1, timescale: 1)
    }
  }
  #endif

  private func recoverExpiredWindow(_ item: AVPlayerItem, generation: UInt64) {
    guard itemGeneration == generation, player.currentItem === item, active, !stopped, !disposed,
          !airPlayActive, currentError == nil, firstFrameSent, awaitingReconnectFrame == nil,
          pendingRuntimeResume == nil, pendingUserSeek == nil, pendingLiveReconnect == nil,
          status == "buffering", player.timeControlStatus != .playing, item.status == .readyToPlay,
          let source = lastSource, let oldest = item.seekableTimeRanges.first?.timeRangeValue,
          YlLiveResumePolicy.expiredDuringStall(lowLatency: liveMode == .lowLatency,
            playRequested: playRequested, automaticEdgeAllowed: automaticLiveCatchUpAllowed,
            requestedRate: desiredRate, positionMs: milliseconds(player.currentTime()),
            startMs: milliseconds(oldest.start), endMs: milliseconds(CMTimeRangeGetEnd(oldest)))
    else { return }
    #if os(iOS)
    if resumeRefilledLiveItem(item, generation: generation, windowExpired: true) { return }
    #endif
    // Leave the original deadline armed if no retry is available.
    _ = scheduleLiveReconnect(source: source)
  }

  private func handleItemStatus(_ item: AVPlayerItem, generation: UInt64) {
    guard isCurrent(item, generation: generation) else { return }
    switch item.status {
    case .readyToPlay:
      if lastSource?.intent == .automatic && isAdaptiveHls { updateForwardBuffer(item) }
      if !hasBeenReady {
        hasBeenReady = true
        openDurationMs = elapsedMilliseconds(since: openStartedAt)
      }
      if playRequested && player.rate == 0 {
        do { try startOutput() }
        catch { handleFailure(error, item: item, generation: generation); return }
      }
      switch player.timeControlStatus {
      case .playing:
        status = "playing"
      case .waitingToPlayAtSpecifiedRate:
        status = "buffering"
      case .paused:
        // Item readiness can arrive after a route/user pause was acknowledged.
        // Keep that transport state; only initial nonplaying readiness is "ready".
        status = playRequested ? "buffering" : (status == "paused" ? "paused" : "ready")
      @unknown default:
        status = playRequested ? "buffering" : (status == "paused" ? "paused" : "ready")
      }
      if resumeAtLiveEdge {
        try? seekToLiveEdge()
      }
      loadMetadata(item, generation: generation)
      emitState()
      refreshStallWatchdog()
    case .failed:
      handleFailure(item.error, item: item, generation: generation)
    default:
      break
    }
  }

  #if os(iOS)
  // A stalled media clock cannot drive the periodic observer. During
  // the first refill AVPlayer may keep waiting for the entire target
  // even after several contiguous seconds are playable. Try once,
  // leaving the watchdog and all pause and interruption gates intact.
  private func observeVodRefill(_ item: AVPlayerItem, generation: UInt64, until deadline: TimeInterval) {
    vodRefillObservation = item.observe(\.loadedTimeRanges, options: [.new]) { [weak self] item, _ in
      DispatchQueue.main.async { [weak self] in
        guard let self, self.vodRefillObservation != nil, self.isCurrent(item, generation: generation) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now < deadline else { self.vodRefillObservation = nil; return }
        guard self.playRequested, !self.vodInterrupted, self.status == "buffering",
              self.player.timeControlStatus == .waitingToPlayAtSpecifiedRate,
              self.reusableVodItem === item, !item.isPlaybackBufferEmpty,
              self.qualityConstraint == .unconstrained, self.videoSelection.fixedTrackId == nil,
              !self.player.isExternalPlaybackActive, UIApplication.shared.applicationState == .active,
              self.fallbackRefill.canResumeRefill(rate: self.desiredRate, now: now,
                reason: self.player.reasonForWaitingToPlay, position: item.currentTime().seconds,
                ranges: item.loadedTimeRanges.map {
                  ($0.timeRangeValue.start.seconds, CMTimeRangeGetEnd($0.timeRangeValue).seconds)
                }) else { return }
        self.vodRefillObservation = nil
        self.recordPlaybackDiagnostic(event: "bufferedVodRefill")
        try? self.startOutput()
      }
    }
  }

  // AVPlayer may stop its clock during a transport loss even though the
  // current item still has playable media. Do not rebuild or seek it.
  // Give route loss and interruption observers time to revoke intent.
  private func checkBufferedVodPause() {
    guard vodPauseCheck == nil, !vodInterrupted, playRequested, status == "buffering",
          UIApplication.shared.applicationState == .active,
          let item = reusableVodItem, !player.isExternalPlaybackActive else { return }
    let check = UUID()
    vodPauseCheck = check
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self, weak item] in
      guard let self, self.vodPauseCheck == check else { return }
      self.vodPauseCheck = nil
      guard let item, self.reusableVodItem === item, !self.vodInterrupted,
            self.playRequested, self.status == "buffering",
            self.player.timeControlStatus == .paused, self.player.rate == 0,
            !self.player.isExternalPlaybackActive, UIApplication.shared.applicationState == .active,
            !item.isPlaybackBufferEmpty else { return }
      let position = item.currentTime().seconds
      // A failed restart must not turn into a retry loop. Require a
      // second of actual media progress before another attempt.
      let ahead = YlDashAutoRecoveryPolicy.contiguousAhead(position: position,
        ranges: item.loadedTimeRanges.map {
          ($0.timeRangeValue.start.seconds, CMTimeRangeGetEnd($0.timeRangeValue).seconds)
        })
      guard self.vodRestartPosition.map({ position >= $0 + 1 }) ?? true,
            ahead >= YlHlsMediaProxy.videoRecoveryWindow * max(1, Double(self.desiredRate)) else { return }
      self.vodRestartPosition = position
      // Keep the original watchdog armed until KVO reports playback.
      self.recordPlaybackDiagnostic(event: "bufferedVodPause")
      try? self.startOutput()
    }
  }
  #endif

  private func handleTimeControlChange() {
    guard player.currentItem != nil else { return }
    switch player.timeControlStatus {
    case .waitingToPlayAtSpecifiedRate:
      status = "buffering"
    case .playing:
      if let item = player.currentItem, item.presentationSize == .zero { updateForwardBuffer(item) }
      #if os(iOS)
      liveRefillObservation = nil
      #endif
      finishBuffering()
      status = "playing"
    case .paused:
      finishBuffering()
      if status != "opening" && status != "completed" && status != "error" {
        status = playRequested ? "buffering" : (hasBeenReady ? "paused" : status)
      }
    @unknown default:
      break
    }
    #if os(iOS)
    if player.timeControlStatus == .paused { checkBufferedVodPause() }
    else { vodPauseCheck = nil }
    #endif
    emitState()
    refreshStallWatchdog()
  }

  private func finishBuffering() { metricsCollector.observe(.playback("paused")) }

  private func handleFailure(
    _ error: Error?,
    item: AVPlayerItem? = nil,
    generation: UInt64? = nil
  ) {
    let failureGeneration = generation ?? itemGeneration
    guard failureGate.begin(generation: failureGeneration) else { return }
    stallWatchdog.cancel()
    // Identity restoration is a player contract error, not an AVFoundation
    // NSError. Preserve its public code instead of bridging it to avplayer.1.
    if let selectionError = error as? NativePlayerError, selectionError.code == "track.not_found" {
      guard failureGate.finish(generation: failureGeneration, currentGeneration: itemGeneration),
            !disposed, active else { return }
      failureGate.markTerminal(generation: failureGeneration)
      status = "error"
      currentError = selectionError
      emit(.failure(selectionError))
      emitState(error: selectionError)
      return
    }
    if !services.compatibility.reconnectsAvPlayer {
      finishFailure(error as NSError?, log: nil, generation: failureGeneration)
      return
    }
    let nsError = error as NSError?
    if let source = lastSource,
       YlAvPlayerRecoveryPolicy.shouldReconnect(
         source: source,
         usesResourceLoader: hlsResourceLoader != nil,
         hasBeenReady: hasBeenReady,
         playRequested: playRequested,
         error: nsError,
         errorLogDomain: nil,
         errorLogStatusCode: nil
       ), liveReconnectController.canRetry {
      finishFailure(nsError, log: nil, generation: failureGeneration)
      return
    }
    guard let item else {
      finishFailure(nsError, log: nil, generation: failureGeneration)
      return
    }

    errorLogCollector.collect(timeoutMs: 500, read: { [item] in
      let event = item.errorLog()?.events.last
      return YlAvPlayerErrorLogSnapshot(
        domain: event?.errorDomain,
        statusCode: event?.errorStatusCode,
        uri: event?.uri
      )
    }) { [weak self] snapshot in
      self?.finishFailure(nsError, log: snapshot, generation: failureGeneration)
    }
  }

  private func finishFailure(
    _ error: NSError?,
    log: YlAvPlayerErrorLogSnapshot?,
    generation: UInt64
  ) {
    guard failureGate.finish(
      generation: generation,
      currentGeneration: itemGeneration
    ), !disposed, active else {
      return
    }
    #if DEBUG && YL_BOUND_AV
    boundAudio?.recordFailure(error)
    #endif
    recordPlaybackDiagnostic(event: "playbackFailure", error: error, errorLogCode: log?.statusCode)
    if services.compatibility.reconnectsAvPlayer, let source = lastSource,
       YlAvPlayerRecoveryPolicy.shouldReconnect(
         source: source,
         usesResourceLoader: hlsResourceLoader != nil,
         hasBeenReady: hasBeenReady,
         playRequested: playRequested,
         error: error,
         errorLogDomain: log?.domain,
         errorLogStatusCode: log?.statusCode
       ), scheduleLiveReconnect(source: source) {
      return
    }

    failureGate.markTerminal(generation: generation)
    status = "error"
    let category = errorCategory(error)
    let diagnostic = YlAvPlayerRecoveryPolicy.diagnostic(
      error: error,
      errorDomain: log?.domain,
      statusCode: log?.statusCode,
      uri: log?.uri
    )
    // A decoder/container diagnosis must not be replaced by an unrelated
    // parallel resource failure. Loader state belongs to this item generation.
    let upstreamFailure = ["network", "source"].contains(category) ? hlsResourceLoader?.upstreamFailure : nil
    let transportFailure = category == "network" ? error.map { YlNetworkByteSource.transportError($0) } : nil
    let details = upstreamFailure ?? transportFailure ?? NativePlayerError(
      category: category,
      code: error.map { "avplayer.\($0.code)" } ?? "avplayer.failed",
      message: "AVPlayer playback failed.",
      diagnostic: diagnostic
    )
    currentError = details
    emit(.failure(details))
    emitState(error: details)
  }

  @objc private func displayLinkTick() {
    guard !disposed, !airPlayActive, videoOutputConfigured, textureId >= 0, player.currentItem != nil else { return }
    let generation = itemGeneration
    var framePublished = false
    defer { observeVideoProgress(framePublished: framePublished) }
    let itemTime = videoOutput.itemTime(forHostTime: CACurrentMediaTime())
    guard videoOutput.hasNewPixelBuffer(forItemTime: itemTime) else { return }
    if services.compatibility.reconnectsAvPlayer { liveReconnectController.markFirstFrame() }
    if let reconnect = awaitingReconnectFrame {
      metricsCollector.observe(.reconnect(id: reconnect)); awaitingReconnectFrame = nil
    }
    guard let buffer = copyPixelBuffer()?.takeRetainedValue() else { return }
    let frameGeometry = YlVideoGeometryResolver.avPlayer(pixelBuffer: buffer,
      rotationDegrees: videoGeometry?.rotationDegrees ?? 0)
    let geometryChanged = frameGeometry.map {
      videoGeometry?.encodedSize != $0.encodedSize ||
        videoGeometry?.displaySize != $0.displaySize ||
        videoGeometry?.pixelAspectRatio != $0.pixelAspectRatio
    } ?? false
    if let frameGeometry { videoGeometry = frameGeometry }
    if geometryChanged { emitState() }
    // Current-Period reconciliation can synchronously install automatic output.
    guard generation == itemGeneration else { return }
    services.textureOutput.publish(buffer)
    recoveryOutputWindow.observe(time: ProcessInfo.processInfo.systemUptime,
      position: CMTimeGetSeconds(player.currentTime()), generation: generation,
      width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer),
      playing: active && playRequested && player.rate > 0 && pendingUserSeek == nil && pendingRuntimeResume == nil)
    framePublished = true
    #if os(iOS)
    // presentationSize can still describe the previous rendition on
    // this tick. Use the frame just published, before the next periodic
    // check lets another speculative segment start.
    if geometryChanged, firstFrameSent, active, playRequested, pendingUserSeek == nil,
       pendingRuntimeResume == nil, player.timeControlStatus == .playing, isAdaptiveHls,
       let item = player.currentItem, let size = frameGeometry?.encodedSize,
       automaticHighVideo(size: size), hlsResourceLoader?.canPaceHighVideo == true {
      updateForwardBuffer(item, checkAhead: true, publishedHighFrame: true)
    }
    #endif
    if !firstFrameSent {
      firstFrameSent = true
      if let item = player.currentItem { updateForwardBuffer(item) }
      firstFrameDurationMs = elapsedMilliseconds(since: openStartedAt)
      let size = hasDashDimensionLimits ? (videoGeometry?.finalDisplaySize ?? .zero) : (player.currentItem?.presentationSize ?? .zero)
      emit(.firstFrame(width: size.width > 0 ? Int(size.width) : nil, height: size.height > 0 ? Int(size.height) : nil))
      emitState()
      refreshStallWatchdog()
    }
  }

  private func observeVideoProgress(framePublished: Bool) {
    guard !airPlayActive, active, playRequested, firstFrameSent,
          player.currentItem?.status == .readyToPlay,
          status != "completed", status != "error" else {
      videoProgressProbe.reset()
      return
    }
    guard let observation = videoProgressProbe.observe(enabled: true,
      framePublished: framePublished, positionMs: milliseconds(player.currentTime()),
      nowMs: YlAppleSafeDiagnostics.nowMilliseconds(),
      timeoutMs: configuration.network.readTimeoutMs) else { return }
    recordPlaybackDiagnostic(event: observation.kind.rawValue, observation: observation)
  }

  /// Only package-owned labels and numeric state are logged. Never interpolate
  /// source URLs, request IDs/headers, NSError descriptions or error-log URIs.
  private func recordPlaybackDiagnostic(event: String,
    observation: YlAvPlayerVideoProgressProbe.Observation? = nil,
    error: NSError? = nil, errorLogCode: Int? = nil) {
    let item = player.currentItem
    let positionMs = observation?.positionMs ?? milliseconds(player.currentTime()) ?? -1
    let loadedEndMs = item?.loadedTimeRanges.last
      .flatMap { milliseconds(CMTimeRangeGetEnd($0.timeRangeValue)) } ?? -1
    var errorCodes = [Int]()
    var underlying = error
    for _ in 0..<8 {
      guard let current = underlying else { break }
      errorCodes.append(current.code)
      underlying = current.userInfo[NSUnderlyingErrorKey] as? NSError
    }
    NSLog("%@", "[YLPlayer][AVPlayer] event=\(event) player=\(playerId) item=\(itemGeneration)"
      + " positionMs=\(positionMs) frameGapMs=\(observation?.frameGapMs ?? -1)"
      + " timelineGapMs=\(observation?.timelineGapMs ?? -1)"
      + " timeControl=\(player.timeControlStatus.rawValue) itemStatus=\(item?.status.rawValue ?? -1)"
      + " rate=\(player.rate) bufferEmpty=\(item?.isPlaybackBufferEmpty ?? false)"
      + " likelyToKeepUp=\(item?.isPlaybackLikelyToKeepUp ?? false) loadedEndMs=\(loadedEndMs)"
      + " headeredHls=\(hlsResourceLoader != nil) errorCodes=\(errorCodes) errorLogCode=\(errorLogCode ?? 0)")
  }

  private func refreshStallWatchdog() {
    let generation = itemGeneration
    let network = configuration.network
    // A ready DASH item can continue fetching segments after one read expires.
    // Leave AVPlayer waiting on the same timeline for the configured retry windows.
    let canResumeDash = services.platform == .ios && dashVideoCatalog != nil
      && firstFrameSent && !sourceIsLive && !airPlayActive
      && player.currentItem?.status == .readyToPlay
    let timeoutMs = canResumeDash
      ? network.readTimeoutMs * Int64(network.maxRetries + 1)
      : network.readTimeoutMs
    stallWatchdog.update(
      active: active && pendingRuntimeResume == nil,
      wantsToPlay: playRequested,
      hasCurrentItem: player.currentItem != nil,
      timeControlStatus: player.timeControlStatus,
      playbackStatus: status,
      firstFrameSent: firstFrameSent || airPlayActive,
      timeoutMs: timeoutMs,
      waitingReason: player.reasonForWaitingToPlay?.rawValue
    ) { [weak self] error in
      self?.handleStallTimeout(error, generation: generation)
    }
  }

  private func handleStallTimeout(
    _ error: NativePlayerError,
    generation: UInt64
  ) {
    guard pendingRuntimeResume == nil, failureGate.begin(generation: generation),
          failureGate.finish(
            generation: generation,
            currentGeneration: itemGeneration
          ), !disposed, active else {
      return
    }
    recordPlaybackDiagnostic(event: "stallTimeout")
    // A denied resource can leave AVFoundation waiting for an alternate rendition.
    // If none produced a first frame by the deadline, report the origin's refusal.
    let upstream = firstFrameSent ? nil : hlsResourceLoader?.upstreamFailure
    let denial = upstream?.code == "network.http_forbidden" ? upstream : nil
    // A silent read stall is recoverable just like an explicit network timeout.
    // Keep playback intent and the last frame until native retries are exhausted.
    if denial == nil, services.compatibility.reconnectsAvPlayer, let source = lastSource,
       YlAvPlayerRecoveryPolicy.shouldReconnect(
         source: source,
         usesResourceLoader: hlsResourceLoader != nil,
         hasBeenReady: hasBeenReady,
         playRequested: playRequested,
         error: NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut),
         errorLogDomain: nil,
         errorLogStatusCode: nil
       ), scheduleLiveReconnect(source: source) {
      return
    }
    failureGate.markTerminal(generation: generation)
    stallWatchdog.cancel()
    playRequested = false
    player.pause()
    status = "error"
    let details = denial ?? error
    currentError = details
    emit(.failure(details))
    emitState(error: details)
  }

  // Raster callbacks may run off-main. Their immutable item authority and the
  // rejection latch share one lock; only the terminal event is queued to main.
  func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    framePolicyLock.lock()
    guard let policy = framePolicy, !policy.blocked, !policy.awaitingResumeSeek else { framePolicyLock.unlock(); return nil }
    let rotation = policy.rotation, seekRevision = policy.seekRevision
    let fixedTrack = policy.fixedTrack, catalog = policy.catalog
    framePolicyLock.unlock()
    let itemTime = policy.output.itemTime(forHostTime: CACurrentMediaTime())
    guard policy.output.hasNewPixelBuffer(forItemTime: itemTime),
          let buffer = policy.output.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: nil)
    else { return nil }
    let caps = policy.constraints
    let geometry = YlVideoGeometryResolver.avPlayer(pixelBuffer: buffer, rotationDegrees: rotation)
    if let fixed = fixedTrack {
      let framePosition = microseconds(itemTime) ?? 0
      let available = catalog?.tracks(at: framePosition).contains { $0.id == fixed.id } == true
      guard available else {
        DispatchQueue.main.async { [weak self] in
          guard let self, self.itemGeneration == policy.generation, self.userSeekRevision == seekRevision else { return }
          self.emitState()
        }
        return nil
      }
      guard geometry?.encodedSize.width == CGFloat(fixed.width ?? 0),
            geometry?.encodedSize.height == CGFloat(fixed.height ?? 0) else {
        scheduleVideoConstraintFailure(generation: policy.generation, seekRevision: seekRevision)
        return nil
      }
    }
    let permitted = Self.permits(geometry, constraints: caps)
    framePolicyLock.lock()
    guard framePolicy === policy, !policy.blocked, !policy.awaitingResumeSeek, policy.rotation == rotation, policy.seekRevision == seekRevision else { framePolicyLock.unlock(); return nil }
    if !permitted { policy.blocked = true }
    else { policy.measuredGeometry = geometry }
    framePolicyLock.unlock()
    guard permitted else {
      // This current-authority violation already latched blocked under the lock.
      // A later seek must not suppress its terminal notification.
      scheduleVideoConstraintFailure(generation: policy.generation)
      return nil
    }
    return Unmanaged.passRetained(buffer)
  }

  private func refreshFramePolicy() {
    let constraints = lastSource.map { YlSourceRouter.route($0) == .dashHls } == true
      ? qualityConstraint : .unconstrained
    framePolicyLock.lock()
    if let policy = framePolicy, policy.generation == itemGeneration, policy.output === videoOutput {
      policy.rotation = videoGeometry?.rotationDegrees ?? 0
    } else {
      let blocked = framePolicy.map { $0.generation == itemGeneration && $0.blocked } ?? false
      let measured = framePolicy.flatMap { $0.generation == itemGeneration ? $0.measuredGeometry : nil }
      framePolicy = FramePolicy(output: videoOutput, generation: itemGeneration,
        constraints: constraints, rotation: videoGeometry?.rotationDegrees ?? 0)
      framePolicy?.blocked = blocked
      framePolicy?.measuredGeometry = measured
    }
    framePolicy?.fixedTrack = videoSelection.fixedTrackId.flatMap { id in
      dashVideoCatalog?.tracks(at: confirmedDashPositionUs).first { $0.id == id }
    }
    framePolicy?.catalog = dashVideoCatalog
    framePolicy?.seekRevision = userSeekRevision
    framePolicy?.awaitingResumeSeek = pendingRuntimeResume != nil || pendingUserSeek != nil
      || (videoSelection.fixedTrackId != nil && unconfirmedFixedLanding)
    framePolicyLock.unlock()
  }

  private static func permits(_ geometry: YlVideoGeometry?, constraints: YlAppleVideoConstraints) -> Bool {
    guard constraints.maxWidth != nil || constraints.maxHeight != nil else { return true }
    guard let size = geometry?.finalDisplaySize, size.width.isFinite, size.height.isFinite,
          size.width > 0, size.height > 0 else { return false }
    return (constraints.maxWidth.map { CGFloat($0) >= size.width } ?? true)
      && (constraints.maxHeight.map { CGFloat($0) >= size.height } ?? true)
  }

  private var hasDashDimensionLimits: Bool {
    lastSource.map { YlSourceRouter.route($0) == .dashHls } == true
      && (qualityConstraint.maxWidth != nil || qualityConstraint.maxHeight != nil)
  }

  private func scheduleVideoConstraintFailure(generation: UInt64, seekRevision: UInt64? = nil) {
    DispatchQueue.main.async { [weak self] in
      guard let self, !self.disposed, self.itemGeneration == generation,
        seekRevision.map({ self.userSeekRevision == $0 }) ?? true else { return }
      self.failVideoConstraints(generation: generation)
    }
  }

  private func failVideoConstraints(generation: UInt64, error: NativePlayerError = YlAppleVideoConstraints.unsupportedOutput) {
    guard generation == itemGeneration, !disposed, status != "error" else { return }
    framePolicyLock.lock(); framePolicy?.blocked = true; framePolicyLock.unlock()
    failureGate.markTerminal(generation: generation)
    stallWatchdog.cancel()
    displayLink?.isPaused = true
    playRequested = false
    player.pause()
    status = "error"
    currentError = error
    emit(.failure(error))
    emitState(error: error)
  }

  func seekToLiveEdge() throws {
    automaticLiveCatchUpAllowed = true
    try checkAlive(); guard !stopped else { return }
    guard sourceIsLive || isIndefinite(player.currentItem?.duration) else {
      throw NativePlayerError(
        category: "source",
        code: "source.not_live",
        message: "The current source is not live."
      )
    }
    videoProgressProbe.reset()
    if !active {
      resumeAtLiveEdge = true
      emitState()
      return
    }
    guard let range = player.currentItem?.seekableTimeRanges.last?.timeRangeValue else {
      resumeAtLiveEdge = true
      player.seek(to: .positiveInfinity)
      return
    }
    player.seek(to: CMTimeRangeGetEnd(range), toleranceBefore: .zero, toleranceAfter: .zero)
    resumeAtLiveEdge = false
  }

  func selectAudioTrack(_ trackId: String, cancellationToken: YlOpenCancellationToken? = nil) throws {
    try checkAlive(); guard !stopped else { return }
    try cancellationToken?.throwIfCancelled()
    guard let option = audioOptions[trackId] else {
      throw NativePlayerError(
        category: "source",
        code: "track.not_found",
        message: "The requested audio track is unavailable."
      )
    }
    #if os(iOS)
    if selectedAudioTrackId != trackId { hlsResourceLoader?.discardPlaybackBuffer() }
    #endif
    selectedAudioTrackId = trackId
    guard let item = player.currentItem,
          let group = audioGroup
    else {
      emitState()
      return
    }
    item.select(option, in: group)
    try rebuildAudioTracks(item)
    emitState()
  }

  func setVideoConstraints(_ constraint: YlAppleVideoConstraints) throws {
    try checkAlive()
    _ = try YlFallbackQualityConstraint(validating: constraint)
    if let source = lastSource, YlSourceRouter.route(source) == .dashHls,
       constraint != qualityConstraint { throw YlAppleVideoConstraints.reloadRequired }
    #if os(iOS)
    if constraint != qualityConstraint { hlsResourceLoader?.discardPlaybackBuffer() }
    #endif
    qualityConstraint = constraint
    guard let item = player.currentItem else { return }
    applyQualityConstraint(constraint, to: item)
  }

  private func applyQualityConstraint(_ constraint: YlAppleVideoConstraints, to item: AVPlayerItem) {
    item.preferredPeakBitRate = constraint.maxBitrate.map(Double.init) ?? 0
    let width = constraint.maxWidth.map(Double.init)
    let height = constraint.maxHeight.map(Double.init)
    guard width != nil || height != nil else {
      item.preferredMaximumResolution = .zero
      return
    }
    let resolvedWidth = CGFloat(width ?? 100_000)
    let resolvedHeight = CGFloat(height ?? 100_000)
    item.preferredMaximumResolution = CGSize(width: resolvedWidth, height: resolvedHeight)
  }

  @discardableResult
  func applyMetadataGeometry(_ geometry: YlVideoGeometry?, hasVideoTracks: Bool) -> Bool {
    if videoSelection.fixedTrackId != nil { return true }
    guard hasDashDimensionLimits else {
      if let geometry { videoGeometry = geometry }
      return true
    }
    // Missing HLS tracks are normal; an existing track with invalid transform
    // evidence cannot authorize a new display geometry for constrained output.
    guard hasVideoTracks else { return true }
    // Seeking gates raster output, not valid metadata or audio-group discovery.
    framePolicyLock.lock()
    guard let policy = framePolicy, !policy.blocked else { framePolicyLock.unlock(); return false }
    let resolved: YlVideoGeometry?
    if let geometry, let measured = policy.measuredGeometry {
      resolved = YlVideoGeometry(encodedSize: measured.encodedSize, cleanAperture: measured.cleanAperture,
        displaySize: measured.displaySize, pixelAspectRatio: measured.pixelAspectRatio,
        rotationDegrees: geometry.rotationDegrees)
    } else { resolved = geometry }
    guard Self.permits(resolved, constraints: policy.constraints) else {
      policy.blocked = true
      framePolicyLock.unlock()
      scheduleVideoConstraintFailure(generation: policy.generation)
      return false
    }
    policy.rotation = resolved?.rotationDegrees ?? 0
    framePolicyLock.unlock()
    videoGeometry = resolved
    return true
  }

  private var isAdaptiveHls: Bool {
    guard let source = lastSource, let url = source.url else { return false }
    return YlEngineRouter.resolvedFormat(source, url: url) == .hls
  }

  private func loadMetadata(_ item: AVPlayerItem, generation: UInt64) {
    guard metadataTask == nil else { return }
    // State publication must never synchronously inspect a network asset. On
    // merged Flutter threads that also blocks the app's loopback HTTP server.
    metadataTask = Task { @MainActor [weak self, weak item] in
      guard let item else { return }
      do {
        let tracks = try await item.asset.loadTracks(withMediaType: .video)
        var catalog = [YlNativeTrack]()
        var geometry: YlVideoGeometry?
        var selectedFormat: CMVideoFormatDescription?
        for (index, track) in tracks.enumerated() {
          let (size, transform, bitrate, formats) = try await track.load(
            .naturalSize, .preferredTransform, .estimatedDataRate, .formatDescriptions)
          try Task.checkCancellation()
          let display = size.applying(transform)
          catalog.append(YlNativeTrack(id: "video-\(index)", kind: .video,
            bitrate: Int(bitrate), width: Int(abs(display.width)),
            height: Int(abs(display.height)), isSelected: true))
          if index == 0 {
            selectedFormat = formats.first
            geometry = YlVideoGeometryResolver.avPlayer(
              presentationSize: item.presentationSize, naturalSize: size,
              preferredTransform: transform, format: formats.first)
          }
        }
        guard let self, self.isCurrent(item, generation: generation) else { return }
        if self.services.nativeViewType != nil {
          // Adaptive HLS can change precision after its initial track metadata.
          // Keep that output at 10 bits; fixed SDR files retain the 8-bit path.
          let adaptive = self.isAdaptiveHls
          if selectedFormat.map(YlHDRVideoPolicy.isHDR) == true || adaptive {
            let pixelFormat = selectedFormat.map(YlHDRVideoPolicy.pixelFormat)
            let hdrPixelFormat = pixelFormat == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
              ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            if self.videoOutputPixelFormat != hdrPixelFormat {
              item.remove(self.videoOutput)
              self.videoOutputPixelFormat = hdrPixelFormat
              self.videoOutput = self.makeVideoOutput([
                kCVPixelBufferPixelFormatTypeKey as String: hdrPixelFormat,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
              ])
              item.add(self.videoOutput)
            }
          }
          self.videoOutputConfigured = true
        }
        // Do not erase frame-measured HLS geometry when the asset has no tracks.
        guard self.applyMetadataGeometry(geometry, hasVideoTracks: !tracks.isEmpty) else { return }
        self.applyMetadataVideoTracks(catalog, for: item)
        self.refreshFramePolicy()
        self.emitState()
        let group = try await item.asset.loadMediaSelectionGroup(for: .audible)
        try Task.checkCancellation()
        guard self.isCurrent(item, generation: generation) else { return }
        self.audioGroup = group
        try self.rebuildAudioTracks(item)
        self.emitState()
      } catch {
        guard !Task.isCancelled, let self,
              self.isCurrent(item, generation: generation) else { return }
        self.handleFailure(error, item: item, generation: generation)
      }
    }
  }

  func applyMetadataVideoTracks(_ tracks: [YlNativeTrack], for item: AVPlayerItem) {
    guard player.currentItem === item, dashVideoCatalog == nil else { return }
    videoTracks = tracks
  }

  private func rebuildAudioTracks(_ item: AVPlayerItem) throws {
    guard let group = audioGroup else {
      guard selectedAudioTrackId == nil else {
        throw NativePlayerError(category: "source", code: "track.not_found", message: "The requested audio track is unavailable.")
      }
      guard dashAudioCatalog?.isEmpty != false else { throw YlDashBounds.unsupported }
      audioOptions = [:]; audioTracks = []
      emit(.tracksChanged(audio: audioTracks, video: videoTracks)); return
    }
    let options = group.options
    guard options.count <= 128 else { throw YlDashBounds.unsupported }
    let ids: [String]
    if let catalog = dashAudioCatalog {
      // HLS NAME is exposed through common title metadata. displayName is only
      // an exact-token fallback, never a language or localized-label heuristic.
      let names = options.map { option in
        [option.displayName] + option.commonMetadata.filter { $0.commonKey == .commonKeyTitle }.compactMap(\.stringValue)
      }
      ids = try YlDashAudioOptionMapping.identities(names: names, catalog: catalog)
    } else {
      ids = try audioIdentityRegistry.identities(options: options,
        restore: { group.mediaSelectionOption(withPropertyList: $0) },
        encode: { $0.propertyList() })
    }
    let mapped = Dictionary(uniqueKeysWithValues: zip(ids, options))
    if let selectedAudioTrackId {
      guard let option = mapped[selectedAudioTrackId] else {
        throw NativePlayerError(category: "source", code: "track.not_found", message: "The requested audio track is unavailable.")
      }
      item.select(option, in: group)
    }
    let selected = item.currentMediaSelection.selectedMediaOption(in: group)
    let tracks = zip(ids, options).map { id, option -> YlNativeTrack in
      var track = dashAudioCatalog?.first { $0.id == id } ?? YlNativeTrack(id: id, kind: .audio,
        label: option.displayName, language: option.extendedLanguageTag ?? option.locale?.identifier)
      track.isSelected = selected == option
      return track
    }
    audioOptions = mapped
    audioTracks = dashAudioCatalog == nil ? tracks : tracks.sorted { $0.id < $1.id }
    emit(.tracksChanged(audio: audioTracks, video: videoTracks))
  }

  private func emit(_ event: YlNativeBackendEvent) {
    callbackBinding.emit(YlNativeBackendCallback(generation: channelGeneration, loadRequestId: lastSource?.loadRequestId, event: event))
  }

  // Access logs report actual transferred media bytes, but AVFoundation may
  // update them in batches. No observed/indicated bitrate is used as traffic.
  var networkBytesReceived: Int64? {
    guard lastSource?.url?.isFileURL == false, let item = player.currentItem else { return nil }
    // Custom HLS loads may replay cached bytes over loopback: count only the
    // origin URLSession callbacks, never AVPlayer's local proxy transfers.
    if let loader = hlsResourceLoader { return loader.trafficScope?.networkBytesReceived }
    guard let bytes = metricsCollector.accessLogNetworkBytes(item: item,
      transferred: item.accessLog()?.events.map(\.numberOfBytesTransferred) ?? []) else { return nil }
    let total = bytes.addingReportingOverflow(lastSource?.bufferScope?.networkBytesReceived ?? 0)
    return total.overflow ? Int64.max : total.partialValue
  }

  private func collectMetrics(liveOffsetMs: Int64?) -> YlNativeMetrics {
    if let ready = openDurationMs { metricsCollector.observe(.ready(durationMs: ready)) }
    if let frame = firstFrameDurationMs { metricsCollector.observe(.firstFrame(durationMs: frame)) }
    metricsCollector.observe(.playback(status))
    var metrics = metricsCollector.snapshot
    metrics.liveOffsetMs = liveOffsetMs
    metrics.networkBytesReceived = networkBytesReceived
    return metrics
  }

  func emitState() {
    emitState(error: nil)
  }

  private static func microsecondsFromMilliseconds(_ value: Int64) -> Int64 {
    let (result, overflow) = value.multipliedReportingOverflow(by: 1_000)
    return overflow ? Int64.max : result
  }

  private func currentPositionUs() -> Int64 {
    pendingRuntimeResume?.positionUs ?? (active ? (microseconds(player.currentTime()) ?? savedPositionUs) : savedPositionUs)
  }

  @discardableResult
  private func refreshDashVideoTracks(at positionUs: Int64) -> Bool {
    guard let dashVideoCatalog else { return false }
    if status == "error", videoSelection.fixedTrackId != nil { return false }
    let coherent = videoSelection.fixedTrackId == nil ? positionUs : confirmedPositionUs()
    if let id = videoSelection.fixedTrackId,
       pendingRuntimeResume == nil, pendingUserSeek == nil, !unconfirmedFixedLanding,
       !dashVideoCatalog.tracks(at: coherent).contains(where: { $0.id == id }),
       let source = lastSource {
      guard let automatic = automaticDashCandidate else {
        failVideoConstraints(generation: itemGeneration)
        return false
      }
      automaticDashCandidate = nil
      do {
        onAutomaticFallback?()
        try replaceActiveDash(source: source, prepared: automatic, selection: .init(reason: "trackUnavailable"))
      } catch {
        // Do not claim auto if the automatic item could not be installed.
        automatic.discard()
        failVideoConstraints(generation: itemGeneration)
      }
      return true
    }
    if pendingRuntimeResume == nil && pendingUserSeek == nil && !unconfirmedFixedLanding { confirmedDashPositionUs = coherent }
    let tracks = dashVideoCatalog.tracks(at: coherent)
    guard tracks.count != videoTracks.count || !zip(tracks, videoTracks).allSatisfy({
      $0.id == $1.id && $0.codec == $1.codec && $0.isSelected == $1.isSelected
    }) else { return false }
    videoTracks = tracks
    emit(.tracksChanged(audio: audioTracks, video: videoTracks))
    return true
  }

  private func emitState(error: NativePlayerError?, positionUs sampledPositionUs: Int64? = nil) {
    guard !disposed, !resetting else { return }
    let item = player.currentItem
    let positionUs = sampledPositionUs ?? currentPositionUs()
    let positionMs = positionUs / 1_000
    let generation = itemGeneration
    refreshDashVideoTracks(at: positionUs)
    guard generation == itemGeneration else { return }
    let durationMs = milliseconds(item?.duration)
    let loadedEndMs = item?.loadedTimeRanges.last
      .map { milliseconds(CMTimeRangeGetEnd($0.timeRangeValue)) ?? 0 } ?? 0
    let seekableRange = item?.seekableTimeRanges.last?.timeRangeValue
    let dvrStartMs = seekableRange.flatMap { milliseconds($0.start) }
    let dvrEndMs = seekableRange.flatMap { milliseconds(CMTimeRangeGetEnd($0)) }
    let live = sourceIsLive || isIndefinite(item?.duration)
    let liveOffsetMs = live ? dvrEndMs.map { max(0, $0 - positionMs) } : nil
    let size = hasDashDimensionLimits ? (videoGeometry?.finalDisplaySize ?? .zero) : (item?.presentationSize ?? .zero)
    emit(.state(YlNativeState(
      status: status, positionMs: positionMs, durationMs: durationMs,
      bufferedPositionMs: loadedEndMs, isLive: live,
      isSeekable: seekableRange != nil,
      isAtLiveEdge: liveOffsetMs.map { $0 <= 2_000 } ?? false,
      liveOffsetMs: liveOffsetMs, dvrStartMs: dvrStartMs, dvrEndMs: dvrEndMs,
      videoWidth: size.width > 0 ? Int(size.width) : nil,
      videoHeight: size.height > 0 ? Int(size.height) : nil,
      engine: .avPlayer, isHardwareDecoding: false, decoderName: nil,
      audioTracks: audioTracks, videoTracks: videoTracks,
      metrics: collectMetrics(liveOffsetMs: liveOffsetMs),
      error: error ?? currentError, geometry: videoGeometry, videoSelection: videoSelection, livePlayback: livePlaybackState(live))))
  }

  /// One native sample owns output geometry, buffer, counters and item authority.
  /// Ambiguous geometry or a non-legacy DASH path has no recovery authority.
  var dashRecoveryItemGeneration: UInt64 { itemGeneration }
  func dashRecoverySample(now: Double, intentRevision: UInt64, credentialRevision: UInt64) -> YlDashAutoRecoveryPolicy.Sample? {
    if recoveryOutputIntent != intentRevision || recoveryOutputCredential != credentialRevision {
      recoveryOutputWindow = .init()
      recoveryOutputIntent = intentRevision; recoveryOutputCredential = credentialRevision
    }
    guard let item = player.currentItem, let source = lastSource,
      let catalog = dashVideoCatalog, hlsResourceLoader != nil,
      !source.isLive, !source.airPlay, source.drm == nil,
      YlSourceRouter.route(source) == .dashHls else { return nil }
    let position = CMTimeGetSeconds(player.currentTime())
    let duration = CMTimeGetSeconds(item.duration)
    guard position.isFinite, position >= 0, duration.isFinite, duration > 0 else { return nil }
    let audioBandwidth = dashAudioCatalog?.compactMap(\.bitrate).max() ?? 0
    let tracks = catalog.tracks(at: currentPositionUs())
    let variants: [YlDashAutoRecoveryPolicy.Variant] = tracks.compactMap { track in
      guard let width = track.width, let height = track.height, let bitrate = track.bitrate,
            width > 0, height > 0, bitrate > 0, audioBandwidth >= 0 else { return nil }
      return .init(id: track.id, width: width, height: height, bandwidth: Double(bitrate) + Double(audioBandwidth))
    }.sorted { $0.id < $1.id }
    let matches = variants.filter { Double($0.width) == item.presentationSize.width && Double($0.height) == item.presentationSize.height }
    let current = matches.count == 1 ? matches[0] : nil
    let logs = item.accessLog()?.events ?? []
    var bytes: Int64 = 0, requests = 0, overdue = 0
    for log in logs {
      let b = bytes.addingReportingOverflow(log.numberOfBytesTransferred)
      let r = requests.addingReportingOverflow(log.numberOfMediaRequests)
      let o = overdue.addingReportingOverflow(log.downloadOverdue)
      guard !b.overflow, !r.overflow, !o.overflow else { return nil }
      bytes = b.partialValue; requests = r.partialValue; overdue = o.partialValue
    }
    var foreground = false
    #if os(iOS)
    foreground = UIApplication.shared.applicationState == .active
    #endif
    let allowed = current != nil && foreground && active && !stopped && !disposed && currentError == nil && firstFrameSent
      && playRequested && player.rate > 0 && desiredRate == 1 && item.status == .readyToPlay
      && item.isPlaybackLikelyToKeepUp && pendingUserSeek == nil && pendingRuntimeResume == nil
      && qualityConstraint == .unconstrained && videoSelection.fixedTrackId == nil
      && item.preferredPeakBitRate == 0 && item.preferredMaximumResolution == .zero
      && !player.isExternalPlaybackActive
    if !allowed { recoveryOutputWindow = .init() }
    let target = variants.max { $0.bandwidth < $1.bandwidth }
    let proof = target.map { recoveryOutputWindow.evidence(now: now, generation: itemGeneration,
      width: $0.width, height: $0.height) } ?? (count: 0, seconds: 0, start: nil)
    return .init(time: now, generation: itemGeneration, allowed: allowed,
      catalog: variants, current: current, position: position, remaining: duration - position,
      bufferAhead: YlDashAutoRecoveryPolicy.contiguousAhead(position: position, ranges: item.loadedTimeRanges.map {
        (CMTimeGetSeconds($0.timeRangeValue.start), CMTimeGetSeconds(CMTimeRangeGetEnd($0.timeRangeValue)))
      }), bytes: bytes, transfer: logs.reduce(0) { $0 + $1.transferDuration }, requests: requests, overdue: overdue,
      intentRevision: intentRevision, credentialRevision: credentialRevision,
      highFrameCount: proof.count, highFrameSeconds: proof.seconds, highFrameStart: proof.start)
  }

  private func emitStateDelta() {
    guard !disposed, !stopped, !resetting else { return }
    let item = player.currentItem
    let positionUs = currentPositionUs()
    let generation = itemGeneration
    if refreshDashVideoTracks(at: positionUs) {
      guard generation == itemGeneration else { return }
      // One sample owns both timeline and catalog, including fractional-ms edges.
      emitState(error: nil, positionUs: positionUs)
      return
    }
    let positionMs = positionUs / 1_000
    let loadedEndMs = item?.loadedTimeRanges.last
      .map { milliseconds(CMTimeRangeGetEnd($0.timeRangeValue)) ?? 0 } ?? 0
    let seekableRange = item?.seekableTimeRanges.last?.timeRangeValue
    let live = sourceIsLive || isIndefinite(item?.duration)
    let dvrEndMs = seekableRange.flatMap { milliseconds(CMTimeRangeGetEnd($0)) }
    let liveOffsetMs = live ? dvrEndMs.map { max(0, $0 - positionMs) } : nil
    let now = CACurrentMediaTime()
    let action = YlLiveCatchUpPolicy.action(lowLatency: liveMode == .lowLatency,
      playing: playRequested, active: active && !stopped,
      automaticEdgeAllowed: automaticLiveCatchUpAllowed, requestedRate: desiredRate,
      offsetMs: liveOffsetMs, targetMs: 2_000, hasSeekableWindow: seekableRange != nil,
      maySeek: lastLiveCatchUpSeek.map { now - $0 >= 30 } ?? true)
    switch action {
    case .none: break
    case .rate(let rate):
      if player.rate != 0 { player.rate = rate; liveCatchUpRate = rate != desiredRate }
    case .edge:
      if let start = seekableRange.flatMap({ milliseconds($0.start) }), let end = dvrEndMs,
         let target = YlLiveCatchUpPolicy.catchUpPosition(startMs: start, endMs: end, targetMs: 2_000) {
        lastLiveCatchUpSeek = now
        videoProgressProbe.reset()
        player.seek(to: CMTime(value: target, timescale: 1_000), toleranceBefore: .zero, toleranceAfter: .zero)
      }
    }
    emit(.delta(YlNativeTimelineDelta(positionMs: positionMs,
      bufferedPositionMs: loadedEndMs,
      isAtLiveEdge: liveOffsetMs.map { $0 <= 2_000 } ?? false,
      liveOffsetMs: liveOffsetMs,
      metrics: collectMetrics(liveOffsetMs: liveOffsetMs))))
  }

  func dispose() {
    removeAudioRouteObserver()
    airPlayObservation?.invalidate(); airPlayObservation = nil
    guard !disposed else { return }
    disposed = true
    cancelLiveReconnect()
    displayLink?.invalidate()
    displayLink = nil
    removeItemObservers()
    timeControlObservation?.invalidate()
    timeControlObservation = nil
    if let observer = periodicObserver {
      player.removeTimeObserver(observer)
      periodicObserver = nil
    }
    player.pause()
    removeCurrentItem(clearOutput: active)
    active = false
    stagedHls?.prepared.discard()
    stagedHls = nil
    lastSource = nil
    liveMode = nil
    liveModeRequestId = nil
    // The host owns the shared texture registration across backend replacement.
  }

  private func removeItemObservers() {
    #if os(iOS)
    vodRefillObservation = nil
    liveRefillObservation = nil
    if let observer = liveStallObserver { notificationCenter.removeObserver(observer) }
    if let observer = liveInterruptionObserver { notificationCenter.removeObserver(observer) }
    liveStallObserver = nil
    liveInterruptionObserver = nil
    #endif
    liveWindowObservation?.invalidate()
    liveWindowObservation = nil
    itemStatusObservation?.invalidate()
    itemStatusObservation = nil
    if let observer = endObserver { NotificationCenter.default.removeObserver(observer) }
    if let observer = failedObserver { NotificationCenter.default.removeObserver(observer) }
    endObserver = nil
    failedObserver = nil
  }

  private func removeCurrentItem(releaseReplacement: Bool = true, clearOutput: Bool = true, preserveDashCatalog: Bool = false, preserveAudioIdentity: Bool = false) {
    #if os(iOS)
    lastActiveRefill = nil
    vodPauseCheck = nil
    vodRestartPosition = nil
    resumedHighStart = nil
    fallbackRefill = .init()
    #endif
    _ = networkBytesReceived
    automaticDashCandidate?.discard(); automaticDashCandidate = nil
    fixedRecoveryDeadline?.cancel(); fixedRecoveryDeadline = nil
    unconfirmedFixedLanding = false
    pendingRuntimeResume = nil
    pendingUserSeek = nil
    if !preserveDashCatalog { dashVideoCatalog = nil; dashAudioCatalog = nil }
    if !preserveAudioIdentity {
      audioIdentityRegistry.reset()
      selectedAudioTrackId = nil
    }
    framePolicyLock.lock(); framePolicy = nil; framePolicyLock.unlock()
    videoProgressProbe.reset()
    metadataTask?.cancel()
    metadataTask = nil
    videoGeometry = nil
    audioGroup = nil
    audioOptions.removeAll()
    audioTracks.removeAll()
    videoTracks.removeAll()
    if releaseReplacement { finishReplacement() }
    itemGeneration &+= 1
    stallWatchdog.cancel()
    failureGate.reset()
    removeItemObservers()
    displayLink?.isPaused = true
    #if DEBUG && YL_BOUND_AV
    boundAudio?.detach(); boundAudio = nil
    #endif
    player.currentItem?.remove(videoOutput)
    player.replaceCurrentItem(with: nil)
    if clearOutput { services.textureOutput.clear() }
    hlsResourceLoader?.cancelAll()
    hlsResourceLoader = nil
  }

  private func scheduleLiveReconnect(source: YlAppleSourceDescriptor, retainingAttempt: Bool = false) -> Bool {
    guard active,
          let delayMs = liveReconnectController.nextDelayMs() else {
      return false
    }

    // Explicit pause refresh shares the existing retry ledger. A successful
    // frame cannot replenish attempts already spent on user-driven refreshes.
    if retainingAttempt { liveReconnectController.retainAttempts(liveReconnectController.attempt) }
    status = "buffering"
    currentError = nil
    // Reconnect the same live source without flashing an empty texture between
    // items. The next frame replaces it; stop and source changes still clear it.
    removeCurrentItem(clearOutput: false, preserveAudioIdentity: true)
    let expectedGeneration = itemGeneration
    let reconnect = DispatchWorkItem { [weak self] in
      guard let self, !self.disposed, self.active,
            self.itemGeneration == expectedGeneration,
            self.liveReconnectController.shouldInstall(
              reconnectGeneration: expectedGeneration,
              currentGeneration: self.itemGeneration
            ) else {
        return
      }
      self.pendingLiveReconnect = nil
      do {
        try self.installItem(source, positionMs: 0)
        self.awaitingReconnectFrame = self.itemGeneration
        if self.playRequested {
          try self.startOutput()
        }
        self.emitState()
        self.refreshStallWatchdog()
      } catch {
        self.handleFailure(error)
      }
    }
    pendingLiveReconnect = reconnect
    DispatchQueue.main.asyncAfter(
      deadline: .now() + .milliseconds(Int(delayMs)),
      execute: reconnect
    )
    emitState()
    return true
  }

  private func cancelLiveReconnect() {
    pendingLiveReconnect?.cancel()
    pendingLiveReconnect = nil
    liveReconnectController.cancel()
    failureGate.reset()
  }

  private func isCurrent(_ item: AVPlayerItem, generation: UInt64) -> Bool {
    !disposed && active && generation == itemGeneration && item === player.currentItem
  }
}









private func errorCategory(_ error: NSError?) -> String {
  guard let error else { return "source" }
  if error.domain == NSURLErrorDomain {
    return "network"
  }
  if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError,
     underlying.domain == NSURLErrorDomain {
    return "network"
  }
  guard error.domain == AVFoundationErrorDomain else { return "source" }
  switch AVError.Code(rawValue: error.code) {
  case .decoderNotFound, .decoderTemporarilyUnavailable:
    return "decoderUnsupported"
  case .decodeFailed:
    return "decoderFailure"
  case .fileFormatNotRecognized, .invalidSourceMedia, .operationNotSupportedForAsset:
    return "container"
  default:
    return "source"
  }
}





func float(_ value: Any?) -> Float? {
  if let value = value as? NSNumber { return value.floatValue }
  return value as? Float
}

private func double(_ value: Any?) -> Double? {
  if let value = value as? NSNumber { return value.doubleValue }
  return value as? Double
}

private func microseconds(_ time: CMTime?) -> Int64? {
  guard let time, time.isNumeric, !time.isIndefinite else { return nil }
  let converted = CMTimeConvertScale(time, timescale: 1_000_000, method: .roundTowardZero)
  guard converted.isNumeric else { return nil }
  return max(0, converted.value)
}

private func milliseconds(_ time: CMTime?) -> Int64? {
  microseconds(time).map { $0 / 1_000 }
}

private func isIndefinite(_ time: CMTime?) -> Bool {
  guard let time else { return false }
  return time.isIndefinite || !time.isNumeric
}

private func elapsedMilliseconds(since start: CFTimeInterval?) -> Int64? {
  start.map { Int64((CACurrentMediaTime() - $0) * 1_000) }
}

private extension CMTime {
  init(milliseconds: Int64, preferredTimescale: CMTimeScale) {
    self.init(
      value: CMTimeValue(milliseconds) * CMTimeValue(preferredTimescale) / 1_000,
      timescale: preferredTimescale
    )
  }
}


/// Session-local option identities restored by the platform's property-list API.
/// New options never inherit a removed option's array-index identity.
struct YlAudioSelectionIdentityRegistry {
  private var records: [(String, Any)] = []
  private var next = 0
  mutating func reset() { records.removeAll() }
  mutating func identities<Option: Equatable>(options: [Option], restore: (Any) -> Option?, encode: (Option) -> Any) throws -> [String] {
    guard options.count <= 128 else { throw YlDashBounds.unsupported }
    let restored = records.compactMap { record -> (String, Option)? in
      restore(record.1).map { (record.0, $0) }
    }
    var used = Set<String>()
    var candidate: [(String, Any)] = []
    for option in options {
      let matches = restored.filter { $0.1 == option }
      guard matches.count <= 1 else { throw YlDashBounds.unsupported }
      let id: String
      if let match = matches.first { id = match.0 }
      else {
        guard next < Int.max else { throw YlDashBounds.unsupported }
        id = "audio-\(next)"; next += 1
      }
      guard used.insert(id).inserted else { throw YlDashBounds.unsupported }
      candidate.append((id, encode(option)))
    }
    records = candidate
    return candidate.map { $0.0 }
  }
}

/// Resolves compiler-owned NAME tokens without relying on AV option ordering.
enum YlDashAudioOptionMapping {
  static func identities(names: [[String]], catalog: [YlNativeTrack]) throws -> [String] {
    guard names.count == catalog.count else { throw YlDashBounds.unsupported }
    let expected = Set(catalog.map(\.id))
    guard expected.count == catalog.count else { throw YlDashBounds.unsupported }
    var used = Set<String>()
    return try names.map { values in
      let matches = Set(values).intersection(expected)
      guard matches.count == 1, let id = matches.first, used.insert(id).inserted else { throw YlDashBounds.unsupported }
      return id
    }
  }
}

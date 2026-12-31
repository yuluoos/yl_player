import yl_player_media_core
import AudioToolbox
import AVFAudio
#if os(macOS)
import CoreAudio
#endif
import Foundation
import YlFFmpegBridge

enum YlAudioFormatPolicy {
  static let usesInterleavedPCM = YlAppleCompatibility.current.usesInterleavedPCM

  static func byteCount(
    frameCount: Int,
    bytesPerFrame: Int,
    channelCount: Int
  ) -> Int {
    frameCount * bytesPerFrame * (usesInterleavedPCM ? 1 : channelCount)
  }
}

enum YlAudioCodec: Equatable {
  case aac
  case mp3
  case dts
  case ac3
  case eac3
  case flac
  case opus
  case vorbis
  case unsupported

  init(bridgeCodec: Int32) {
    switch Int(bridgeCodec) {
    case YLFCodecAAC: self = .aac
    case YLFCodecMP3: self = .mp3
    case YLFCodecDTS: self = .dts
    case YLFCodecAC3: self = .ac3
    case YLFCodecEAC3: self = .eac3
    case YLFCodecFLAC: self = .flac
    case YLFCodecOpus: self = .opus
    case YLFCodecVorbis: self = .vorbis
    default: self = .unsupported
    }
  }

  var label: String {
    switch self {
    case .aac: return "AAC"
    case .mp3: return "MP3"
    case .dts: return "DTS"
    case .ac3: return "AC-3"
    case .eac3: return "E-AC-3"
    case .flac: return "FLAC"
    case .opus: return "Opus"
    case .vorbis: return "Vorbis"
    case .unsupported: return "Compressed"
    }
  }
}

/// Resolve missing packet duration only for the inspected AAC-LC configuration.
/// AudioSpecificConfig's frameLengthFlag selects 1024 or 960 samples. Other
/// objects, absent bits and rate mismatches are not guessed for bounded timing.
struct YlAACLCConfiguration {
  let sampleRate: Int32
  let channelCount: Int32
  let framesPerPacket: Int
}

func ylInspectedAACLCConfiguration(cookie: Data) -> YlAACLCConfiguration? {
  var offset = 0
  func bits(_ count: Int) -> Int? {
    guard offset + count <= cookie.count * 8 else { return nil }
    var value = 0
    for _ in 0..<count {
      value = value * 2 + Int((cookie[cookie.startIndex + offset / 8] >> (7 - offset % 8)) & 1)
      offset += 1
    }
    return value
  }
  guard bits(5) == 2, let frequencyIndex = bits(4) else { return nil }
  let rates = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]
  let frequency: Int
  if frequencyIndex == 15 { guard let explicit = bits(24) else { return nil }; frequency = explicit }
  else { guard frequencyIndex < rates.count else { return nil }; frequency = rates[frequencyIndex] }
  guard frequency > 0, let channels = bits(4), (1...7).contains(channels),
        let shortFrame = bits(1), bits(1) == 0, bits(1) == 0 else { return nil }
  // Ordinary LC may carry an explicit backwards-compatible SBR sync extension.
  // Accept only a complete extension proving SBR absent; other objects, active
  // SBR/PS, truncation and nonzero/oversized trailing data are not plain LC.
  if cookie.count * 8 - offset > 7 {
    guard bits(11) == 0x2b7, bits(5) == 5, bits(1) == 0 else { return nil }
  }
  guard cookie.count * 8 - offset <= 7 else { return nil }
  while offset < cookie.count * 8 { guard bits(1) == 0 else { return nil } }
  return YlAACLCConfiguration(sampleRate: Int32(frequency), channelCount: Int32(channels == 7 ? 8 : channels),
    framesPerPacket: shortFrame == 0 ? 1024 : 960)
}

func ylBoundedAACPacketDurationUs(sampleRate: Double, cookie: Data) -> Int64? {
  guard sampleRate > 0, sampleRate.isFinite, let inspected = ylInspectedAACLCConfiguration(cookie: cookie),
        Double(inspected.sampleRate) == sampleRate else { return nil }
  return Int64((Double(inspected.framesPerPacket) * 1_000_000 / sampleRate).rounded(.up))
}

struct YlAudioStreamConfiguration: Equatable {
  let codec: YlAudioCodec
  let sampleRate: Double
  let channelCount: Int
  let magicCookie: Data
  let generation: UInt64
  var channelMask: UInt64 = 0
}

struct YlCompressedAudioPacket {
  var reservation: YlManagedBufferLedger.Token? = nil
  let data: Data
  let ptsUs: Int64
  let durationUs: Int64
  let generation: UInt64
  var skipSamples: UInt32 = 0
  var discardSamples: UInt32 = 0
  /// Decode earlier packets for codec history, but omit samples before this
  /// programme timestamp for Opus/Vorbis, Dolby, DTS and FLAC. For Dolby/DTS/
  /// FLAC, nil preserves packet PTS and all PCM for a caller-owned window (DASH).
  /// Opus/Vorbis retain their codec-specific initial policy. This is not a delay.
  var presentationStartUs: Int64? = nil
}

struct YlAudioBufferEstimate: Equatable {
  let durationUs: Int64
  let byteCount: Int
}

struct YlScheduledAudioBuffer {
  var reservation: YlManagedBufferLedger.Token? = nil
  let payload: AnyObject
  let ptsUs: Int64
  let durationUs: Int64
  let byteCount: Int
  let generation: UInt64
}

/// Trims Float32 PCM in place after decoding, preserving the original capacity
/// reservation. The first retained sample is at/after the target; returned PTS
/// rounds up to microseconds. Nil means the whole decoded block was preroll.
/// Checked arithmetic rejects invalid timestamps before indexing sample memory.
func ylTrimPCMToPresentationStart(_ pcm: AVAudioPCMBuffer, ptsUs: Int64, targetUs: Int64) throws -> Int64? {
  guard ptsUs != Int64.min, targetUs >= 0, pcm.format.sampleRate.isFinite,
        pcm.format.sampleRate > 0, pcm.format.sampleRate <= 384_000,
        pcm.format.sampleRate.rounded() == pcm.format.sampleRate,
        let data = pcm.floatChannelData else { throw YlAudioImplementationError.conversionFailed }
  guard ptsUs < targetUs else { return ptsUs }
  let rate = Int64(pcm.format.sampleRate)
  let difference = targetUs.subtractingReportingOverflow(ptsUs)
  guard !difference.overflow else { throw YlAudioImplementationError.conversionFailed }
  // Compare duration first: a distant seek cannot overflow sample arithmetic.
  let duration = (Int64(pcm.frameLength) * 1_000_000 + rate - 1) / rate
  guard difference.partialValue < duration else { return nil }
  let skip = (difference.partialValue * rate + 999_999) / 1_000_000
  guard skip < Int64(pcm.frameLength) else { return nil }
  let shifted = ptsUs.addingReportingOverflow((skip * 1_000_000 + rate - 1) / rate)
  guard !shifted.overflow else { throw YlAudioImplementationError.conversionFailed }
  let retained = Int(pcm.frameLength) - Int(skip), channels = Int(pcm.format.channelCount)
  if pcm.format.isInterleaved {
    memmove(data[0], data[0].advanced(by: Int(skip) * channels), retained * channels * MemoryLayout<Float>.size)
  } else {
    for channel in 0..<channels {
      memmove(data[channel], data[channel].advanced(by: Int(skip)), retained * MemoryLayout<Float>.size)
    }
  }
  pcm.frameLength = AVAudioFrameCount(retained)
  return shifted.partialValue
}

enum YlAudioEnqueueResult: Equatable {
  case scheduled
  case buffered
  case wouldExceedDuration
  case wouldExceedBytes
  case staleGeneration
}

/// Conservative queue reservation when Matroska omits packet duration. These
/// are the converters' hard output caps, not decoded durations or timestamps.
/// Actual PCM replaces this timing when conversion succeeds; unknown rates fail.
func ylBoundedPrerollPacketDurationUs(codec: YlAudioCodec, sampleRate: Double) -> Int64? {
  let frames: Int
  switch codec {
  case .opus:
    guard sampleRate == 48000 else { return nil }
    frames = YlOpusAudioConverter.maximumFrames
  case .vorbis:
    guard [44100.0, 48000.0].contains(sampleRate) else { return nil }
    frames = YlVorbisAudioConverter.maximumFrames
  default: return nil
  }
  return Int64(ceil(Double(frames) * 1_000_000 / sampleRate))
}

protocol YlAudioPacketConverting: AnyObject {
  var reservesOutputBuffers: Bool { get }
  var pcmFormat: AVAudioFormat? { get }
  func configure(stream: YlAudioStreamConfiguration) throws
  func estimateOutput(for packet: YlCompressedAudioPacket) -> YlAudioBufferEstimate
  func convert(packet: YlCompressedAudioPacket) throws -> YlScheduledAudioBuffer?
  func reset()
}

extension YlAudioPacketConverting {
  var reservesOutputBuffers: Bool { false }
  var pcmFormat: AVAudioFormat? { nil }
  func reset() {}
}

protocol YlAudioOutputDriving: AnyObject {
  var supportsTerminalCompletion: Bool { get }
  func setClockInvalidationHandler(_ handler: (() -> Void)?)
  func setInvalidationHandler(_ handler: (() -> Void)?)
  var volume: Float { get set }
  var rate: Float { get set }
  var presentationAudioTime: YlRenderedAudioTime? { get }
  var renderedAudioTime: YlRenderedAudioTime? { get }
  func configure(sampleRate: Double, channelCount: Int) throws
  func configure(sampleRate: Double, channelCount: Int, aligningClockDomains: Bool) throws
  func configure(format: AVAudioFormat) throws
  func configure(format: AVAudioFormat, aligningClockDomains: Bool) throws
  func schedule(_ buffer: YlScheduledAudioBuffer, completion: @escaping () -> Void)
  func schedule(_ buffer: YlScheduledAudioBuffer, callbacks: YlAudioOutputCallbacks)
  func schedule(_ buffer: YlScheduledAudioBuffer, mode: YlAudioOutputCompletionMode,
                callbacks: YlAudioOutputCallbacks)
  func play() throws
  func pause()
  func reset()
  func dispose()
}

extension YlAudioOutputDriving {
  func configure(sampleRate: Double, channelCount: Int, aligningClockDomains: Bool) throws {
    try configure(sampleRate: sampleRate, channelCount: channelCount)
  }
  func configure(format: AVAudioFormat, aligningClockDomains: Bool) throws {
    try configure(format: format)
  }
  var presentationAudioTime: YlRenderedAudioTime? { renderedAudioTime }
  // A legacy driver cannot supply independent rendered/terminal notifications.
  var supportsTerminalCompletion: Bool { false }
  func setInvalidationHandler(_ handler: (() -> Void)?) {}
  func setClockInvalidationHandler(_ handler: (() -> Void)?) {}

  func schedule(_ buffer: YlScheduledAudioBuffer, mode: YlAudioOutputCompletionMode,
                callbacks: YlAudioOutputCallbacks) {
    schedule(buffer, callbacks: callbacks)
  }

  // Existing outputs still signal both phases from their played-back callback.
  func schedule(_ buffer: YlScheduledAudioBuffer, callbacks: YlAudioOutputCallbacks) {
    schedule(buffer, completion: callbacks.playedBack)
  }

  func configure(format: AVAudioFormat) throws {
    try configure(sampleRate: format.sampleRate, channelCount: Int(format.channelCount))
  }
}

protocol YlAudioRendering: AnyObject {
  func configure(stream: YlAudioStreamConfiguration) throws
  func enqueue(packet: YlCompressedAudioPacket) throws -> YlAudioEnqueueResult
  func play() throws
  func pause()
  func seek(to positionUs: Int64)
  func setVolume(_ volume: Float)
  func setRate(_ rate: Float)
  func flush()
  func dispose()
}

final class YlAudioRenderer: YlAudioRendering {
  /// Installed only for the isolated candidate. Revoke before waiting on operations/native locks.
  var onClockControlBegin: (() -> Void)? {
    didSet {
      output.setClockInvalidationHandler(onClockControlBegin == nil ? nil : { [weak self] in
        guard let self else { return }
        let failure = NativePlayerError(category: "render", code: "render.audio_engine_failed",
          message: "The native audio output configuration changed; playback must be rebuilt.")
        guard self.lock.withLock({ () -> Bool in
          guard !self.disposed else { return false }
          self.clockControlVersion &+= 1; self.outputInvalidationFailure = failure; return true
        }) else { return }
        self.onClockControlBegin?()
        self.onOutputFailure?(failure)
      })
    }
  }
  private var completionContext: YlAudioCompletionContext?
  private var configuredStream: YlAudioStreamConfiguration?
  private var terminal: YlAudioTerminalState?
  private var terminalPrerollConsumed = false
  private let terminalQueue = DispatchQueue(label: "yl.audio.terminal-completions")
  private var tailTimer: DispatchSourceTimer?
  private var tailTimerIdentity: UInt64 = 0
  private var lastTailObservationUs: UInt64?
  private var maximumTailObservationGapUs: UInt64 = 0
  var tailObservationGapUs: UInt64 { lock.withLock { maximumTailObservationGapUs } }

  // Operations owns the timer. Cancellation plus the identity check fences an
  // already queued observation when pause/reset creates a new observation window.
  private func updateTailTimer() {
    guard let terminal, !terminal.isLegacy, !terminal.inputFinished,
          lock.withLock({ !disposed && playbackRequested }) else { cancelTailTimer(); return }
    guard tailTimer == nil else { return }
    let timer = DispatchSource.makeTimerSource(queue: terminalQueue)
    tailTimer = timer
    timer.schedule(deadline: .now() + .milliseconds(10), repeating: .milliseconds(10), leeway: .milliseconds(1))
    tailTimerIdentity &+= 1
    let identity = tailTimerIdentity
    timer.setEventHandler { [weak self] in
      guard let self else { return }
      self.operations.lock(); defer { self.operations.unlock() }
      guard self.tailTimer != nil, self.tailTimerIdentity == identity else { return }
      let now = DispatchTime.now().uptimeNanoseconds / 1000
      if let last = self.lastTailObservationUs {
        self.lock.withLock { self.maximumTailObservationGapUs = max(self.maximumTailObservationGapUs, now - last) }
      }
      self.lastTailObservationUs = now
      self.observeTailWait(playing: true, nowUs: now)
    }
    timer.resume()
  }

  private func cancelTailTimer() {
    tailTimer?.setEventHandler {}
    tailTimer?.cancel()
    tailTimer = nil
    lastTailObservationUs = nil
  }

  private func installOutputInvalidation() {
    let epoch = lock.withLock { completionGeneration }
    output.setInvalidationHandler { [weak self] in
      self?.terminalQueue.async { [weak self] in
        guard let self else { return }
        self.operations.lock(); defer { self.operations.unlock() }
        guard self.lock.withLock({ !self.disposed && self.completionGeneration == epoch }) else { return }
        // The graph is no longer usable: fence and stop before retiring owners.
        // Never submit the held tail to an invalidated graph as a fallback.
        let failure = NativePlayerError(category: "render", code: "render.audio_engine_failed",
          message: "The native audio output configuration changed; playback must be rebuilt.")
        self.lock.withLock { self.outputInvalidationFailure = failure }
        self.dispose()
        self.onOutputFailure?(failure)
      }
    }
  }

  // Snapshot fields below use the state lock; terminal itself uses operations.
  private var submissionAnchorEnabled = false
  private var terminalPending = false
  private var firstSubmissionSent = false
  private var firstSubmissionHandler: ((UInt64, Int64) -> Void)?

  var usesSubmissionAnchor: Bool { lock.withLock { submissionAnchorEnabled } }
  var onFirstPCMSubmitted: ((UInt64, Int64) -> Void)? {
    get { lock.withLock { firstSubmissionHandler } }
    set { lock.withLock { firstSubmissionHandler = newValue } }
  }

  func setCompletionContext(_ context: YlAudioCompletionContext?) {
    operations.lock(); defer { operations.unlock() }
    completionContext = context // Takes effect only at configure/reset.
  }

  func observeTailWait(playing: Bool, nowUs: UInt64) {
    operations.lock(); defer { operations.unlock() }
    guard let terminal else { return }
    // Explicit observations also support deterministic tests.
    let submissions = terminal.observe(playing: playing, nowUs: nowUs)
    try? submitTerminal(submissions) // startOutput already reports native failures.
  }

  func abandonTerminalCandidate() {
    operations.lock(); defer { operations.unlock() }
    guard let terminal else { return }
    try? submitTerminal(terminal.abandon())
  }

  var onOutputFailure: ((NativePlayerError) -> Void)?
  private static let targetScheduledWallClockDurationUs: Int64 = 1_000_000
  private let lock = NSLock()
  // Converter and output controls share an order across demux and UI threads.
  private let operations = NSRecursiveLock()
  private let maxScheduledDurationUs: Int64
  private let maxScheduledBytes: Int
  private let converter: YlAudioPacketConverting
  private let output: YlAudioOutputDriving
  private let completions = YlAudioCompletionGroup()
  private let bufferScope: YlManagedBufferScope?
  private let boundedPlan: YlBoundedBufferPlan?
  private var configuredGeneration: UInt64?
  private var configuredCodec: YlAudioCodec?
  private var completionGeneration: UInt64 = 0
  private var clockControlVersion: UInt64 = 0
  private var sampledSubmissionTime: (raw: YlRenderedAudioTime, hostUs: Int64, endHostUs: Double,
                                     epoch: UInt64, version: UInt64)?
  private var scheduledBufferCount = 0
  private var disposed = false
  private var outputInvalidationFailure: NativePlayerError?
  private var scheduledDuration = Int64(0)
  private var scheduledByteCount = 0
  private var underruns = 0
  private var playbackRate: Float = 1
  private var playbackRequested = false
  private var waitingForAudio = false
  // Completion callbacks can arrive in bursts. Follow the player sample clock
  // between callbacks, capped by scheduled PCM so starvation cannot advance video.
  private var playedPositionUs: Int64?
  private var renderAnchor: (nodeUs: Double, mediaUs: Int64)?
  private var scheduledEndUs: Int64?
  private var lastNodeUs: Double = 0
  private var inputFinished = false
  private var silenceHostTimeUs: Int64?

  init(
    maxScheduledDurationUs: Int64 = 500_000,
    maxScheduledBytes: Int = 2 * 1024 * 1024,
    bufferScope: YlManagedBufferScope? = nil,
    boundedPlan: YlBoundedBufferPlan? = nil,
    converter: YlAudioPacketConverting = YlAppleCompressedAudioConverter(),
    output: YlAudioOutputDriving = YlSystemAudioOutput()
  ) {
    precondition(maxScheduledDurationUs >= 0)
    precondition(maxScheduledBytes >= 0)
    self.bufferScope = bufferScope
    self.boundedPlan = boundedPlan
    (converter as? YlAppleCompressedAudioConverter)?.bufferScope = bufferScope
    self.maxScheduledDurationUs = maxScheduledDurationUs
    self.maxScheduledBytes = maxScheduledBytes
    self.converter = converter
    self.output = output
  }

  convenience init(
    bufferBudget: YlFallbackBufferBudget,
    converter: YlAudioPacketConverting = YlAppleCompressedAudioConverter(),
    output: YlAudioOutputDriving = YlSystemAudioOutput()
  ) {
    self.init(
      maxScheduledDurationUs: YlAppleCompatibility.current.audioDurationUs,
      maxScheduledBytes: bufferBudget.scheduledAudioBytes,
      bufferScope: bufferBudget.bufferScope, boundedPlan: bufferBudget.boundedPlan,
      converter: converter,
      output: output
    )
  }

  var scheduledDurationUs: Int64 {
    lock.withLock { scheduledDuration }
  }

  // Output completion is independent of duration statistics and render progress.
  // Flush/dispose invalidate this generation before clearing its pending count.
  var hasPendingPlayback: Bool {
    lock.withLock { pendingPlaybackLocked }
  }

  private var pendingPlaybackLocked: Bool {
    submissionAnchorEnabled ? terminalPending : scheduledBufferCount > 0
  }

  var scheduledBytes: Int {
    lock.withLock { scheduledByteCount }
  }

  var underrunCount: Int {
    lock.withLock { underruns }
  }

  private var renderedOutputTime: YlRenderedAudioTime? {
    if onClockControlBegin != nil { return output.presentationAudioTime }
    #if os(macOS)
    // TimePitch can pre-render beyond the 100 ms extrapolation limit even
    // on the legacy path. Prefer the HAL timestamp in the player timeline.
    if let presentation = output.presentationAudioTime { return presentation }
    #endif
    return output.renderedAudioTime
  }

  var playbackClockDiagnostics: String {
    (output as? YlSystemAudioOutput)?.clockDiagnostics ?? "nativeOutputClock=unavailable"
  }

  private var submissionNodeTime: YlRenderedAudioTime? {
    let now = ProcessInfo.processInfo.systemUptime * 1_000_000
    if onClockControlBegin != nil, let raw = lock.withLock({ () -> YlRenderedAudioTime? in
      guard let sample = sampledSubmissionTime, playbackRequested, scheduledBufferCount > 0,
            sample.epoch == completionGeneration, sample.version == clockControlVersion,
            abs(now - Double(sample.hostUs)) <= 100_000, now < sample.endHostUs else { return nil }
      return sample.raw
    }) {
      // The sampler proves this interval is still queued. Appending preserves
      // its anchor, so a competing native read cannot add useful information.
      return raw
    }
    // Initial submission, drainage and controls still need the actual node
    // position to establish a new anchor; never extrapolate a new anchor.
    return renderedOutputTime
  }

  /// Observes this renderer's consumed/rendered audio timeline for one generation.
  /// A reset or disposal invalidates older observations. This is an output-node
  /// measurement, not a measurement of physical speaker or display latency.
  func clockObservation(expectedGeneration: UInt64) -> YlAudioClockObservation {
    lock.lock()
    guard !disposed, configuredGeneration == expectedGeneration, outputInvalidationFailure == nil else {
      lock.unlock(); return .invalid
    }
    guard let position = playedPositionUs else { lock.unlock(); return .waiting }
    guard playbackRequested else { lock.unlock(); return .paused(positionUs: position) }
    if inputFinished && !pendingPlaybackLocked {
      lock.unlock()
      return .ended(positionUs: position, hostTimeUs: Int64(ProcessInfo.processInfo.systemUptime * 1_000_000))
    }
    if !pendingPlaybackLocked, let host = silenceHostTimeUs {
      let sample = YlAudioClockSample(generation: expectedGeneration, positionUs: position,
        hostTimeUs: host, lowerBoundUs: position, upperBoundUs: position, rate: Double(playbackRate))
      lock.unlock(); return .silence(sample)
    }
    let epoch = completionGeneration, version = clockControlVersion
    let anchor = renderAnchor, end = scheduledEndUs, rate = playbackRate
    lock.unlock()
    let raw = renderedOutputTime // Never under renderer/session/snapshot lock.
    return lock.withLock {
      guard !disposed, configuredGeneration == expectedGeneration, completionGeneration == epoch,
            clockControlVersion == version,
            renderAnchor?.nodeUs == anchor?.nodeUs, renderAnchor?.mediaUs == anchor?.mediaUs,
            let end, let currentEnd = scheduledEndUs, currentEnd >= end,
            playbackRate == rate else { return .invalid }
      guard let raw else { return .waiting }
      guard raw.sampleRate.isFinite, raw.sampleRate > 0, let host = raw.hostTimeUs, host >= 0,
            let node = Self.nodeMicroseconds(raw), let anchor,
            node >= anchor.nodeUs, end >= anchor.mediaUs else { return .invalid }
      let mapped = Double(anchor.mediaUs) + (node - anchor.nodeUs)
      guard mapped.isFinite, mapped >= 0, mapped < Double(Int64.max) else { return .invalid }
      let media = min(end, Int64(mapped.rounded(.towardZero)))
      if onClockControlBegin != nil, media < end {
        sampledSubmissionTime = (raw, host,
          Double(host) + (Double(end) - Double(media)) / Double(rate), epoch, version)
      } else {
        sampledSubmissionTime = nil
      }
      // Completion position describes a different instant from this native pair.
      // A later callback can legitimately be ahead; neither reject this pair nor
      // combine its host time with the callback's position. The checks above
      // still discard observations if mapping state changed during the read.
      // Normal completion/append can advance position or extend coverage without
      // changing that mapping. Keep the captured end; never mix in a later bound.
      return .running(.init(generation: expectedGeneration, positionUs: media, hostTimeUs: host,
        lowerBoundUs: anchor.mediaUs, upperBoundUs: end, rate: Double(rate),
        renderedPastEndUs: max(0, mapped - Double(end))))
    }
  }

  var renderedAudioTime: YlRenderedAudioTime? {
    renderedAudioTime(atHostTimeUs: Int64(ProcessInfo.processInfo.systemUptime * 1_000_000))
  }

  func renderedAudioTime(atHostTimeUs now: Int64) -> YlRenderedAudioTime? {
    let (generation, control) = lock.withLock { (completionGeneration, clockControlVersion) }
    // Do not hold the state lock while consulting the native audio graph.
    let nodeTime = renderedOutputTime
    return lock.withLock {
      guard !disposed, playedPositionUs != nil,
            !(inputFinished && !pendingPlaybackLocked) else { return nil }
      if completionGeneration == generation, clockControlVersion == control {
        updatePlayedPosition(nodeTime, atHostTimeUs: now)
      }
      return YlRenderedAudioTime(sampleTime: playedPositionUs!, sampleRate: 1_000_000)
    }
  }

  private static func nodeMicroseconds(_ time: YlRenderedAudioTime?) -> Double? {
    guard let time, time.sampleRate.isFinite, time.sampleRate > 0 else { return nil }
    let value = Double(time.sampleTime) * 1_000_000 / time.sampleRate
    return value.isFinite ? value : nil
  }

  // Caller holds lock. Player sample time already accounts for speed and pause.
  private func updatePlayedPosition(_ nodeTime: YlRenderedAudioTime?, atHostTimeUs now: Int64? = nil) {
    let nodeUs = Self.nodeMicroseconds(nodeTime)
    if let nodeUs { lastNodeUs = nodeUs }
    guard playbackRequested, pendingPlaybackLocked,
          let nodeUs, let renderAnchor, let scheduledEndUs else { return }
    var elapsed = nodeUs - renderAnchor.nodeUs
    if (submissionAnchorEnabled || YlApplePlatform.current == .macos),
       onClockControlBegin == nil, let host = nodeTime?.hostTimeUs {
      // The node timestamp belongs to a render quantum, which can lead or lag
      // the display tick. Keep the raw node for refill/exhaustion decisions,
      // but advance the media position at the observer's instant. Submissions
      // and pause share this mapping so they cannot publish a render-ahead floor.
      let observed = now ?? Int64(ProcessInfo.processInfo.systemUptime * 1_000_000)
      let age = Double(observed) - Double(host)
      if abs(age) <= 100_000 { elapsed += age * Double(playbackRate) }
    }
    elapsed = max(0, elapsed)
    let remaining = max(0, scheduledEndUs - renderAnchor.mediaUs)
    let advance = elapsed >= Double(remaining) ? remaining : Int64(elapsed.rounded(.towardZero))
    let position = renderAnchor.mediaUs + advance
    playedPositionUs = max(playedPositionUs ?? 0, position)
  }

  func finishInput() {
    operations.lock(); defer { operations.unlock() }
    lock.withLock { inputFinished = true }
    if let terminal { try? submitTerminal(terminal.finishInput()) }
  }

  // An audio gap or video-only tail must not block demux behind a full video
  // queue. Fill only time covered by decoded video, never unbounded device time.
  func advanceSilence(through videoPTS: Int64?, atHostTimeUs now: Int64, expectedGeneration: UInt64? = nil) {
    lock.withLock {
      // An old sampler can meet a newly installed renderer. Reject it before
      // changing either the position or the silence host anchor.
      guard expectedGeneration == nil || configuredGeneration == expectedGeneration else { return }
      defer { silenceHostTimeUs = playbackRequested ? now : nil }
      guard !disposed, playbackRequested, !pendingPlaybackLocked,
            let previousHost = silenceHostTimeUs, let videoPTS,
            let position = playedPositionUs, videoPTS > position else { return }
      let elapsed = max(0, now - previousHost)
      let advance = min(Double(videoPTS - position), Double(elapsed) * Double(playbackRate))
      playedPositionUs = position + Int64(advance.rounded(.towardZero))
    }
  }


  func configure(stream: YlAudioStreamConfiguration) throws {
    onClockControlBegin?()
    operations.lock()
    defer { operations.unlock() }
    guard lock.withLock({ !disposed }) else {
      throw NativePlayerError(
        category: "internal",
        code: "internal.fallback_invariant",
        message: "A disposed audio renderer cannot be configured."
      )
    }
    output.setInvalidationHandler(nil)
    do {
      try converter.configure(stream: stream)
      // Live and legacy macOS sessions also use the output-node clock. With
      // a 48 kHz stream and a 44.1 kHz output, fractional mixer blocks drift
      // against host time. Leave rate conversion to the output unit.
      let alignOutput = onClockControlBegin != nil || YlApplePlatform.current == .macos
      if let format = converter.pcmFormat {
        try output.configure(format: format, aligningClockDomains: alignOutput)
      } else {
        try output.configure(
          sampleRate: stream.sampleRate,
          channelCount: stream.codec == .dts ? 2 : stream.channelCount,
          aligningClockDomains: alignOutput
        )
      }
    } catch {
      throw NativePlayerError(
        category: "decoderUnsupported",
        code: Self.unsupportedCode(stream.codec),
        message: "The \(Self.codecName(stream.codec)) audio configuration is unsupported.",
        diagnostic: YlAppleSafeDiagnostics.diagnostic(error)
      )
    }
    flush()
    lock.lock()
    configuredGeneration = stream.generation
    configuredCodec = stream.codec
    lock.unlock()
    configuredStream = stream
    resetTerminalEligibility()
  }

  func enqueue(packet: YlCompressedAudioPacket) throws -> YlAudioEnqueueResult {
    operations.lock()
    defer { operations.unlock() }
    if terminal?.inputFinished == true { return .staleGeneration }
    let estimate = converter.estimateOutput(for: packet)
    lock.lock()
    guard !disposed, configuredGeneration == packet.generation else {
      lock.unlock()
      return .staleGeneration
    }
    let estimatedCapacity = capacityResult(
      durationUs: estimate.durationUs,
      byteCount: estimate.byteCount
    )
    let exceedsTotalDuration = estimate.durationUs > effectiveDurationLimit
    lock.unlock()
    // Queue drainage cannot make an individual packet fit a smaller total
    // window. Fail before conversion instead of retrying forever on an empty queue.
    let byteLimit = min(maxScheduledBytes, boundedPlan?.maxBytes ?? maxScheduledBytes)
    if exceedsTotalDuration || estimate.byteCount > byteLimit {
      throw YlManagedBufferLedger.unsupported()
    }
    guard estimatedCapacity == .scheduled else {
      if terminal?.onlyHeldTail == true { abandonTerminalCandidate() }
      return estimatedCapacity
    }
    if let terminal, terminal.count >= 24 { return .wouldExceedDuration }

    // System converter accounts exact allocations itself. Test/custom converters
    // use their declared conservative estimate before entering conversion.
    let reservation = converter.reservesOutputBuffers ? nil
      : bufferScope?.reserve(category: .scheduledAudio, bytes: max(0, estimate.byteCount))
    if !converter.reservesOutputBuffers, bufferScope != nil, reservation == nil {
      if terminal?.onlyHeldTail == true { abandonTerminalCandidate() }
      return .wouldExceedBytes
    }
    var buffer: YlScheduledAudioBuffer
    do {
      guard let converted = try converter.convert(packet: packet) else {
        return .buffered
      }
      buffer = converted
      if buffer.reservation == nil { buffer.reservation = reservation }
    } catch let error as NativePlayerError where ["policy.unsupported", "decoder.audio_opus_unsupported", "decoder.audio_opus_failed", "decoder.audio_vorbis_unsupported", "decoder.audio_vorbis_failed"].contains(error.code) {
      throw error
    } catch {
      let codecName = lock.withLock {
        Self.codecName(configuredCodec ?? .unsupported)
      }
      throw NativePlayerError(
        category: "decoderFailure",
        code: "decoder.audio_failed",
        message: "\(codecName) audio conversion failed.",
        diagnostic: YlAppleSafeDiagnostics.diagnostic(error)
      )
    }

    // Decode the initial AAC preroll, but do not present samples before media
    // zero. Limit this to one valid candidate PCM block before any accepted
    // output; later/malformed negative timestamps retain compatibility fallback.
    if let terminal, !terminal.isLegacy, !terminalPrerollConsumed, terminal.count == 0,
       !lock.withLock({ firstSubmissionSent }), buffer.ptsUs < 0,
       Self.isTerminalPCMFormat(buffer), let pcm = buffer.payload as? AVAudioPCMBuffer,
       buffer.ptsUs >= -(Int64(pcm.frameLength) * 1_000_000 + 47999) / 48000,
       let channels = pcm.floatChannelData {
      terminalPrerollConsumed = true
      let skipped = Int((-buffer.ptsUs * 48000 + 999999) / 1_000_000)
      let retained = Int(pcm.frameLength) - skipped
      if retained <= 0 {
        buffer.reservation?.release()
        packet.reservation?.endQueuedTiming()
        return .buffered
      }
      for channel in 0..<2 {
        memmove(channels[channel], channels[channel].advanced(by: skipped), retained * MemoryLayout<Float>.size)
      }
      pcm.frameLength = AVAudioFrameCount(retained)
      buffer = .init(reservation: buffer.reservation, payload: pcm,
        ptsUs: buffer.ptsUs + Int64(skipped) * 1_000_000 / 48000,
        durationUs: Int64(retained) * 1_000_000 / 48000,
        byteCount: buffer.byteCount, generation: buffer.generation)
      // Capacity and reservation bytes still cover the original allocation.
    }

    guard buffer.reservation?.mediaEpoch != nil || (buffer.reservation?.carryTiming(ptsUs: buffer.ptsUs, durationUs: buffer.durationUs, from: packet.reservation) ?? true) else {
      throw YlManagedBufferLedger.unsupported()
    }
    if !converter.reservesOutputBuffers { packet.reservation?.endQueuedTiming() }
    if let terminal {
      let bytes = max(buffer.byteCount, buffer.reservation?.bytes ?? 0)
      let capacity = lock.withLock { capacityResult(durationUs: buffer.durationUs, byteCount: bytes) }
      // Conversion has consumed input. An underestimated output cannot be silently
      // dropped and retried as if the compressed packet were still unconsumed.
      guard capacity == .scheduled else { throw YlManagedBufferLedger.unsupported() }
      if !Self.isTerminalPCM(buffer) { try submitTerminal(terminal.abandon()) }
      guard self.terminal === terminal else { return .staleGeneration }
      let submissions = terminal.accept(buffer)
      publishTerminalSnapshot()
      try submitTerminal(submissions)
      return submissions.isEmpty ? .buffered : .scheduled
    }
    let nodeTime = submissionNodeTime
    lock.lock()
    guard !disposed, configuredGeneration == packet.generation else {
      lock.unlock()
      return .staleGeneration
    }
    let exactCapacity = capacityResult(
      durationUs: buffer.durationUs,
      byteCount: buffer.byteCount
    )
    guard exactCapacity == .scheduled else {
      lock.unlock()
      // Conversion has consumed compressed input and advanced codec state.
      // Backpressure would make the pipeline retry that same packet after
      // dropping this PCM. Fail explicitly, as the terminal path does above.
      throw YlManagedBufferLedger.unsupported()
    }
    let token = completionGeneration
    let shouldRestartOutput = YlAppleCompatibility.current.batchesAudioInput && playbackRequested && scheduledBufferCount == 0
    let startUs = max(0, buffer.ptsUs)
    let end = startUs.addingReportingOverflow(max(0, buffer.durationUs))
    updatePlayedPosition(nodeTime)
    var needsAnchor = scheduledBufferCount == 0
    if let renderAnchor, let scheduledEndUs {
      // Callback delivery can lag behind actual exhaustion of scheduled PCM,
      // including when refill happens while the player is paused.
      needsAnchor = needsAnchor || lastNodeUs - renderAnchor.nodeUs >= Double(scheduledEndUs - renderAnchor.mediaUs)
    }
    if needsAnchor {
      sampledSubmissionTime = nil
      // Exclude silent node time on refill. Pause preserves the last node time;
      // only stop/reset makes a missing render timestamp mean sample zero.
      renderAnchor = (lastNodeUs, startUs)
      scheduledEndUs = startUs
    }
    scheduledEndUs = max(scheduledEndUs ?? startUs, end.overflow ? Int64.max : end.partialValue)
    scheduledDuration += max(0, buffer.durationUs)
    scheduledByteCount += max(0, buffer.byteCount)
    scheduledBufferCount += 1
    if playedPositionUs == nil { playedPositionUs = max(0, buffer.ptsUs) }
    if shouldRestartOutput { waitingForAudio = false }
    lock.unlock()

    // Only the resource phase captures PCM. Playback keeps scalar metadata and
    // the conservative reservation so early resource release cannot free the
    // global timing/byte budget while audio may still be downstream.
    let ptsUs = buffer.ptsUs
    let durationUs = buffer.durationUs
    let playbackReservation = buffer.reservation
    let callbacks = completions.makeCallbacks(releaseResources: { [weak self] in
      self?.retireResources(byteCount: buffer.byteCount, completionGeneration: token)
      withExtendedLifetime(buffer) {}
    }, completePlayback: { [weak self] in
      playbackReservation?.endQueuedTiming()
      self?.completePlayback(ptsUs: ptsUs, durationUs: durationUs, completionGeneration: token)
    })
    output.schedule(buffer, callbacks: callbacks)
    if shouldRestartOutput, lock.withLock({
      !disposed && playbackRequested && completionGeneration == token
    }) {
      try startOutput()
    }
    return .scheduled
  }

  func play() throws {
    onClockControlBegin?()
    operations.lock()
    defer { operations.unlock() }
    if let failure = lock.withLock({ outputInvalidationFailure }) {
      onOutputFailure?(failure)
      throw failure
    }
    lock.lock()
    guard !disposed else {
      lock.unlock()
      return
    }
    clockControlVersion &+= 1
    playbackRequested = true
    let hasSubmittedAudio = submissionAnchorEnabled
      ? playedPositionUs != nil && terminalPending : scheduledBufferCount > 0
    if !hasSubmittedAudio, !waitingForAudio || !YlAppleCompatibility.current.batchesAudioInput {
      underruns += 1
      waitingForAudio = true
    }
    lock.unlock()
    try startOutput()
    updateTailTimer()
  }

  private func startOutput() throws {
    do {
      try output.play()
    } catch {
      let failure = NativePlayerError(
        category: "render",
        code: "render.audio_engine_failed",
        message: "The native audio engine could not start.",
        diagnostic: YlAppleSafeDiagnostics.diagnostic(error)
      )
      onOutputFailure?(failure)
      throw failure
    }
  }

  func pause() {
    onClockControlBegin?()
    operations.lock()
    defer { operations.unlock() }
    // playerTime(forNodeTime:) becomes nil after the player is paused.
    let nodeTime = renderedOutputTime
    lock.withLock {
      updatePlayedPosition(nodeTime)
      clockControlVersion &+= 1
      playbackRequested = false
      waitingForAudio = false
      silenceHostTimeUs = nil
    }
    terminal?.pause()
    cancelTailTimer()
    output.pause()
  }

  func seek(to positionUs: Int64) {
    operations.lock()
    defer { operations.unlock() }
    _ = positionUs
    flush()
  }

  func setVolume(_ volume: Float) {
    operations.lock()
    defer { operations.unlock() }
    output.volume = min(max(volume, 0), 1)
  }

  func setRate(_ rate: Float) {
    onClockControlBegin?()
    operations.lock()
    defer { operations.unlock() }
    let clampedRate = min(max(rate, 0.25), 4)
    if clampedRate != 1 { abandonTerminalCandidate() }
    lock.withLock { clockControlVersion &+= 1; playbackRate = clampedRate }
    if let context = completionContext {
      completionContext = .init(enabled: context.enabled, platform: context.platform,
        eligibleFiniteSource: context.eligibleFiniteSource, hasBoundedPlan: context.hasBoundedPlan,
        codec: context.codec, sampleRate: context.sampleRate, channels: context.channels, rate: clampedRate)
    }
    output.rate = clampedRate
  }

  func flush() {
    onClockControlBegin?()
    operations.lock()
    defer { operations.unlock() }
    cancelTailTimer()
    output.setInvalidationHandler(nil)
    lock.lock()
    guard !disposed else {
      lock.unlock()
      return
    }
    let oldTerminal = terminal
    completionGeneration &+= 1
    terminalPending = false
    submissionAnchorEnabled = false
    firstSubmissionSent = false
    scheduledDuration = 0
    scheduledByteCount = 0
    scheduledBufferCount = 0
    playedPositionUs = nil
    renderAnchor = nil
    scheduledEndUs = nil
    lastNodeUs = 0
    silenceHostTimeUs = nil
    inputFinished = false
    waitingForAudio = playbackRequested
    lock.unlock()
    if oldTerminal != nil {
      output.reset()
      oldTerminal?.retireAfterStop()
      converter.reset()
    } else {
      converter.reset()
      output.reset()
    }
    terminal = nil
    resetTerminalEligibility()
  }

  func reset(generation: UInt64) {
    onClockControlBegin?()
    operations.lock()
    defer { operations.unlock() }
    flush()
    lock.withLock {
      if !disposed { configuredGeneration = generation }
    }
  }

  func dispose() {
    onClockControlBegin?()
    operations.lock()
    defer { operations.unlock() }
    cancelTailTimer()
    output.setInvalidationHandler(nil)
    lock.lock()
    guard !disposed else {
      lock.unlock()
      return
    }
    let oldTerminal = terminal
    disposed = true
    terminalPending = false
    submissionAnchorEnabled = false
    configuredGeneration = nil
    configuredCodec = nil
    completionGeneration &+= 1
    scheduledDuration = 0
    scheduledByteCount = 0
    scheduledBufferCount = 0
    playedPositionUs = nil
    renderAnchor = nil
    scheduledEndUs = nil
    lastNodeUs = 0
    silenceHostTimeUs = nil
    inputFinished = false
    playbackRequested = false
    waitingForAudio = false
    lock.unlock()
    output.dispose()
    // Retire buffered compressed input even while the disposed renderer is held.
    converter.reset()
    oldTerminal?.retireAfterStop()
    terminal = nil
  }

  // Operations lock held; never inspect terminal state under only the state lock.
  private func resetTerminalEligibility() {
    terminalPrerollConsumed = false
    let enabled = lock.withLock { !disposed && playbackRate == 1 }
    guard enabled, boundedPlan == nil, bufferScope?.hasBoundedTimeline != true,
          output.supportsTerminalCompletion,
          let context = completionContext, let stream = configuredStream,
          YlAudioCompletionPolicy.select(context) == .terminalCandidate,
          [YlAudioCodec.aac, .opus].contains(stream.codec), stream.sampleRate == 48000, stream.channelCount == 2 else {
      terminal = nil
      cancelTailTimer()
      #if os(macOS)
      // Ordinary playback has no isolated clock observer to report graph loss.
      if configuredStream != nil && onClockControlBegin == nil {
        installOutputInvalidation()
      } else {
        output.setInvalidationHandler(nil)
      }
      #else
      output.setInvalidationHandler(nil)
      #endif
      lock.withLock { submissionAnchorEnabled = false; terminalPending = false }
      return
    }
    terminal = YlAudioTerminalState(epoch: lock.withLock { completionGeneration })
    lock.withLock { submissionAnchorEnabled = true; terminalPending = false; maximumTailObservationGapUs = 0 }
    installOutputInvalidation()
    updateTailTimer()
  }

  private static func isTerminalPCM(_ buffer: YlScheduledAudioBuffer) -> Bool {
    buffer.ptsUs >= 0 && isTerminalPCMFormat(buffer)
  }

  private static func isTerminalPCMFormat(_ buffer: YlScheduledAudioBuffer) -> Bool {
    guard let pcm = buffer.payload as? AVAudioPCMBuffer,
          pcm.format.commonFormat == .pcmFormatFloat32, !pcm.format.isInterleaved,
          pcm.format.sampleRate == 48000, pcm.format.channelCount == 2,
          pcm.frameLength > 0, pcm.frameLength <= 1024,
          buffer.durationUs > 0,
          !buffer.ptsUs.addingReportingOverflow(buffer.durationUs).overflow else { return false }
    return true
  }

  private func publishTerminalSnapshot() {
    guard let terminal else { return }
    lock.withLock {
      scheduledByteCount = terminal.bytes
      scheduledDuration = terminal.durationUs
      scheduledBufferCount = terminal.count
      terminalPending = terminal.pendingPlayback
    }
  }

  private func submitTerminal(_ submissions: [YlAudioTerminalState.Resource]) throws {
    defer { updateTailTimer() }
    for resource in submissions {
      guard let buffer = resource.buffer, let mode = resource.mode,
            lock.withLock({ !disposed && completionGeneration == resource.epoch &&
              configuredGeneration == buffer.generation }) else { continue }
      let nodeTime = submissionNodeTime
      let snapshot = lock.withLock { () -> (UInt64, UInt64?, Bool, Bool) in
        updatePlayedPosition(nodeTime)
        let start = max(0, resource.ptsUs)
        let end = start.addingReportingOverflow(resource.durationUs)
        var exhausted = renderAnchor == nil
        if let anchor = renderAnchor, let end = scheduledEndUs {
          exhausted = lastNodeUs - anchor.nodeUs >= Double(end - anchor.mediaUs)
        }
        if exhausted {
          sampledSubmissionTime = nil
          renderAnchor = (lastNodeUs, start); scheduledEndUs = start
        }
        scheduledEndUs = max(scheduledEndUs ?? start, end.overflow ? Int64.max : end.partialValue)
        if playedPositionUs == nil { playedPositionUs = start }
        let first = !firstSubmissionSent
        firstSubmissionSent = true
        if playbackRequested { waitingForAudio = false }
        return (completionGeneration, configuredGeneration, first, playbackRequested && exhausted)
      }
      let epoch = snapshot.0
      let ticket = resource.ordinal
      let queue = terminalQueue
      let notify: (YlAudioOutputCompletionMode) -> Void = { [weak self] event in
        queue.async { [weak self] in self?.receiveTerminal(ticket, event: event, epoch: epoch) }
      }
      output.schedule(buffer, mode: mode, callbacks: .init(
        resourcesReleased: { notify(.renderedResource) }, playedBack: { notify(.playedBack) }))
      guard lock.withLock({ !disposed && completionGeneration == epoch }) else { continue }
      if snapshot.2, let generation = snapshot.1 {
        let pts = resource.ptsUs
        queue.async { [weak self] in
          guard let self else { return }
          let handler = self.lock.withLock {
            !self.disposed && self.completionGeneration == epoch ? self.firstSubmissionHandler : nil
          }
          // Pipeline must recheck installation/generation on its own executor.
          handler?(generation, pts)
        }
      }
      if snapshot.3, lock.withLock({
        !disposed && playbackRequested && completionGeneration == epoch
      }) {
        try startOutput()
      }
    }
  }

  private func receiveTerminal(_ ticket: UInt64, event: YlAudioOutputCompletionMode, epoch: UInt64) {
    operations.lock(); defer { operations.unlock() }
    guard lock.withLock({ !disposed && completionGeneration == epoch }),
          let terminal, let resource = terminal.complete(ticket, mode: event) else { return }
    guard self.terminal === terminal,
          lock.withLock({ !disposed && completionGeneration == epoch }) else { return }
    publishTerminalSnapshot()
    lock.withLock {
      if event == .playedBack { updatePositionAfterPlayback(ptsUs: resource.ptsUs, durationUs: resource.durationUs) }
      if !terminalPending {
        silenceHostTimeUs = nil
        if playbackRequested, !waitingForAudio { underruns += 1; waitingForAudio = true }
      }
    }
  }

  // Caller holds lock; admission and impossible-packet rejection share one rule.
  private var effectiveDurationLimit: Int64 {
    boundedPlan?.maxDurationUs ?? Int64(
      (Double(maxScheduledDurationUs) * Double(YlAppleCompatibility.current.scalesAudioDuration ? playbackRate : 1)).rounded(.up)
    )
  }

  private func capacityResult(
    durationUs: Int64,
    byteCount: Int
  ) -> YlAudioEnqueueResult {
    let nextBytes = scheduledByteCount.addingReportingOverflow(max(0, byteCount))
    if nextBytes.overflow || nextBytes.partialValue > maxScheduledBytes {
      return .wouldExceedBytes
    }
    let nextDuration = scheduledDuration.addingReportingOverflow(max(0, durationUs))
    if nextDuration.overflow || nextDuration.partialValue > effectiveDurationLimit {
      return .wouldExceedDuration
    }
    return .scheduled
  }

  private static func codecName(_ codec: YlAudioCodec) -> String {
    codec.label
  }

  private static func unsupportedCode(_ codec: YlAudioCodec) -> String {
    switch codec {
    case .aac: return "decoder.audio_aac_unsupported"
    case .mp3: return "decoder.audio_mp3_unsupported"
    case .dts: return "decoder.audio_dts_unsupported"
    case .ac3: return "decoder.audio_ac3_unsupported"
    case .eac3: return "decoder.audio_eac3_unsupported"
    case .flac: return "decoder.audio_flac_unsupported"
    case .opus: return "decoder.audio_opus_unsupported"
    case .vorbis: return "decoder.audio_vorbis_unsupported"
    case .unsupported: return "decoder.audio_unsupported"
    }
  }

  private func retireResources(byteCount: Int, completionGeneration: UInt64) {
    lock.withLock {
      guard !disposed, self.completionGeneration == completionGeneration else { return }
      scheduledByteCount = max(0, scheduledByteCount - max(0, byteCount))
    }
  }

  private func completePlayback(
    ptsUs: Int64,
    durationUs: Int64,
    completionGeneration: UInt64
  ) {
    lock.lock()
    guard !disposed, self.completionGeneration == completionGeneration else {
      lock.unlock()
      return
    }
    updatePositionAfterPlayback(ptsUs: ptsUs, durationUs: durationUs)
    retirePlayback(durationUs: durationUs)
    lock.unlock()
  }

  // Caller holds the state lock and has validated the completion generation.
  private func updatePositionAfterPlayback(ptsUs: Int64, durationUs: Int64) {
    guard playbackRequested else { return }
    let end = max(0, ptsUs).addingReportingOverflow(max(0, durationUs))
    if !end.overflow { playedPositionUs = max(playedPositionUs ?? 0, end.partialValue) }
  }

  // Playback duration/count remain pending until output completion, even if PCM
  // resources were released earlier. This phase owns underrun/drain decisions.
  private func retirePlayback(durationUs: Int64) {
    scheduledDuration = max(0, scheduledDuration - max(0, durationUs))
    scheduledBufferCount = max(0, scheduledBufferCount - 1)
    if scheduledBufferCount == 0 { silenceHostTimeUs = nil }
    if YlAppleCompatibility.current.batchesAudioInput, scheduledBufferCount == 0, playbackRequested, !waitingForAudio {
      underruns += 1
      waitingForAudio = true
    }
  }

  deinit {
    dispose()
  }
}

final class YlAppleCompressedAudioConverter: YlAudioPacketConverting {
  var reservesOutputBuffers: Bool { true }
  private var dolbyConverter: YlDolbyAudioConverter?
  private var dtsConverter: YlDtsAudioConverter?
  private var opusConverter: YlOpusAudioConverter?
  private var vorbisConverter: YlVorbisAudioConverter?
  var bufferScope: YlManagedBufferScope?
  private var converter: AVAudioConverter?
  private var inputFormat: AVAudioFormat?
  private var outputFormat: AVAudioFormat?
  var pcmFormat: AVAudioFormat? { dolbyConverter?.pcmFormat ?? vorbisConverter?.pcmFormat ?? opusConverter?.pcmFormat ?? (dtsConverter == nil ? outputFormat : nil) }
  private var framesPerPacket: UInt32 = 0
  private var batchesInput = YlAppleCompatibility.current.batchesAudioInput
  private var variablePacketFrames = false
  private var trimsPresentationPCM = false
  private var flacConfiguration: YlFLACConfiguration?
  private var pendingPackets: [YlCompressedAudioPacket] = []
  private var pendingOutputPackets: [YlCompressedAudioPacket] = []

  func configure(stream: YlAudioStreamConfiguration) throws {
    dolbyConverter = nil
    dtsConverter = nil
    opusConverter = nil
    vorbisConverter = nil
    flacConfiguration = nil
    if stream.codec == .vorbis {
      let vorbis = YlVorbisAudioConverter()
      vorbis.bufferScope = bufferScope
      try vorbis.configure(stream: stream)
      vorbisConverter = vorbis
      return
    }
    if stream.codec == .opus {
      let opus = YlOpusAudioConverter()
      opus.bufferScope = bufferScope
      try opus.configure(stream: stream)
      opusConverter = opus
      return
    }
    if stream.codec == .dts {
      let dts = YlDtsAudioConverter()
      dts.bufferScope = bufferScope
      try dts.configure(stream: stream)
      dtsConverter = dts
      return
    }
    if stream.codec == .ac3 || stream.codec == .eac3 {
      let dolby = YlDolbyAudioConverter()
      dolby.bufferScope = bufferScope
      try dolby.configure(stream: stream)
      dolbyConverter = dolby
      return
    }
    let flac = stream.codec == .flac ? YlFLACConfiguration(stream: stream) : nil
    guard stream.codec == .aac || stream.codec == .mp3 || flac != nil,
          stream.sampleRate > 0,
          (1...8).contains(stream.channelCount),
          stream.codec != .aac || !stream.magicCookie.isEmpty else {
      throw YlAudioImplementationError.invalidConfiguration
    }
    let formatID: AudioFormatID
    switch stream.codec {
    case .aac: formatID = kAudioFormatMPEG4AAC
    case .mp3: formatID = kAudioFormatMPEGLayer3
    case .flac: formatID = kAudioFormatFLAC
    default: throw YlAudioImplementationError.invalidConfiguration
    }
    let formatFlags: AudioFormatFlags = flac?.formatFlags ?? (stream.codec == .aac && !YlAppleCompatibility.current.batchesAudioInput
      ? AudioFormatFlags(MPEG4ObjectID.AAC_LC.rawValue) : 0)
    // MPEG-2/2.5 Layer III uses 576 samples at these inspected sample rates;
    // MPEG-1 uses 1152. Keep one compressed frame mapped to one PCM interval.
    let mp3Frames: UInt32 = [8000.0, 11025, 12000, 16000, 22050, 24000].contains(stream.sampleRate) ? 576 : 1152
    let inputFramesPerPacket: UInt32 = flac?.maxBlockSize ?? (stream.codec == .aac ? 1024 : mp3Frames)
    let magicCookie = flac?.coreAudioCookie ?? (stream.codec == .aac && YlAppleCompatibility.current.batchesAudioInput
      ? Self.aacMagicCookie(audioSpecificConfig: stream.magicCookie)
      : stream.magicCookie)
    var description = AudioStreamBasicDescription(
      mSampleRate: stream.sampleRate,
      mFormatID: formatID,
      mFormatFlags: formatFlags,
      mBytesPerPacket: 0,
      mFramesPerPacket: inputFramesPerPacket,
      mBytesPerFrame: 0,
      mChannelsPerFrame: UInt32(stream.channelCount),
      mBitsPerChannel: 0,
      mReserved: 0
    )
    if stream.codec == .aac && YlAppleCompatibility.current.batchesAudioInput {
      var descriptionSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
      let formatResult = magicCookie.withUnsafeBytes { cookie in
        AudioFormatGetProperty(
          kAudioFormatProperty_FormatInfo,
          UInt32(clamping: cookie.count),
          cookie.baseAddress,
          &descriptionSize,
          &description
        )
      }
      guard formatResult == noErr else {
        throw YlAudioImplementationError.invalidConfiguration
      }
    }
    let layout: AVAudioChannelLayout?
    let output: AVAudioFormat?
    if stream.channelCount > 2 {
      // A channel count alone is insufficient for surround AVAudioFormats.
      // Read the encoded speaker order from ESDS, including any AAC PCE, and
      // preserve that layout through PCM conversion and the output graph.
      guard stream.codec == .aac else { throw YlAudioImplementationError.invalidConfiguration }
      let surround = try Self.aacChannelLayout(
        audioSpecificConfig: stream.magicCookie, channelCount: stream.channelCount)
      layout = surround
      output = AVAudioFormat(commonFormat: .pcmFormatFloat32,
        sampleRate: stream.sampleRate, interleaved: YlAudioFormatPolicy.usesInterleavedPCM,
        channelLayout: surround)
    } else {
      layout = nil
      output = AVAudioFormat(commonFormat: .pcmFormatFloat32,
        sampleRate: stream.sampleRate, channels: AVAudioChannelCount(stream.channelCount),
        interleaved: YlAudioFormatPolicy.usesInterleavedPCM)
    }
    guard let input = AVAudioFormat(streamDescription: &description, channelLayout: layout),
          let output,
          let converter = AVAudioConverter(from: input, to: output) else {
      throw YlAudioImplementationError.invalidConfiguration
    }
    if stream.codec == .aac || flac != nil {
      converter.magicCookie = magicCookie
    }
    // FLAC frames are self-contained; preserve one packet's timing per
    // output instead of applying the macOS AAC look-ahead batching policy.
    batchesInput = YlAppleCompatibility.current.batchesAudioInput && flac == nil
    variablePacketFrames = flac != nil
    trimsPresentationPCM = flac != nil
    if flac != nil { converter.primeMethod = .none }
    flacConfiguration = flac
    self.inputFormat = input
    self.outputFormat = output
    self.converter = converter
    framesPerPacket = inputFramesPerPacket
    pendingPackets.removeAll(keepingCapacity: true)
    pendingOutputPackets.removeAll(keepingCapacity: true)
  }

  func estimateOutput(for packet: YlCompressedAudioPacket) -> YlAudioBufferEstimate {
    if let dolbyConverter { return dolbyConverter.estimateOutput(for: packet) }
    if let vorbisConverter { return vorbisConverter.estimateOutput(for: packet) }
    if let opusConverter { return opusConverter.estimateOutput(for: packet) }
    if let dtsConverter { return dtsConverter.estimateOutput(for: packet) }
    guard let outputFormat else {
      return YlAudioBufferEstimate(durationUs: 0, byteCount: 0)
    }
    let flacFrames = flacConfiguration?.frameCount(packet: packet.data)
    // Container duration is timeline metadata, not a PCM allocation bound.
    // Fixed-packet codecs retain their configured output-frame contract; FLAC
    // supplies an exact, validated frame count from its own header.
    let outputFrames = flacConfiguration != nil ? (flacFrames ?? 0) : framesPerPacket
    let durationUs = Int64((Double(outputFrames) * 1_000_000 / outputFormat.sampleRate).rounded(.up))
    let frameCount = flacConfiguration != nil ? max(1, Int(flacFrames ?? 0)) : Int(fixedOutputFrameCapacity)
    return YlAudioBufferEstimate(
      durationUs: durationUs,
      byteCount: YlAudioFormatPolicy.byteCount(
        frameCount: frameCount,
        bytesPerFrame: Int(outputFormat.streamDescription.pointee.mBytesPerFrame),
        channelCount: Int(outputFormat.channelCount)
      )
    )
  }

  // Preserve the existing non-batched CoreAudio headroom without allowing a
  // container duration to enlarge it. Admission and allocation share this cap.
  private var fixedOutputFrameCapacity: AVAudioFrameCount {
    framesPerPacket * (batchesInput ? 1 : 2)
  }

  func convert(packet: YlCompressedAudioPacket) throws -> YlScheduledAudioBuffer? {
    if let dolbyConverter { return try dolbyConverter.convert(packet: packet) }
    if let vorbisConverter { return try vorbisConverter.convert(packet: packet) }
    if let opusConverter { return try opusConverter.convert(packet: packet) }
    if let dtsConverter { return try dtsConverter.convert(packet: packet) }
    guard let converter, let inputFormat, let outputFormat, !packet.data.isEmpty else {
      throw YlAudioImplementationError.notConfigured
    }
    let flacFrames = flacConfiguration?.frameCount(packet: packet.data)
    if flacConfiguration != nil, flacFrames == nil {
      throw YlAudioImplementationError.conversionFailed
    }
    pendingPackets.append(packet)
    let packetBatch = Array(pendingPackets.prefix(batchesInput ? 2 : 1))
    let copiedBytes = packetBatch.reduce(0) { $0 + $1.data.count }
    let copyReservation = try bufferScope?.require(category: .compressedPackets, bytes: copiedBytes)
    defer { withExtendedLifetime(copyReservation) {} }
    let compressedBuffers = packetBatch.map { queuedPacket in
      let packetSize = UInt32(clamping: queuedPacket.data.count)
      let compressed = AVAudioCompressedBuffer(
        format: inputFormat,
        packetCapacity: 1,
        maximumPacketSize: Int(packetSize)
      )
      queuedPacket.data.withUnsafeBytes { bytes in
        if let source = bytes.baseAddress {
          memcpy(compressed.data, source, queuedPacket.data.count)
        }
      }
      compressed.packetDescriptions?.pointee = AudioStreamPacketDescription(
        mStartOffset: 0,
        mVariableFramesInPacket: flacFrames ?? (batchesInput || variablePacketFrames ? 0 : framesPerPacket),
        mDataByteSize: packetSize
      )
      compressed.byteLength = packetSize
      compressed.packetCount = 1
      return compressed
    }

    let bytesPerFrame = max(1, Int(outputFormat.streamDescription.pointee.mBytesPerFrame))
    let frameCapacity = flacFrames ?? fixedOutputFrameCapacity
    let allocatedBytes = YlAudioFormatPolicy.byteCount(frameCount: Int(frameCapacity), bytesPerFrame: bytesPerFrame,
      channelCount: Int(outputFormat.channelCount))
    let pcmReservation = try bufferScope?.require(category: .scheduledAudio, bytes: allocatedBytes)
    guard let pcm = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: frameCapacity) else {
      throw YlAudioImplementationError.allocationFailed
    }
    var nextInputIndex = 0
    var conversionError: NSError?
    let status: AVAudioConverterOutputStatus = converter.convert(
      to: pcm,
      error: &conversionError
    ) { _, inputStatus in
      guard nextInputIndex < compressedBuffers.count else {
        inputStatus.pointee = .noDataNow
        return nil
      }
      let input = compressedBuffers[nextInputIndex]
      nextInputIndex += 1
      inputStatus.pointee = .haveData
      return input
    }
    // Input callbacks have returned: those compressed samples are consumed.
    // Retained bookkeeping Data remains byte-charged, but no longer represents
    // media queued for input. PCM gets its own interval below.
    for consumed in packetBatch.prefix(nextInputIndex) { consumed.reservation?.endQueuedTiming() }
    pendingOutputPackets.append(contentsOf: packetBatch.prefix(nextInputIndex))
    pendingPackets.removeFirst(nextInputIndex)
    if batchesInput, status == .inputRanDry, pcm.frameLength == 0 {
      return nil
    }
    guard status != AVAudioConverterOutputStatus.error, pcm.frameLength > 0 else {
      if let conversionError { throw conversionError }
      throw YlAudioImplementationError.conversionFailed
    }
    if let flacFrames, pcm.frameLength != flacFrames || nextInputIndex != 1 {
      throw YlAudioImplementationError.conversionFailed
    }
    guard !pendingOutputPackets.isEmpty else {
      throw YlAudioImplementationError.conversionFailed
    }
    let outputPacket = pendingOutputPackets.removeFirst()
    defer { outputPacket.reservation?.endQueuedTiming() }
    let ptsUs: Int64
    if trimsPresentationPCM, let target = outputPacket.presentationStartUs {
      guard let trimmed = try ylTrimPCMToPresentationStart(pcm, ptsUs: outputPacket.ptsUs,
        targetUs: max(0, target)) else { return nil }
      ptsUs = trimmed
    } else { ptsUs = outputPacket.ptsUs }
    let durationUs = Int64(
      (Double(pcm.frameLength) * 1_000_000 / pcm.format.sampleRate).rounded(.towardZero)
    )
    guard pcmReservation?.carryTiming(ptsUs: ptsUs, durationUs: durationUs, from: outputPacket.reservation) ?? true else {
      throw YlManagedBufferLedger.unsupported("PCM timing pts=\(outputPacket.ptsUs) duration=\(durationUs)")
    }
    outputPacket.reservation?.endQueuedTiming()
    return YlScheduledAudioBuffer(
      reservation: pcmReservation,
      payload: pcm,
      ptsUs: ptsUs,
      durationUs: durationUs,
      byteCount: YlAudioFormatPolicy.byteCount(
        frameCount: Int(pcm.frameLength),
        bytesPerFrame: bytesPerFrame,
        channelCount: Int(pcm.format.channelCount)
      ),
      generation: outputPacket.generation
    )
  }

  func reset() {
    dolbyConverter?.reset()
    dtsConverter?.reset()
    opusConverter?.reset()
    vorbisConverter?.reset()
    converter?.reset()
    pendingPackets.removeAll(keepingCapacity: true)
    pendingOutputPackets.removeAll(keepingCapacity: true)
  }

  static func dolbyChannelLayout(mask: UInt64, channelCount: Int) throws -> AVAudioChannelLayout {
    // FFmpeg's native mask identifies speakers, not just a channel count.
    // Keep that order in explicit CoreAudio descriptions so center/LFE and
    // side/back surrounds cannot be silently interchanged.
    let labels: [AudioChannelLabel] = [
      kAudioChannelLabel_Left, kAudioChannelLabel_Right, kAudioChannelLabel_Center,
      kAudioChannelLabel_LFEScreen, kAudioChannelLabel_RearSurroundLeft,
      kAudioChannelLabel_RearSurroundRight, kAudioChannelLabel_LeftCenter,
      kAudioChannelLabel_RightCenter, kAudioChannelLabel_CenterSurround,
      kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RightSurround,
    ]
    guard mask != 0, mask >> labels.count == 0, mask.nonzeroBitCount == channelCount else {
      throw YlAudioImplementationError.invalidConfiguration
    }
    let selected = labels.enumerated().compactMap { index, label in
      mask & (UInt64(1) << index) != 0 ? label : nil
    }
    let offset = MemoryLayout<AudioChannelLayout>.offset(of: \.mChannelDescriptions)!
    let size = offset + selected.count * MemoryLayout<AudioChannelDescription>.stride
    let storage = UnsafeMutableRawPointer.allocate(byteCount: size,
      alignment: MemoryLayout<AudioChannelLayout>.alignment)
    defer { storage.deallocate() }
    storage.initializeMemory(as: UInt8.self, repeating: 0, count: size)
    let layout = storage.assumingMemoryBound(to: AudioChannelLayout.self)
    layout.pointee.mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions
    layout.pointee.mNumberChannelDescriptions = UInt32(selected.count)
    let descriptions = storage.advanced(by: offset).assumingMemoryBound(to: AudioChannelDescription.self)
    for (index, label) in selected.enumerated() { descriptions[index].mChannelLabel = label }
    return AVAudioChannelLayout(layout: layout)
  }

  private static func aacChannelLayout(
    audioSpecificConfig: Data, channelCount: Int
  ) throws -> AVAudioChannelLayout {
    let cookie = aacMagicCookie(audioSpecificConfig: audioSpecificConfig)
    return try cookie.withUnsafeBytes { bytes in
      var size: UInt32 = 0
      guard AudioFormatGetPropertyInfo(kAudioFormatProperty_ChannelLayoutFromESDS,
        UInt32(bytes.count), bytes.baseAddress, &size) == noErr,
        size >= MemoryLayout<AudioChannelLayout>.size, size <= 4096 else {
        throw YlAudioImplementationError.invalidConfiguration
      }
      let storage = UnsafeMutableRawPointer.allocate(
        byteCount: Int(size), alignment: MemoryLayout<AudioChannelLayout>.alignment)
      defer { storage.deallocate() }
      guard AudioFormatGetProperty(kAudioFormatProperty_ChannelLayoutFromESDS,
        UInt32(bytes.count), bytes.baseAddress, &size, storage) == noErr else {
        throw YlAudioImplementationError.invalidConfiguration
      }
      let layout = AVAudioChannelLayout(layout: storage.assumingMemoryBound(to: AudioChannelLayout.self))
      guard layout.channelCount == channelCount else {
        throw YlAudioImplementationError.invalidConfiguration
      }
      return layout
    }
  }

  private static func aacMagicCookie(audioSpecificConfig: Data) -> Data {
    var cookie = Data()
    func appendDescriptor(tag: UInt8, payloadSize: Int) {
      cookie.append(tag)
      for shift in stride(from: 21, through: 7, by: -7) {
        cookie.append(UInt8((payloadSize >> shift) & 0x7F) | 0x80)
      }
      cookie.append(UInt8(payloadSize & 0x7F))
    }

    appendDescriptor(
      tag: 0x03,
      payloadSize: 3 + 5 + 13 + 5 + audioSpecificConfig.count
    )
    cookie.append(contentsOf: [0x00, 0x00, 0x00])
    appendDescriptor(tag: 0x04, payloadSize: 13 + 5 + audioSpecificConfig.count)
    cookie.append(contentsOf: [
      0x40, 0x15,
      0x00, 0x00, 0x00,
      0x00, 0x00, 0x00, 0x00,
      0x00, 0x00, 0x00, 0x00,
    ])
    appendDescriptor(tag: 0x05, payloadSize: audioSpecificConfig.count)
    cookie.append(audioSpecificConfig)
    return cookie
  }
}

final class YlSystemAudioOutput: YlAudioOutputDriving {
  var supportsTerminalCompletion: Bool { true }
  private let invalidationLock = NSLock()
  private var invalidationHandler: (() -> Void)?
  private var clockInvalidationHandler: (() -> Void)?
  func setClockInvalidationHandler(_ handler: (() -> Void)?) {
    invalidationLock.withLock { clockInvalidationHandler = handler }
  }
  private var configurationObserver: NSObjectProtocol?
  func setInvalidationHandler(_ handler: (() -> Void)?) {
    invalidationLock.withLock { invalidationHandler = handler }
  }
  private let engine: AVAudioEngine
  // The engine owns this singleton and must also own its teardown order.
  private unowned let outputNode: AVAudioOutputNode
  private let player = AVAudioPlayerNode()
  private let timePitch = AVAudioUnitTimePitch()
  #if os(iOS)
  // AVAudioPlayerNode.stop waits for default-QoS completion work. Pause on the
  // control path, then drain on a serial queue at the same QoS as those callbacks.
  private let retirement = DispatchQueue(label: "dev.ylplayer.audio.retirement", qos: .default)
  private var resetting = false
  #endif
  private var resetPending: Bool {
    #if os(iOS)
    invalidationLock.withLock { resetting }
    #else
    false
    #endif
  }

  // Renderer operations serialize writers. Only reuse needs a barrier. Clock
  // readers and native completions must never wait for stop to return.
  private func finishResetBeforeReuse() {
    #if os(iOS)
    if resetPending { retirement.sync {} }
    #endif
  }

  private var configured = false
  private var disposed = false
  #if os(macOS)
  private var outputDeviceID = AudioDeviceID(kAudioObjectUnknown)
  #endif
  private var outputClockAligned = false
  // Captured by the existing clock read, never by the failure-reporting path.
  private var lastPresentationClock: (readHostUs: Int64, outputHostUs: Int64?,
    outputSample: Int64, outputRate: Double, playerHostUs: Int64?,
    playerSample: Int64, playerRate: Double)?

  var clockDiagnostics: String {
    let value = invalidationLock.withLock { lastPresentationClock }
    guard let value else { return "nativeOutputClock=unobserved" }
    return "nativeReadHostUs=\(value.readHostUs) outputHostUs=\(value.outputHostUs ?? -1) "
      + "outputSample=\(value.outputSample) outputRate=\(value.outputRate) "
      + "playerHostUs=\(value.playerHostUs ?? -1) playerSample=\(value.playerSample) playerRate=\(value.playerRate)"
  }

  init(engine: AVAudioEngine = AVAudioEngine()) {
    self.engine = engine
    // Resolve the graph singleton on the control path, outside clock sampling.
    self.outputNode = engine.outputNode
    configurationObserver = NotificationCenter.default.addObserver(
      forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
    ) { [weak self] _ in
      let handlers = self?.invalidationLock.withLock { (self?.clockInvalidationHandler, self?.invalidationHandler) }
      handlers?.0?()
      handlers?.1?()
    }
    engine.attach(player)
    engine.attach(timePitch)
    if YlAppleCompatibility.current.batchesAudioInput {
      timePitch.pitch = 0
      timePitch.overlap = 8
    }
  }

  var volume: Float {
    get { player.volume }
    set { player.volume = newValue }
  }

  var rate: Float {
    get { timePitch.rate }
    set {
      timePitch.rate = newValue
      timePitch.bypass = newValue == 1
    }
  }

  var renderedAudioTime: YlRenderedAudioTime? {
    guard configured, !disposed, !resetPending,
          let nodeTime = player.lastRenderTime,
          let playerTime = player.playerTime(forNodeTime: nodeTime),
          playerTime.sampleRate > 0 else {
      return nil
    }
    return YlRenderedAudioTime(
      sampleTime: playerTime.sampleTime,
      sampleRate: playerTime.sampleRate,
      hostTimeUs: playerTime.isHostTimeValid ? Self.hostMicroseconds(playerTime.hostTime) : nil
    )
  }

  /// TimePitch can render its input >100ms ahead after pause/rate changes.
  /// Convert the actual output-node host timestamp into the player timeline;
  /// passing only host time avoids mixing the output's sample-rate/domain.
  var presentationAudioTime: YlRenderedAudioTime? {
    guard configured, !disposed, !resetPending, let outputTime = outputNode.lastRenderTime,
          outputTime.isHostTimeValid else { return nil }
    var presentationHost = outputTime.hostTime
    #if os(macOS)
    // The HAL can render ahead. Map the running device's current timestamp
    // into player time, bounded by the latest frame the graph actually rendered.
    if presentationHost > mach_absolute_time() {
      let device = invalidationLock.withLock { outputDeviceID }
      var stamp = AudioTimeStamp()
      stamp.mFlags = .hostTimeValid
      if device != kAudioObjectUnknown, AudioDeviceGetCurrentTime(device, &stamp) == noErr,
         stamp.mFlags.contains(.hostTimeValid), stamp.mHostTime > 0 {
        presentationHost = min(presentationHost, stamp.mHostTime)
      }
    }
    #endif
    guard let playerTime = player.playerTime(forNodeTime: AVAudioTime(hostTime: presentationHost)),
          playerTime.isHostTimeValid, playerTime.isSampleTimeValid,
          playerTime.sampleRate.isFinite, playerTime.sampleRate > 0 else { return nil }
    let hostUs = Self.hostMicroseconds(playerTime.hostTime)
    let captured = (readHostUs: Int64(ProcessInfo.processInfo.systemUptime * 1_000_000),
      outputHostUs: Self.hostMicroseconds(outputTime.hostTime),
      outputSample: outputTime.sampleTime, outputRate: outputTime.sampleRate,
      playerHostUs: hostUs, playerSample: playerTime.sampleTime, playerRate: playerTime.sampleRate)
    invalidationLock.withLock { lastPresentationClock = captured }
    return .init(sampleTime: playerTime.sampleTime, sampleRate: playerTime.sampleRate,
      hostTimeUs: hostUs)
  }

  private static func hostMicroseconds(_ value: UInt64) -> Int64? {
    let us = AVAudioTime.seconds(forHostTime: value) * 1_000_000
    guard us.isFinite, us >= 0, us < Double(Int64.max) else { return nil }
    return Int64(us)
  }

  func configure(sampleRate: Double, channelCount: Int) throws {
    try configure(sampleRate: sampleRate, channelCount: channelCount, aligningClockDomains: false)
  }

  func configure(sampleRate: Double, channelCount: Int, aligningClockDomains: Bool) throws {
    guard !disposed,
          let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: AVAudioChannelCount(channelCount),
            interleaved: YlAudioFormatPolicy.usesInterleavedPCM
          ) else {
      throw YlAudioImplementationError.invalidConfiguration
    }
    try configure(format: format, aligningClockDomains: aligningClockDomains)
  }

  func configure(format: AVAudioFormat) throws {
    try configure(format: format, aligningClockDomains: false)
  }

  func configure(format: AVAudioFormat, aligningClockDomains: Bool) throws {
    guard !disposed else { throw YlAudioImplementationError.invalidConfiguration }
    finishResetBeforeReuse()
    engine.stop()
    player.stop()
    engine.disconnectNodeOutput(player)
    engine.disconnectNodeOutput(timePitch)
    engine.connect(player, to: timePitch, format: format)
    engine.connect(timePitch, to: engine.mainMixerNode, format: format)
    if aligningClockDomains || outputClockAligned {
      // Keep the candidate's player/mixer client rate in one graph domain.
      // Fractional SRC blocks between the mixer and output can otherwise make
      // node host timestamps diverge over long playback (48 kHz -> 44.1 kHz).
      // The output unit still converts to the unchanged hardware rate/layout.
      let hardware = outputNode.outputFormat(forBus: 0)
      let graphFormat: AVAudioFormat?
      if aligningClockDomains {
        if let layout = hardware.channelLayout {
          graphFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
            sampleRate: format.sampleRate, interleaved: false, channelLayout: layout)
        } else {
          graphFormat = AVAudioFormat(standardFormatWithSampleRate: format.sampleRate,
            channels: hardware.channelCount)
        }
      } else {
        graphFormat = hardware
      }
      guard let graphFormat else { throw YlAudioImplementationError.invalidConfiguration }
      engine.disconnectNodeOutput(engine.mainMixerNode)
      engine.connect(engine.mainMixerNode, to: outputNode, format: graphFormat)
      outputClockAligned = aligningClockDomains
    }
    engine.prepare()
    #if os(macOS)
    let device = outputNode.auAudioUnit.deviceID
    invalidationLock.withLock { outputDeviceID = device }
    #endif
    configured = true
  }

  func schedule(_ buffer: YlScheduledAudioBuffer, completion: @escaping () -> Void) {
    guard configured, !disposed, let pcm = buffer.payload as? AVAudioPCMBuffer else {
      completion()
      return
    }
    finishResetBeforeReuse()
    player.scheduleBuffer(pcm, completionCallbackType: .dataPlayedBack) { _ in
      completion()
    }
  }

  func schedule(_ buffer: YlScheduledAudioBuffer, mode: YlAudioOutputCompletionMode,
                callbacks: YlAudioOutputCallbacks) {
    guard configured, !disposed, let pcm = buffer.payload as? AVAudioPCMBuffer else {
      // Nothing was submitted: retire the owner without inventing playback.
      // Candidate callers must fence invalidated output separately.
      callbacks.resourcesReleased()
      return
    }
    let callbackType: AVAudioPlayerNodeCompletionCallbackType
    let completion: () -> Void
    switch mode {
    case .renderedResource:
      callbackType = .dataRendered
      completion = callbacks.resourcesReleased
    case .playedBack:
      callbackType = .dataPlayedBack
      completion = callbacks.playedBack
    }
    finishResetBeforeReuse()
    // Forward on the native callback thread. The caller owns serialization;
    // this adapter must not synchronously wait for renderer/control locks.
    player.scheduleBuffer(pcm, completionCallbackType: callbackType) { _ in
      completion()
    }
  }

  func play() throws {
    guard configured, !disposed else {
      throw YlAudioImplementationError.notConfigured
    }
    finishResetBeforeReuse()
    if !engine.isRunning {
      try engine.start()
    }
    player.play()
  }

  func pause() {
    if !resetPending { player.pause() }
  }

  func reset() {
    #if os(iOS)
    guard !disposed, !resetPending else { return }
    player.pause()
    invalidationLock.withLock { resetting = true }
    retirement.async(qos: .default, flags: .enforceQoS) { [self] in
      player.stop()
      player.reset()
      timePitch.reset()
      invalidationLock.withLock { resetting = false }
    }
    #else
    player.stop()
    player.reset()
    #endif
  }

  func dispose() {
    guard !disposed else { return }
    disposed = true
    #if os(iOS)
    // Output must be silent before returning. Retain only the retired graph
    // until any pending reset finishes, including when called from deinit.
    engine.stop()
    retirement.async(qos: .default, flags: .enforceQoS) { [engine, player, timePitch] in
      player.stop()
      engine.disconnectNodeOutput(player)
      engine.disconnectNodeOutput(timePitch)
      engine.detach(player)
      engine.detach(timePitch)
    }
    #else
    player.stop()
    engine.stop()
    engine.disconnectNodeOutput(player)
    engine.disconnectNodeOutput(timePitch)
    engine.detach(player)
    engine.detach(timePitch)
    #endif
  }

  deinit {
    if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
    dispose()
  }
}

private enum YlAudioImplementationError: Error {
  case invalidConfiguration
  case notConfigured
  case allocationFailed
  case conversionFailed
}

private extension NSLock {
  func withLock<T>(_ body: () -> T) -> T {
    lock()
    defer { unlock() }
    return body()
  }
}

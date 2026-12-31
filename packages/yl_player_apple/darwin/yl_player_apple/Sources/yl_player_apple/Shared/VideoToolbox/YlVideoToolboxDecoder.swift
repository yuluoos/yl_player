import yl_player_media_core
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox
import YlFFmpegBridge

struct YlVTDecodedImage {
  let status: OSStatus
  let pixelBuffer: CVPixelBuffer?
  let pts: CMTime
  let duration: CMTime
  let keyframe: Bool
  let generation: UInt64
  let reservation: YlVideoDecodeReservation?
  let ownershipToken: AnyObject?

  init(status: OSStatus, pixelBuffer: CVPixelBuffer?, pts: CMTime, duration: CMTime,
       keyframe: Bool, generation: UInt64, reservation: YlVideoDecodeReservation? = nil,
       ownershipToken: AnyObject?) {
    self.pixelBuffer = pixelBuffer
    self.status = status
    self.pts = pts
    self.duration = duration
    self.keyframe = keyframe
    self.generation = generation
    self.reservation = reservation
    self.ownershipToken = ownershipToken
  }
}

enum YlVideoToolboxDecodePolicy {
  static let frameFlags: VTDecodeFrameFlags = YlAppleCompatibility.current.limitsVideoReservations
    ? [._EnableAsynchronousDecompression, ._EnableTemporalProcessing]
    : [._EnableAsynchronousDecompression, ._1xRealTimePlayback]
}

final class YlVideoDecodeBudget {
  private let condition = NSCondition()
  private let maxBytes: Int
  private let maxFrames: Int
  private let maxPendingFrames: Int
  private var reservations = 0
  private var bytes = 0
  private var frames = 0
  private var generation: UInt64 = 1

  init(maxBytes: Int, maxFrames: Int = 16, maxPendingFrames: Int = 256) {
    precondition(maxBytes > 0)
    precondition(maxFrames > 0)
    precondition(maxPendingFrames > 0)
    self.maxPendingFrames = maxPendingFrames
    self.maxBytes = maxBytes
    self.maxFrames = maxFrames
  }

  var inFlightBytes: Int {
    condition.lock()
    defer { condition.unlock() }
    return bytes
  }

  var inFlightFrames: Int {
    condition.lock()
    defer { condition.unlock() }
    return frames
  }

  func reserve(
    byteCount: Int,
    timeout: TimeInterval = 2,
    shouldCancel: () -> Bool = { false }
  ) throws -> YlVideoDecodeReservation? {
    try reserve(byteCount: byteCount, timeout: timeout, pending: false, shouldCancel: shouldCancel)
  }

  func reservePending(
    byteCount: Int,
    timeout: TimeInterval = 2,
    shouldCancel: () -> Bool = { false }
  ) throws -> YlVideoDecodeReservation? {
    try reserve(byteCount: byteCount, timeout: timeout, pending: true, shouldCancel: shouldCancel)
  }

  private func reserve(
    byteCount: Int, timeout: TimeInterval, pending: Bool, shouldCancel: () -> Bool
  ) throws -> YlVideoDecodeReservation? {
    let charge = max(1, byteCount)
    guard charge <= maxBytes else {
      throw NativePlayerError(
        category: "resource",
        code: "resource.network_buffer_limit",
        message: "A compressed video sample exceeded its memory budget."
      )
    }
    let deadline = Date(timeIntervalSinceNow: max(0, timeout))
    condition.lock()
    defer { condition.unlock() }
    while true {
      if shouldCancel() { return nil }
      let (nextBytes, overflow) = bytes.addingReportingOverflow(charge)
      if !overflow, nextBytes <= maxBytes,
         reservations < maxPendingFrames, pending || frames < maxFrames {
        bytes = nextBytes
        reservations += 1
        if !pending { frames += 1 }
        return YlVideoDecodeReservation(
          budget: self,
          byteCount: charge,
          generation: generation,
          occupiesFrame: !pending
        )
      }
      guard deadline.timeIntervalSinceNow > 0 else {
        throw NativePlayerError(
          category: "resource",
          code: "resource.video_decoder_backpressure_timeout",
          message: "The hardware video decoder did not release buffer capacity in time."
        )
      }
      _ = condition.wait(until: min(
        deadline,
        Date(timeIntervalSinceNow: 0.02)
      ))
    }
  }

  fileprivate func beginDecoding(generation: UInt64, shouldCancel: () -> Bool) throws -> Bool {
    let deadline = Date(timeIntervalSinceNow: 2)
    condition.lock()
    defer { condition.unlock() }
    while self.generation == generation, !shouldCancel() {
      if frames < maxFrames {
        frames += 1
        return true
      }
      guard deadline.timeIntervalSinceNow > 0 else {
        throw NativePlayerError(
          category: "resource", code: "resource.video_decoder_backpressure_timeout",
          message: "The hardware video decoder did not release buffer capacity in time."
        )
      }
      _ = condition.wait(until: min(deadline, Date(timeIntervalSinceNow: 0.02)))
    }
    return false
  }

  fileprivate func complete(byteCount: Int, generation: UInt64, occupiesFrame: Bool) {
    condition.lock()
    if self.generation == generation {
      bytes = max(0, bytes - max(1, byteCount))
      reservations = max(0, reservations - 1)
      if occupiesFrame { frames = max(0, frames - 1) }
    }
    condition.broadcast()
    condition.unlock()
  }

  func reset() {
    condition.lock()
    bytes = 0
    frames = 0
    reservations = 0
    generation &+= 1
    condition.broadcast()
    condition.unlock()
  }
}

final class YlVideoDecodeReservation {
  fileprivate let byteCount: Int
  private let generation: UInt64
  private let lock = NSLock()
  private var budget: YlVideoDecodeBudget?
  private var occupiesFrame: Bool
  var managedPayload: YlManagedBufferLedger.Token?

  fileprivate init(
    budget: YlVideoDecodeBudget,
    byteCount: Int,
    generation: UInt64,
    occupiesFrame: Bool
  ) {
    self.occupiesFrame = occupiesFrame
    self.budget = budget
    self.byteCount = byteCount
    self.generation = generation
  }

  func beginDecoding(shouldCancel: () -> Bool) throws -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard let budget, !shouldCancel() else { return false }
    if occupiesFrame { return true }
    occupiesFrame = try budget.beginDecoding(generation: generation, shouldCancel: shouldCancel)
    return occupiesFrame
  }

  func release() {
    lock.lock()
    let budget = self.budget
    self.budget = nil
    let occupiesFrame = self.occupiesFrame
    lock.unlock()
    budget?.complete(byteCount: byteCount, generation: generation, occupiesFrame: occupiesFrame)
  }

  deinit { release() }
}

final class YlHardwareDecoderLease {
  private weak var pool: YlHardwareDecoderLeasePool?
  private let lock = NSLock()
  private var released = false

  fileprivate init(pool: YlHardwareDecoderLeasePool) {
    self.pool = pool
  }

  func release() {
    let shouldRelease = lock.withLock { () -> Bool in
      guard !released else { return false }
      released = true
      return true
    }
    if shouldRelease { pool?.release() }
  }

  deinit { release() }
}

final class YlHardwareDecoderLeasePool {
  static let shared = YlHardwareDecoderLeasePool(maxConcurrentLeases: 1)

  private let lock = NSLock()
  private let maxConcurrentLeases: Int
  private var activeLeases = 0

  init(maxConcurrentLeases: Int) {
    precondition(maxConcurrentLeases > 0)
    self.maxConcurrentLeases = maxConcurrentLeases
  }

  func acquire() throws -> YlHardwareDecoderLease {
    try lock.withLock {
      guard activeLeases < maxConcurrentLeases else {
        throw NativePlayerError(
          category: "resource",
          code: "resource.video_decoder_limit",
          message: "The hardware video decoder is already in use."
        )
      }
      activeLeases += 1
      return YlHardwareDecoderLease(pool: self)
    }
  }

  fileprivate func release() {
    lock.withLock { activeLeases = max(0, activeLeases - 1) }
  }
}

/// Decoder lifetime and output contract; admission requires explicit evidence.
protocol YlVTSession: AnyObject {
  /// Legacy convenience flag; this alone cannot establish hardware admission.
  var usesHardwareDecoder: Bool { get }
  /// Evidence from the initialized decoder. Boolean-only implementations stay unknown.
  var hardwareEvidence: YlHardwareDecoderEvidence { get }
  func decode(
    _ sample: CMSampleBuffer,
    generation: UInt64,
    reservation: YlVideoDecodeReservation?
  ) -> OSStatus
  func flush()
  func invalidate()
}

extension YlVTSession {
  // Legacy Boolean-only implementations provide no positive evidence.
  var hardwareEvidence: YlHardwareDecoderEvidence { .unknown }
}

protocol YlVTSessionFactory {
  func makeSession(
    formatDescription: CMVideoFormatDescription,
    output: @escaping (YlVTDecodedImage) -> Void
  ) throws -> YlVTSession
  func makeSession(formatDescription: CMVideoFormatDescription, outputPixelFormat: OSType?,
                   output: @escaping (YlVTDecodedImage) -> Void) throws -> YlVTSession
}

extension YlVTSessionFactory {
  func makeSession(formatDescription: CMVideoFormatDescription, outputPixelFormat: OSType?,
                   output: @escaping (YlVTDecodedImage) -> Void) throws -> YlVTSession {
    try makeSession(formatDescription: formatDescription, output: output)
  }
}

struct YlVideoFrame {
  let pixelBuffer: CVPixelBuffer
  let ptsUs: Int64
  let durationUs: Int64
  let keyframe: Bool
  let generation: UInt64
  let ownershipToken: AnyObject?
  var reservation: YlManagedBufferLedger.Token? = nil
}

protocol YlVideoToolboxDecoding: AnyObject {
  func reserve(
    byteCount: Int,
    shouldCancel: () -> Bool
  ) throws -> YlVideoDecodeReservation?
  func decode(
    sample: CMSampleBuffer,
    generation: UInt64,
    reservation: YlVideoDecodeReservation?
  )
  func drain()
  func flush()
  func dispose()
}

final class YlVideoToolboxDecoder: YlVideoToolboxDecoding {
  private let lock = NSLock()
  private let onFrame: (YlVideoFrame) -> Void
  private let onError: (NativePlayerError) -> Void
  private let outputRelay: YlVTOutputRelay
  private let requiresProfile8Output: Bool
  private let isProfile8BaseLayer: Bool
  private let budget: YlVideoDecodeBudget
  private let bufferScope: YlManagedBufferScope?
  private var lease: YlHardwareDecoderLease?
  // A FEL pair is one admitted playback owner with two hardware sessions.
  // The coordinator releases this lease only after both sessions are retired.
  private var sharedLease: YlHardwareDecoderLease?
  private var session: YlVTSession?
  let hardwareEvidence: YlHardwareDecoderEvidence
  var usesHardwareDecoder: Bool { hardwareEvidence.mode == .hardware }
  private var activeGeneration: UInt64?
  private var disposed = false

  init(
    formatDescription: CMVideoFormatDescription,
    maxInFlightBytes: Int = 4 * 1024 * 1024,
    bufferScope: YlManagedBufferScope? = nil,
    factory: YlVTSessionFactory = YlHardwareVTSessionFactory(),
    sharedLease: YlHardwareDecoderLease? = nil,
    outputPixelFormat: OSType? = nil,
    isProfile8BaseLayer: Bool = false,
    onFrame: @escaping (YlVideoFrame) -> Void,
    onError: @escaping (NativePlayerError) -> Void
  ) throws {
    self.bufferScope = bufferScope
    self.onFrame = onFrame
    self.onError = onError
    self.budget = YlVideoDecodeBudget(maxBytes: maxInFlightBytes)
    self.isProfile8BaseLayer = isProfile8BaseLayer
    self.requiresProfile8Output = YlHDRVideoPolicy.requiresProfile8Output(formatDescription)
    self.sharedLease = sharedLease
    if YlAppleCompatibility.current.limitsVideoReservations && sharedLease == nil {
      self.lease = try YlHardwareDecoderLeasePool.shared.acquire()
    }
    let outputRelay = YlVTOutputRelay()
    self.outputRelay = outputRelay
    let createdSession = try factory.makeSession(
      formatDescription: formatDescription,
      outputPixelFormat: outputPixelFormat,
      output: { image in outputRelay.handle(image) }
    )
    session = createdSession
    hardwareEvidence = createdSession.hardwareEvidence
    outputRelay.decoder = self
  }

  static func makeFormatDescription(
    context: YLFMediaContextRef?,
    streamIndex: Int32
  ) throws -> CMVideoFormatDescription {
    var unmanagedDescription: Unmanaged<CMVideoFormatDescription>?
    let result = ylf_copy_video_format_description(
      context,
      streamIndex,
      &unmanagedDescription
    )
    guard result == YLFResultOK, let unmanagedDescription else {
      var stream = YLFStreamInfo()
      let infoResult = ylf_copy_stream_info(context, streamIndex, &stream)
      throw configurationFailure(
        result: result,
        codec: infoResult == YLFResultOK ? stream.codec : nil,
        configBytes: ylf_stream_codec_config_size(context, streamIndex),
        streamIndex: streamIndex,
        width: infoResult == YLFResultOK ? stream.width : nil,
        height: infoResult == YLFResultOK ? stream.height : nil
      )
    }
    return unmanagedDescription.takeRetainedValue()
  }

  static func makeFormatDescription(
    codec: Int32,
    configuration: [UInt8]
  ) throws -> CMVideoFormatDescription {
    var unmanagedDescription: Unmanaged<CMVideoFormatDescription>?
    let result = configuration.withUnsafeBytes { bytes in
      ylf_copy_video_format_description_from_codec_config(
        codec,
        bytes.bindMemory(to: UInt8.self).baseAddress,
        bytes.count,
        &unmanagedDescription
      )
    }
    guard result == YLFResultOK, let unmanagedDescription else {
      throw configurationFailure(result: result, codec: codec, configBytes: configuration.count)
    }
    return unmanagedDescription.takeRetainedValue()
  }

  static func makeFormatDescription(context: YLFMediaContextRef, streamIndex: Int32,
    configuration: [UInt8]) throws -> CMVideoFormatDescription {
    var description: Unmanaged<CMVideoFormatDescription>?
    let result = configuration.withUnsafeBytes { bytes in
      ylf_copy_video_format_description_with_codec_config(context, streamIndex,
        bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, &description)
    }
    guard result == YLFResultOK, let description else {
      var stream = YLFStreamInfo()
      if ylf_copy_stream_info(context, streamIndex, &stream) == YLFResultOK, Int(stream.codec) == YLFCodecVP9 {
        throw ylVP9UnsupportedError()
      }
      throw configurationFailure(result: result, codec: Int32(YLFCodecHEVC),
        configBytes: configuration.count, streamIndex: streamIndex)
    }
    return description.takeRetainedValue()
  }

  private static func configurationFailure(
    result: Int32, codec: Int32?, configBytes: Int, streamIndex: Int32? = nil,
    width: Int32? = nil, height: Int32? = nil
  ) -> NativePlayerError {
    let codecName = codec == Int32(YLFCodecH264) ? "h264"
      : codec == Int32(YLFCodecHEVC) ? "hevc" : "unknown"
    // Metadata only: never log the source, codec bytes, paths or credentials.
    // The bridge's -8 result combines parser and CoreMedia errors; it is not OSStatus.
    let diagnostic = "stage=formatDescription codec=\(codecName) streamIndex=\(streamIndex ?? -1)"
      + " width=\(width ?? -1) height=\(height ?? -1) configBytes=\(configBytes) bridgeResult=\(result)"
    if result == YLFResultVideoConfigurationUnsupported {
      return YlHardwareDecoderEvidence.unavailable()
    }
    if result == YLFResultDolbyVisionUnsupported {
      NSLog("%@", "[YLPlayer][VideoToolbox] event=dolbyVisionUnsupported \(diagnostic)")
      return NativePlayerError(category: "decoderUnsupported", code: "decoder.dolby_vision_unsupported",
        message: "This Dolby Vision profile is unsupported by the current native output path.", diagnostic: diagnostic)
    }
    NSLog("%@", "[YLPlayer][VideoToolbox] event=videoConfigurationInvalid \(diagnostic)")
    return NativePlayerError(category: "decoderFailure", code: "decoder.video_configuration_invalid",
      message: "The video codec configuration is invalid.", diagnostic: diagnostic)
  }

  func reserve(
    byteCount: Int,
    shouldCancel: () -> Bool
  ) throws -> YlVideoDecodeReservation? {
    try budget.reserve(byteCount: byteCount, shouldCancel: shouldCancel)
  }

  func reserveSubmission(
    byteCount: Int,
    shouldCancel: () -> Bool
  ) throws -> YlVideoDecodeReservation? {
    try budget.reservePending(byteCount: byteCount, shouldCancel: shouldCancel)
  }

  func decode(
    sample: CMSampleBuffer,
    generation: UInt64,
    reservation: YlVideoDecodeReservation? = nil
  ) {
    lock.lock()
    guard !disposed, let session else {
      lock.unlock()
      reservation?.release()
      return
    }
    activeGeneration = generation
    lock.unlock()

    let status = session.decode(
      sample,
      generation: generation,
      reservation: reservation
    )
    if status != noErr {
      onError(NativePlayerError(
        category: "decoderFailure",
        code: "decoder.video_decode_failed",
        message: "VideoToolbox rejected a compressed video sample.",
        diagnostic: "OSStatus \(status)"
      ))
    }
  }

  func drain() {
    lock.lock()
    guard !disposed else {
      lock.unlock()
      return
    }
    let session = session
    lock.unlock()
    session?.flush()
    budget.reset()
  }

  func flush() {
    lock.lock()
    guard !disposed else {
      lock.unlock()
      return
    }
    activeGeneration = nil
    let session = session
    lock.unlock()
    session?.flush()
    budget.reset()
  }

  func dispose() {
    lock.lock()
    guard !disposed else {
      lock.unlock()
      return
    }
    disposed = true
    activeGeneration = nil
    let session = session
    self.session = nil
    let lease = lease
    self.lease = nil
    lock.unlock()
    session?.invalidate()
    sharedLease = nil
    budget.reset()
    lease?.release()
  }

  fileprivate func handle(_ image: YlVTDecodedImage) {
    defer { image.reservation?.managedPayload?.endQueuedTiming(); image.reservation?.release() }
    lock.lock()
    let acceptsOutput = !disposed && activeGeneration == image.generation
    lock.unlock()
    guard acceptsOutput else { return }

    guard image.status == noErr else {
      onError(NativePlayerError(
        category: "decoderFailure",
        code: "decoder.video_decode_failed",
        message: "VideoToolbox failed to decode a video frame.",
        diagnostic: "OSStatus \(image.status)"
      ))
      return
    }
    guard let pixelBuffer = image.pixelBuffer else { return }
    if isProfile8BaseLayer && CVPixelBufferGetPixelFormatType(pixelBuffer) != kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange {
      onError(YlDolbyHEVCFraming.invalidBaseLayer)
      return
    }
    // An HEVC decoder may accept the compatible base layer but discard the RPU.
    if requiresProfile8Output && !YlHDRVideoPolicy.preservesProfile8(pixelBuffer) {
      onError(NativePlayerError(category: "decoderUnsupported", code: "decoder.dolby_vision_unsupported",
        message: "The decoder could not preserve Dolby Vision Profile 8 output.",
        diagnostic: "Expected a 10-bit video-range frame with Dolby Vision RPU data."))
      return
    }

    let frameReservation = bufferScope?.reserve(category: .queuedVideoFrames, bytes: CVPixelBufferGetDataSize(pixelBuffer))
    guard bufferScope == nil || frameReservation != nil else { return }
    guard frameReservation?.carryTiming(ptsUs: Self.microseconds(image.pts), durationUs: Self.microseconds(image.duration, unknown: 0), from: image.reservation?.managedPayload) ?? true else {
      onError(YlManagedBufferLedger.unsupported("decoded frame timing pts=\(Self.microseconds(image.pts)) duration=\(Self.microseconds(image.duration, unknown: 0))")); return
    }
    onFrame(YlVideoFrame(
      pixelBuffer: pixelBuffer,
      ptsUs: Self.microseconds(image.pts),
      durationUs: Self.microseconds(image.duration, unknown: 0),
      keyframe: image.keyframe,
      generation: image.generation,
      ownershipToken: image.ownershipToken,
      reservation: frameReservation
    ))
  }

  private static func microseconds(_ time: CMTime, unknown: Int64 = .min) -> Int64 {
    guard time.isValid, !time.isIndefinite else { return unknown }
    return CMTimeConvertScale(time, timescale: 1_000_000, method: .default).value
  }

  deinit {
    dispose()
  }
}

private final class YlVTOutputRelay {
  weak var decoder: YlVideoToolboxDecoder?

  func handle(_ image: YlVTDecodedImage) {
    decoder?.handle(image)
  }
}

private final class YlVTFrameContext {
  let generation: UInt64
  let keyframe: Bool
  let reservation: YlVideoDecodeReservation?

  init(
    generation: UInt64,
    keyframe: Bool,
    reservation: YlVideoDecodeReservation?
  ) {
    self.generation = generation
    self.keyframe = keyframe
    self.reservation = reservation
  }
}

private final class YlVTOutputContext {
  let output: (YlVTDecodedImage) -> Void

  init(output: @escaping (YlVTDecodedImage) -> Void) {
    self.output = output
  }
}

private let ylVTOutputCallback: VTDecompressionOutputCallback = {
  outputReference,
  sourceFrameReference,
  status,
  _,
  imageBuffer,
  presentationTimeStamp,
  presentationDuration in
  guard let outputReference, let sourceFrameReference else { return }
  let output = Unmanaged<YlVTOutputContext>
    .fromOpaque(outputReference)
    .takeUnretainedValue()
  let frame = Unmanaged<YlVTFrameContext>
    .fromOpaque(sourceFrameReference)
    .takeRetainedValue()
  output.output(YlVTDecodedImage(
    status: status,
    pixelBuffer: imageBuffer,
    pts: presentationTimeStamp,
    duration: presentationDuration,
    keyframe: frame.keyframe,
    generation: frame.generation,
    reservation: frame.reservation,
    ownershipToken: nil
  ))
}

final class YlHardwareVTSessionFactory: YlVTSessionFactory {
  private let policy: YlDecoderPolicy
  private let propertyReader: YlVTSessionPropertyReader
  init(policy: YlDecoderPolicy = .hardwareRequired,
       propertyReader: YlVTSessionPropertyReader = .init()) {
    self.policy = policy; self.propertyReader = propertyReader
  }
  func makeSession(
    formatDescription: CMVideoFormatDescription,
    output: @escaping (YlVTDecodedImage) -> Void
  ) throws -> YlVTSession {
    try makeSession(formatDescription: formatDescription, outputPixelFormat: nil, output: output)
  }

  func makeSession(formatDescription: CMVideoFormatDescription, outputPixelFormat: OSType?,
                   output: @escaping (YlVTDecodedImage) -> Void) throws -> YlVTSession {
    let codec = CMFormatDescriptionGetMediaSubType(formatDescription)
    let requiresHardware = policy == .hardwareRequired || codec == kCMVideoCodecType_VP9
    // Xcode 26.2 (Swift 6.2.3) first declares this API for iOS. A runtime
    // availability check alone still fails to compile against earlier SDKs.
    #if os(macOS) || compiler(>=6.2.3)
    if codec == kCMVideoCodecType_VP9 {
      if #available(macOS 11.0, iOS 26.2, *) { VTRegisterSupplementalVideoDecoderIfAvailable(codec) }
    }
    #endif
    guard codec == kCMVideoCodecType_H264 || codec == kCMVideoCodecType_HEVC
            || codec == kCMVideoCodecType_DolbyVisionHEVC || codec == kCMVideoCodecType_VP9 || codec == kCMVideoCodecType_AV1 || codec == kCMVideoCodecType_MPEG2Video,
          !requiresHardware || (YlVTSessionPropertyReader.isSupported && VTIsHardwareDecodeSupported(codec)) else {
      throw Self.hardwareUnavailable(status: nil)
    }

    let outputContext = YlVTOutputContext(output: output)
    var callback = VTDecompressionOutputCallbackRecord(
      decompressionOutputCallback: ylVTOutputCallback,
      decompressionOutputRefCon: Unmanaged.passUnretained(outputContext).toOpaque()
    )
    var specification: [CFString: Any] = [:]
    if #available(macOS 10.9, iOS 17.0, *) {
      if requiresHardware {
        specification[kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder] = kCFBooleanTrue
      } else if policy == .hardwarePreferred {
        specification[kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder] = kCFBooleanTrue
      }
    }
    let decoderSpecification = specification as CFDictionary
    var imageAttributes: [String: Any] = [
      kCVPixelBufferPixelFormatTypeKey as String:
        outputPixelFormat ?? YlHDRVideoPolicy.pixelFormat(for: formatDescription),
      kCVPixelBufferIOSurfacePropertiesKey as String: [:],
    ]
    if YlAppleCompatibility.current.limitsVideoReservations {
      imageAttributes[kCVPixelBufferMetalCompatibilityKey as String] = true
    }
    var rawSession: VTDecompressionSession?
    let status = VTDecompressionSessionCreate(
      allocator: kCFAllocatorDefault,
      formatDescription: formatDescription,
      decoderSpecification: decoderSpecification,
      imageBufferAttributes: imageAttributes as CFDictionary,
      outputCallback: &callback,
      decompressionSessionOut: &rawSession
    )
    guard status == noErr, let rawSession else {
      throw Self.hardwareUnavailable(status: status)
    }

    let evidence = propertyReader.evidence(for: rawSession)
    if requiresHardware && evidence.mode != .hardware {
      VTDecompressionSessionInvalidate(rawSession)
      throw Self.hardwareUnavailable(status: noErr)
    }
    return YlHardwareVTSession(
      session: rawSession, outputContext: outputContext, hardwareEvidence: evidence
    )
  }

  private static func hardwareUnavailable(status: OSStatus?) -> NativePlayerError {
    NativePlayerError(
      category: "decoderUnsupported",
      code: "decoder.video_hardware_unavailable",
      message: "A hardware decoder for this video codec is unavailable.",
      diagnostic: status.map { "OSStatus \($0)" }
    )
  }
}

private final class YlHardwareVTSession: YlVTSession {
  let hardwareEvidence: YlHardwareDecoderEvidence
  var usesHardwareDecoder: Bool { hardwareEvidence.mode == .hardware }
  private let outputContext: YlVTOutputContext
  private var session: VTDecompressionSession?
  private let lock = NSLock()

  init(
    session: VTDecompressionSession,
    outputContext: YlVTOutputContext,
    hardwareEvidence: YlHardwareDecoderEvidence
  ) {
    self.session = session
    self.outputContext = outputContext
    self.hardwareEvidence = hardwareEvidence
  }

  func decode(
    _ sample: CMSampleBuffer,
    generation: UInt64,
    reservation: YlVideoDecodeReservation?
  ) -> OSStatus {
    lock.lock()
    guard let session else {
      lock.unlock()
      return kVTInvalidSessionErr
    }
    let keyframe = Self.isKeyframe(sample)
    let frameReference = Unmanaged.passRetained(
      YlVTFrameContext(
        generation: generation,
        keyframe: keyframe,
        reservation: reservation
      )
    )
    var infoFlags = VTDecodeInfoFlags()
    let status = VTDecompressionSessionDecodeFrame(
      session,
      sampleBuffer: sample,
      flags: YlVideoToolboxDecodePolicy.frameFlags,
      frameRefcon: frameReference.toOpaque(),
      infoFlagsOut: &infoFlags
    )
    lock.unlock()
    if status != noErr {
      frameReference.release()
    }
    return status
  }

  func flush() {
    lock.lock()
    guard let session else {
      lock.unlock()
      return
    }
    VTDecompressionSessionFinishDelayedFrames(session)
    VTDecompressionSessionWaitForAsynchronousFrames(session)
    lock.unlock()
  }

  func invalidate() {
    lock.lock()
    guard let session else {
      lock.unlock()
      return
    }
    VTDecompressionSessionFinishDelayedFrames(session)
    VTDecompressionSessionWaitForAsynchronousFrames(session)
    VTDecompressionSessionInvalidate(session)
    self.session = nil
    lock.unlock()
    withExtendedLifetime(outputContext) {}
  }

  private static func isKeyframe(_ sample: CMSampleBuffer) -> Bool {
    guard let attachments = CMSampleBufferGetSampleAttachmentsArray(
      sample,
      createIfNecessary: false
    ),
          CFArrayGetCount(attachments) > 0,
          let dictionary = CFArrayGetValueAtIndex(attachments, 0) else {
      return true
    }
    return !CFDictionaryContainsKey(
      unsafeBitCast(dictionary, to: CFDictionary.self),
      Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque()
    )
  }

  deinit {
    invalidate()
  }
}

import yl_player_media_core
import ObjectiveC
import CoreMedia
import Foundation
import YlFFmpegBridge

protocol YlVideoPipelineOutput: AnyObject {
  func setDemuxPumping(_ value: Bool)
  func receive(_ frame: YlVideoFrame)
  func fail(_ error: NativePlayerError)
  func shouldCancelVideoTask(generation: UInt64) -> Bool
  func shouldReportVideoFailure(generation: UInt64) -> Bool
  func isVideoDrainCurrent(generation: UInt64) -> Bool
}

final class YlFallbackOutputRelay {
  weak var backend: (any YlVideoPipelineOutput)?
  func frame(_ frame: YlVideoFrame) { backend?.receive(frame) }
  func error(_ error: NativePlayerError) { backend?.fail(error) }
}

private var ylManagedSamplePayloadAssociation: UInt8 = 0

/// Keep opaque ownership out of CM attachments serialized to the VT service.
/// The backing block also owns the receipt if a sample copy outlives its source.
func ylRetainManagedPayload(_ token: YlManagedBufferLedger.Token, in sample: CMSampleBuffer) {
  objc_setAssociatedObject(sample, &ylManagedSamplePayloadAssociation, token, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
  if let block = CMSampleBufferGetDataBuffer(sample) {
    objc_setAssociatedObject(block, &ylManagedSamplePayloadAssociation, token, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
  }
}

/// Owns format, decoder and serialized submissions. Session-generation predicates
/// are captured per submission and never rebound to later session authority.
final class YlVideoPipeline {
  enum Resource {
    case ordinary(any YlVideoDecoderResource, CMVideoFormatDescription, YlSoftwareVideoConfiguration? = nil,
                  baseLayer: CMVideoFormatDescription? = nil)
    case fel(YlFELVideoDecoder, YlFELConfiguration)

    fileprivate var baseLayer: CMVideoFormatDescription? {
      if case let .ordinary(_, _, _, base) = self { return base }
      return nil
    }
    fileprivate var format: CMVideoFormatDescription {
      switch self {
      case let .ordinary(_, format, _, _): return format
      case let .fel(_, configuration): return configuration.baseFormat
      }
    }
    fileprivate var softwareConfiguration: YlSoftwareVideoConfiguration? {
      if case let .ordinary(_, _, configuration, _) = self { return configuration }
      return nil
    }
    fileprivate var felConfiguration: YlFELConfiguration? {
      if case let .fel(_, configuration) = self { return configuration }
      return nil
    }
    fileprivate var decoder: (any YlVideoDecoderResource)? {
      if case let .ordinary(decoder, _, _, _) = self { return decoder }
      return nil
    }
    fileprivate var felDecoder: YlFELVideoDecoder? {
      if case let .fel(decoder, _) = self { return decoder }
      return nil
    }
    func dispose() {
      switch self {
      case let .ordinary(decoder, _, _, _): decoder.dispose()
      case let .fel(decoder, _): decoder.dispose()
      }
    }
  }
  private var format: CMVideoFormatDescription
  private var softwareConfiguration: YlSoftwareVideoConfiguration?
  private let softwareServices: YlSoftwareDecodeServices
  private var felConfiguration: YlFELConfiguration?
  private var resource: Resource?
  private let useProfile8BaseLayer: Bool
  private var profile8: Bool
  private var hevcRandomAccess = YlHEVCRandomAccessGate()
  private var vp9PacketGate: YlVP9PacketGate?
  private var decoder: (any YlVideoDecoderResource)? { resource?.decoder }
  private let submissions = YlVideoSubmissionQueue()
  private let outputRelay = YlFallbackOutputRelay()
  private let bufferBudget: YlFallbackBufferBudget
  private let factory: YlVTSessionFactory
  private let policy: YlDecoderPolicy

  init(format: CMVideoFormatDescription, useProfile8BaseLayer: Bool = false, bufferBudget: YlFallbackBufferBudget,
       factory: YlVTSessionFactory, policy: YlDecoderPolicy = .systemDefault,
       felConfiguration: YlFELConfiguration? = nil,
       softwareConfiguration: YlSoftwareVideoConfiguration? = nil,
       softwareServices: YlSoftwareDecodeServices = .init()) {
    self.softwareConfiguration = softwareConfiguration
    self.softwareServices = softwareServices
    self.policy = policy
    self.format = format
    self.useProfile8BaseLayer = useProfile8BaseLayer
    self.profile8 = YlHDRVideoPolicy.requiresProfile8Output(format)
    self.bufferBudget = bufferBudget
    self.factory = factory
    self.felConfiguration = felConfiguration
  }

  private func makeFormatDescription(context: YLFMediaContextRef, streamIndex: Int32) throws -> CMVideoFormatDescription {
    try YlVideoToolboxDecoder.makeFormatDescription(context: context, streamIndex: streamIndex)
  }

  private func makeDecoder(format: CMVideoFormatDescription, isProfile8BaseLayer: Bool,
      configuration: YlSoftwareVideoConfiguration?) throws -> any YlVideoDecoderResource {
    try YlVideoDecoderSelection.choose(policy: policy, hardware: {
      try YlVideoToolboxDecoder(formatDescription: format,
        maxInFlightBytes: bufferBudget.inFlightPacketBytes, bufferScope: bufferBudget.bufferScope, factory: factory,
        isProfile8BaseLayer: isProfile8BaseLayer,
        onFrame: { [outputRelay] in outputRelay.frame($0) }, onError: { [outputRelay] in outputRelay.error($0) })
    }, software: {
      try softwareServices.make(configuration: configuration, format: format, budget: bufferBudget,
        onFrame: { [outputRelay] in outputRelay.frame($0) }, onError: { [outputRelay] in outputRelay.error($0) })
    })
  }

  var geometry: YlVideoGeometry? { YlVideoGeometryResolver.managed(format: format) }
  var isDrained: Bool { submissions.isDrained }
  var hasDecoder: Bool { resource != nil }
  var hardwareEvidence: YlHardwareDecoderEvidence {
    resource?.felDecoder?.hardwareEvidence ?? decoder?.hardwareEvidence ?? .unknown
  }
  var usesHardwareDecoder: Bool? { resource?.felDecoder?.usesHardwareDecoder ?? decoder?.usesHardwareDecoder }
  func connect(_ output: any YlVideoPipelineOutput) { outputRelay.backend = output }
  func initializeDecoder() throws {
    let candidate = try prepareCurrent()
    install(candidate)?.dispose()
  }
  func discardDecoder() { detach()?.dispose() }
  private func makeResource(format: CMVideoFormatDescription,
                            felConfiguration: YlFELConfiguration?,
                            softwareConfiguration: YlSoftwareVideoConfiguration?) throws -> Resource {
    if let felConfiguration {
      return .fel(try YlFELVideoDecoder(configuration: felConfiguration,
        bufferBudget: bufferBudget, factory: factory, policy: policy,
        onFrame: { [outputRelay] frame in outputRelay.frame(frame) },
        onError: { [outputRelay] error in outputRelay.error(error) }), felConfiguration)
    }
    let base = useProfile8BaseLayer ? YlHDRVideoPolicy.compatibleBaseLayer(format) : nil
    return .ordinary(try makeDecoder(format: base ?? format, isProfile8BaseLayer: base != nil,
      configuration: softwareConfiguration),
      format, softwareConfiguration, baseLayer: base)
  }
  func prepareCurrent() throws -> Resource {
    try makeResource(format: format, felConfiguration: felConfiguration, softwareConfiguration: softwareConfiguration)
  }
  func prepare(context: YLFMediaContextRef, streamIndex: Int32,
               checkCancellation: () throws -> Void = {},
               rewind: () throws -> Void = {
                 throw NativePlayerError(category: "unsupported", code: "decoder.fel_probe_requires_rewind",
                   message: "Dolby Vision enhancement-layer probing requires a rewindable source.")
               }) throws -> Resource {
    let candidateFEL = try YlFELConfiguration.probe(context: context, streamIndex: streamIndex,
      maxPacketBytes: bufferBudget.inFlightPacketBytes, checkCancellation: checkCancellation,
      reserveBytes: { [bufferBudget] bytes in
        guard let scope = bufferBudget.bufferScope else { return nil }
        guard let token = scope.reserve(category: .compressedPackets, bytes: bytes) else {
          throw YlManagedBufferLedger.unsupported()
        }
        return token
      }, rewind: rewind)
    let candidateFormat = try candidateFEL?.baseFormat
      ?? makeFormatDescription(context: context, streamIndex: streamIndex)
    let candidateSoftware = try? YlSoftwareVideoConfiguration(context: context, streamIndex: streamIndex)
    try checkCancellation()
    let candidate = try makeResource(format: candidateFormat, felConfiguration: candidateFEL, softwareConfiguration: candidateSoftware)
    do { try checkCancellation(); return candidate }
    catch { candidate.dispose(); throw error }
  }
  func detach() -> Resource? {
    let old = resource
    resource = nil
    return old
  }
  @discardableResult
  func install(_ candidate: Resource?) -> Resource? {
    let old = resource
    hevcRandomAccess = YlHEVCRandomAccessGate()
    if let candidate {
      format = candidate.format
      profile8 = YlHDRVideoPolicy.requiresProfile8Output(format)
      felConfiguration = candidate.felConfiguration
      softwareConfiguration = candidate.softwareConfiguration
      vp9PacketGate = YlVP9Configuration.packetGate(for: candidate.format)
    }
    resource = candidate
    return old
  }
  func finishInput(generation packetGeneration: UInt64, managedPayload: YlManagedBufferLedger.Token? = nil, hasAudio: Bool,
                   compatibility: YlAppleCompatibility) {
    if let felDecoder = resource?.felDecoder {
      // EOS validation waits for both VT sessions and all composition callbacks.
      // Keep the drain in the tracked queue so completion cannot race it.
      submissions.submit { [weak self, felDecoder] in
        guard let self, let owner = self.outputRelay.backend,
              owner.isVideoDrainCurrent(generation: packetGeneration) else { return }
        felDecoder.drain(generation: packetGeneration)
      }
      return
    }
    if decoder is YlSoftwareVideoDecoder, let decoder {
      scheduleVideoDrain(decoder: decoder, generation: packetGeneration)
    } else if !compatibility.limitsVideoReservations {
      decoder?.flush()
    } else if !hasAudio {
      decoder?.drain()
    } else if let drainingDecoder = decoder {
      scheduleVideoDrain(decoder: drainingDecoder, generation: packetGeneration)
    }
  }

  func consume(packet: inout YLFPacketRef?, ownedPacket: YLFPacketRef,
                         generation packetGeneration: UInt64, managedPayload: YlManagedBufferLedger.Token? = nil, hasAudio: Bool,
                         compatibility: YlAppleCompatibility, shouldCancel: @escaping () -> Bool,
                         onSubmitted: () -> Void, onCancelled: () -> Void) -> Void? {
      guard let activeResource = resource else {
        ylf_packet_release(&packet)
        // A main-thread live-edge transition can retire the decoder while an
        // old demux packet is arriving. Its generation fence owns cancellation.
        if shouldCancel() { onCancelled(); return nil }
        outputRelay.backend?.setDemuxPumping(false)
        outputRelay.error(NativePlayerError(
          category: "internal",
          code: "internal.fallback_invariant",
          message: "The video decoder became unavailable."
        ))
        return nil
      }
      do {
        if let felDecoder = activeResource.felDecoder {
          guard try felDecoder.consume(packet: &packet, ownedPacket: ownedPacket,
            generation: packetGeneration, managedPayload: managedPayload,
            shouldCancel: shouldCancel) else {
            onCancelled()
            return nil
          }
          onSubmitted()
          return ()
        }
        guard let decoder = activeResource.decoder else {
          throw NativePlayerError(category: "internal", code: "internal.fallback_invariant",
            message: "The selected video decoder resource was invalid.")
        }
        guard try submit(packet: &packet, ownedPacket: ownedPacket, decoder: decoder,
          generation: packetGeneration, managedPayload: managedPayload, hasAudio: hasAudio,
          compatibility: compatibility, shouldCancel: shouldCancel,
          onSubmitted: onSubmitted,
          onCancelled: onCancelled,
          schedule: scheduleVideoDecode) != nil else { return nil }
      } catch let error as NativePlayerError {
        ylf_packet_release(&packet)
        outputRelay.backend?.setDemuxPumping(false)
        outputRelay.error(error)
        return nil
      } catch {
        ylf_packet_release(&packet)
        outputRelay.backend?.setDemuxPumping(false)
        outputRelay.error(NativePlayerError(
          category: "internal",
          code: "internal.fallback_invariant",
          message: "The video decoder buffer reservation failed.",
          diagnostic: YlAppleSafeDiagnostics.diagnostic(error)
        ))
        return nil
      }
    return ()
  }

  /// Nil preserves the cancelled-reservation early return: the caller must not
  /// schedule another demux turn. A non-nil Void means this packet turn completed.
  func submit(packet: inout YLFPacketRef?, ownedPacket: YLFPacketRef,
              decoder: any YlVideoDecoderResource, generation packetGeneration: UInt64,
              managedPayload: YlManagedBufferLedger.Token? = nil, hasAudio: Bool, compatibility: YlAppleCompatibility,
              shouldCancel: @escaping () -> Bool,
              onSubmitted: () -> Void, onCancelled: () -> Void,
              schedule: (CMSampleBuffer, UInt64, any YlVideoDecoderResource, YlVideoDecodeReservation) -> Void) throws -> Void? {
        let byteCount = ylf_packet_size(ownedPacket)
        // VT retains its proven visible-frame envelope. The bounded FFmpeg VP9
        // resource validates hidden/reference/superframes and every output format.
        if CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_VP9,
           !(decoder is YlSoftwareVideoDecoder) {
          guard let bytes = ylf_packet_data(ownedPacket),
                vp9PacketGate?.accepts(.init(start: bytes, count: byteCount)) == true else { throw ylVP9UnsupportedError() }
        }
        let managedPayload = managedPayload ?? bufferBudget.bufferScope?.reserve(category: .compressedPackets, bytes: byteCount)
        guard bufferBudget.bufferScope == nil || managedPayload != nil else { throw YlManagedBufferLedger.unsupported() }
        // Charge the sample before either the sample buffer or queue can own it.
        let reservation: YlVideoDecodeReservation?
        if compatibility.limitsVideoReservations || bufferBudget.bufferScope != nil {
          reservation = try !hasAudio
            ? decoder.reserve(byteCount: byteCount, shouldCancel: shouldCancel)
            : decoder.reserveSubmission(byteCount: byteCount, shouldCancel: shouldCancel)
        } else { reservation = nil }
        guard !compatibility.limitsVideoReservations || reservation != nil else {
          ylf_packet_release(&packet)
          onCancelled()
          return nil
        }
        reservation?.managedPayload = managedPayload
        var unmanagedSample: Unmanaged<CMSampleBuffer>?
        let sampleResult = ylf_create_video_sample_buffer(
          &packet,
          resource?.baseLayer ?? format,
          &unmanagedSample
        )
        if sampleResult == 0, let unmanagedSample {
          onSubmitted()
          guard let sample = try prepareHEVCSample(unmanagedSample.takeRetainedValue()) else {
            reservation?.release()
            return ()
          }
          // Bridge CMBlockBuffer takes the AVPacket without a copy. Transfer the
          // same token and bind it to actual sample lifetime, including any
          // delayed decoder retention beyond the output callback.
          if let managedPayload {
            ylRetainManagedPayload(managedPayload, in: sample)
          }
          if !compatibility.limitsVideoReservations || !hasAudio {
            decoder.decode(
              sample: sample, generation: packetGeneration, reservation: reservation
            )
          } else {
            schedule(sample, packetGeneration, decoder, reservation!)
          }
        } else {
          ylf_packet_release(&packet)
        }
    return ()
  }

  func scheduleVideoDecode(
    _ sample: CMSampleBuffer,
    generation packetGeneration: UInt64,
    decoder: any YlVideoDecoderResource,
    reservation: YlVideoDecodeReservation
  ) {
    submissions.submit { [weak self, decoder] in
      guard let self, let owner = self.outputRelay.backend else { return }
      do {
        guard try reservation.beginDecoding(shouldCancel: {
          owner.shouldCancelVideoTask(generation: packetGeneration)
        }) else { return }
        decoder.decode(sample: sample, generation: packetGeneration, reservation: reservation)
      } catch let error as NativePlayerError {
        if owner.shouldReportVideoFailure(generation: packetGeneration) { self.outputRelay.error(error) }
      } catch {
        if owner.shouldReportVideoFailure(generation: packetGeneration) {
          self.outputRelay.error(NativePlayerError(
            category: "internal", code: "internal.fallback_invariant",
            message: "The video decoder buffer reservation failed.",
            diagnostic: YlAppleSafeDiagnostics.diagnostic(error)
          ))
        }
      }
    }
  }

  private func prepareHEVCSample(_ sample: CMSampleBuffer) throws -> CMSampleBuffer? {
    let base = resource?.baseLayer
    func unfiltered() throws -> CMSampleBuffer {
      guard base == nil else { throw YlDolbyHEVCFraming.invalidBaseLayer }
      return sample
    }
    guard CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_HEVC,
          let block = CMSampleBufferGetDataBuffer(sample) else { return try unfiltered() }
    var lengthBytes: Int32 = 0
    guard CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: 0,
      parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: nil,
      nalUnitHeaderLengthOut: &lengthBytes) == noErr else { return try unfiltered() }
    var pointer: UnsafeMutablePointer<Int8>?
    var contiguous = 0
    var total = 0
    // The bridge transfers one contiguous AVPacket block; do not copy payloads
    // or allocate an unaccounted media buffer if another producer differs.
    guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: &contiguous,
      totalLengthOut: &total, dataPointerOut: &pointer) == noErr,
      contiguous == total, let pointer else { return try unfiltered() }
    let bytes = UnsafeRawBufferPointer(start: pointer, count: total)
    guard !hevcRandomAccess.shouldDiscard(bytes, nalLengthBytes: Int(lengthBytes)) else { return nil }
    if let base {
      return try YlDolbyHEVCFraming.baseLayerSample(sample, block: block, format: base,
        bytes: bytes, lengthBytes: Int(lengthBytes))
    }
    guard profile8 else { return sample }
    return YlDolbyHEVCFraming.normalize(sample, block: block, format: format,
      bytes: bytes, lengthBytes: Int(lengthBytes))
  }

  func scheduleVideoDrain(
    decoder: any YlVideoDecoderResource,
    generation packetGeneration: UInt64
  ) {
    submissions.submit { [weak self, decoder] in
      guard let self, let owner = self.outputRelay.backend,
            owner.isVideoDrainCurrent(generation: packetGeneration) else { return }
      decoder.drain()
    }
  }

  deinit { resource?.dispose() }

  func cancelVideoSubmissions() {
    submissions.cancelPending()
    submissions.waitUntilIdle()
  }

}

/// Some hev1 muxers put the next GOP's identical VPS/SPS/PPS after the
/// current picture's RPU. VideoToolbox rejects that picture as bad data.
/// Only remove a complete, byte-identical suffix at a verified NAL boundary.
enum YlDolbyHEVCFraming {
  static func pictureLength(_ bytes: UnsafeRawBufferPointer, lengthBytes: Int,
                            matches: (Int, UnsafeRawBufferPointer) -> Bool) -> Int? {
    guard (1...4).contains(lengthBytes) else { return nil }
    var offset = 0, pictureEnd = 0, matched = 0
    var hasPicture = false
    while offset < bytes.count {
      guard bytes.count - offset >= lengthBytes else { return nil }
      var size = 0
      for _ in 0..<lengthBytes { size = size * 256 + Int(bytes[offset]); offset += 1 }
      guard size >= 2, size <= bytes.count - offset else { return nil }
      let type = Int((bytes[offset] >> 1) & 63)
      let end = offset + size
      if pictureEnd != 0 {
        guard matched < 3, type == 32 + matched,
              matches(matched, UnsafeRawBufferPointer(rebasing: bytes[offset..<end])) else { return nil }
        matched += 1
      } else if type < 32 {
        hasPicture = true
      } else if type == 62 && hasPicture {
        pictureEnd = end
      }
      offset = end
    }
    return matched == 3 ? pictureEnd : nil
  }

  static var invalidBaseLayer: NativePlayerError {
    NativePlayerError(category: "decoderUnsupported", code: "decoder.dolby_vision_unsupported",
      message: "This Dolby Vision sample cannot safely be played as HDR.",
      diagnostic: "stage=profile8BaseLayer")
  }

  // Never rewrite the source packet. Remove type 62 only at NAL boundaries,
  // including an RPU before a suffix SEI. Keep slices, HDR SEI and timing.
  static func baseLayerRanges(_ bytes: UnsafeRawBufferPointer, lengthBytes: Int) -> [Range<Int>]? {
    guard (1...4).contains(lengthBytes) else { return nil }
    var offset = 0, start = 0
    var ranges: [Range<Int>] = []
    var picture = false
    while offset < bytes.count {
      let header = offset
      guard bytes.count - offset >= lengthBytes else { return nil }
      var size = 0
      for _ in 0..<lengthBytes { size = size * 256 + Int(bytes[offset]); offset += 1 }
      guard size >= 2, size <= bytes.count - offset,
            bytes[offset] & 0x81 == 0, bytes[offset + 1] & 0xf8 == 0,
            bytes[offset + 1] & 7 != 0 else { return nil }
      let type = (bytes[offset] >> 1) & 63
      if type < 32 { picture = true }
      if type == 63 { return nil } // Enhancement layer is never eligible.
      if type == 62 {
        guard ranges.count < 8 else { return nil }
        if start < header { ranges.append(start..<header) }
        start = offset + size
      }
      offset += size
    }
    guard picture else { return nil }
    if start < offset { ranges.append(start..<offset) }
    return ranges
  }

  static func baseLayerSample(_ sample: CMSampleBuffer, block: CMBlockBuffer,
                              format: CMVideoFormatDescription, bytes: UnsafeRawBufferPointer,
                              lengthBytes: Int) throws -> CMSampleBuffer {
    let end = pictureEnd(bytes, lengthBytes: lengthBytes, format: format) ?? bytes.count
    guard let ranges = baseLayerRanges(UnsafeRawBufferPointer(rebasing: bytes[..<end]),
      lengthBytes: lengthBytes), let result = referencing(sample, block: block, format: format,
        ranges: ranges) else { throw invalidBaseLayer }
    return result
  }

  private static func pictureEnd(_ bytes: UnsafeRawBufferPointer, lengthBytes: Int,
                                 format: CMVideoFormatDescription) -> Int? {
    pictureLength(bytes, lengthBytes: lengthBytes, matches: { index, nal in
      var parameter: UnsafePointer<UInt8>?
      var count = 0
      guard CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: index,
        parameterSetPointerOut: &parameter, parameterSetSizeOut: &count, parameterSetCountOut: nil,
        nalUnitHeaderLengthOut: nil) == noErr, let parameter, count == nal.count else { return false }
      return nal.elementsEqual(UnsafeBufferPointer(start: parameter, count: count))
    })
  }

  static func normalize(_ sample: CMSampleBuffer, block: CMBlockBuffer, format: CMVideoFormatDescription,
                        bytes: UnsafeRawBufferPointer, lengthBytes: Int) -> CMSampleBuffer {
    guard let end = pictureEnd(bytes, lengthBytes: lengthBytes, format: format) else { return sample }
    return referencing(sample, block: block, format: format, ranges: [0..<end]) ?? sample
  }

  private static func referencing(_ sample: CMSampleBuffer, block: CMBlockBuffer,
                                  format: CMVideoFormatDescription, ranges: [Range<Int>]) -> CMSampleBuffer? {
    // Keep the original AVPacket alive through a block reference, without
    // copying the picture or allocating another compressed payload.
    var reference: CMBlockBuffer?
    var timing = CMSampleTimingInfo()
    var result: CMSampleBuffer?
    guard let first = ranges.first,
      CMBlockBufferCreateWithBufferReference(allocator: kCFAllocatorDefault, referenceBuffer: block,
        offsetToData: first.lowerBound, dataLength: first.count, flags: 0,
        blockBufferOut: &reference) == noErr, let reference else { return nil }
    for range in ranges.dropFirst() {
      guard CMBlockBufferAppendBufferReference(reference, targetBBuf: block, offsetToData: range.lowerBound,
        dataLength: range.count, flags: 0) == noErr else { return nil }
    }
    var size = CMBlockBufferGetDataLength(reference)
    guard CMSampleBufferGetSampleTimingInfo(sample, at: 0, timingInfoOut: &timing) == noErr,
      CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: reference, formatDescription: format,
        sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
        sampleSizeArray: &size, sampleBufferOut: &result) == noErr, let result else { return nil }
    if let source = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[String: Any]],
       let values = source.first,
       let target = CMSampleBufferGetSampleAttachmentsArray(result, createIfNecessary: true) as? [NSMutableDictionary] {
      target.first?.addEntries(from: values)
    }
    return result
  }
}

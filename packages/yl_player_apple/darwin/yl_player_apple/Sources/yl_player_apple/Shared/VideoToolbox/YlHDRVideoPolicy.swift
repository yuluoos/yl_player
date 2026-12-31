import CoreMedia
import CoreVideo
import Foundation

/// Choose precision from the decoded content, never from an app's display name.
enum YlHDRVideoPolicy {
  static func requiresProfile8Output(_ format: CMVideoFormatDescription) -> Bool {
    let atoms = CMFormatDescriptionGetExtension(format,
      extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any]
    return CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_HEVC && atoms?["dvvC"] != nil
  }

  static let baseLayerPreference = "YlPlayer.UseDolbyVision8BaseLayer"

  static func baseLayerTransfer(_ record: Data) -> String? {
    // Major/minor 1.0, profile 8, valid level, RPU + BL only and no
    // compressed metadata. This is the normalized record from our bridge.
    guard record.count == 24, record[0] == 1, record[1] == 0, record[2] == 16,
          (1...13).contains(record[3] >> 3), record[3] & 7 == 5,
          record.dropFirst(5).allSatisfy({ $0 == 0 }) else { return nil }
    switch record[4] {
    case 0x10: return kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String
    case 0x40: return kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String
    default: return nil
    }
  }

  // The bridge validates the source configuration and synthesizes dvvC.
  // Only replace the decoder's description. Keep the original for reopens.
  static func compatibleBaseLayer(_ format: CMVideoFormatDescription) -> CMVideoFormatDescription? {
    let atomsKey = kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String
    guard requiresProfile8Output(format),
          var extensions = CMFormatDescriptionGetExtensions(format) as? [String: Any],
          var atoms = extensions[atomsKey] as? [String: Any],
          atoms["dvcC"] == nil, let config = atoms.removeValue(forKey: "dvvC") as? Data,
          let expectedTransfer = baseLayerTransfer(config),
          let hvcc = atoms["hvcC"] as? Data, hvcc.count >= 23,
          hvcc[16] & 3 == 1, hvcc[17] & 7 == 2, hvcc[18] & 7 == 2,
          extensions[kCMFormatDescriptionExtension_FullRangeVideo as String] as? Bool != true,
          extensions[kCMFormatDescriptionExtension_ColorPrimaries as String] as? String ==
            kCMFormatDescriptionColorPrimaries_ITU_R_2020 as String,
          extensions[kCMFormatDescriptionExtension_YCbCrMatrix as String] as? String ==
            kCMFormatDescriptionYCbCrMatrix_ITU_R_2020 as String,
          let transfer = extensions[kCMFormatDescriptionExtension_TransferFunction as String] as? String,
          transfer == expectedTransfer else { return nil }
    extensions[atomsKey] = atoms
    let size = CMVideoFormatDescriptionGetDimensions(format)
    var base: CMVideoFormatDescription?
    guard CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault, codecType: kCMVideoCodecType_HEVC,
      width: size.width, height: size.height, extensions: extensions as CFDictionary,
      formatDescriptionOut: &base) == noErr, let base, !requiresProfile8Output(base),
      pixelFormat(for: base) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange else { return nil }
    return base
  }

  static func preservesProfile8(_ frame: CVPixelBuffer) -> Bool {
    guard CVPixelBufferGetPixelFormatType(frame) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
          let rpu = CVBufferCopyAttachment(frame, "DolbyVisionRPUData" as CFString, nil) as? Data
    else { return false }
    return !rpu.isEmpty
  }

  static func isHDR(_ format: CMVideoFormatDescription) -> Bool {
    if CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_DolbyVisionHEVC { return true }
    let transfer = CMFormatDescriptionGetExtension(format,
      extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String
    return transfer == kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String
      || transfer == kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String
  }

  static func pixelFormat(for format: CMVideoFormatDescription) -> OSType {
    guard isHDR(format) else { return kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange }
    let fullRange = CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_DolbyVisionHEVC
      || (CMFormatDescriptionGetExtension(format,
        extensionKey: kCMFormatDescriptionExtension_FullRangeVideo) as? Bool == true)
    return fullRange ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
      : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
  }
}

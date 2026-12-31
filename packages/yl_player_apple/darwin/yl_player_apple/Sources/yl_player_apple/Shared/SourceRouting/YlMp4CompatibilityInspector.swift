import yl_player_media_core
import Foundation
import YlFFmpegBridge

/// Establishes codec incompatibility before AVPlayer commits a silent/frameless
/// MP4. Failure to inspect does not remove a source's existing native route.
enum YlMp4CompatibilityInspector {
  /// Older AVFoundation cannot honor an inspected MP4/MOV MIME override. Use
  /// owned samples for mismatched names, retaining codec validation at prepare.
  static func needsOwnedMIMEFallback(_ source: YlAppleSourceDescriptor,
    supportsMIMEOverride: Bool) -> Bool {
    guard !supportsMIMEOverride, let url = source.url,
          [YlSourceFormat.mp4, .mov].contains(source.formatHint) else { return false }
    let names = source.formatHint == .mov ? ["mov", "qt"] : ["mp4", "m4v", "m4a"]
    return !names.contains(url.pathExtension.lowercased())
  }

  static func requiresFallback(_ source: YlAppleSourceDescriptor,
    configuration: YlNetworkConfiguration, token: YlOpenCancellationToken) throws -> Bool {
    guard let url = source.url,
          [YlSourceFormat.mp4, .mov].contains(YlEngineRouter.resolvedFormat(source, url: url)) else { return false }
    try token.throwIfCancelled()
    let supportsMIMEOverride: Bool
    if #available(macOS 14.0, iOS 17.0, *) { supportsMIMEOverride = true }
    else { supportsMIMEOverride = false }
    if needsOwnedMIMEFallback(source, supportsMIMEOverride: supportsMIMEOverride) { return true }
    let recipe: YlFallbackSourceRecipe
    if url.isFileURL { recipe = .local(path: url.path, container: .mp4) }
    else {
      recipe = .network(request: .init(url: url, headers: source.headers,
        credentials: source.credentials, credentialContext: source.credentialContext,
        configuration: source.networkConfiguration.map(YlNetworkConfiguration.init(options:)) ?? configuration,
        mode: .randomAccessVOD, bufferScope: source.bufferScope), container: .mp4)
    }
    do {
      let media = try YlOpenedMedia(recipe: recipe, networkBufferBytes: 512 * 1024,
        onSourceCreated: { bytes in token.onCancel { bytes.cancel() } })
      defer { media.close() }
      try token.throwIfCancelled()
      guard let context = media.context else { return false }
      if ylf_mp4_requires_fallback(context) { return true }
      #if os(macOS)
      // Headerless hvc1 normally stays on AVPlayer. Inspect the selected track
      // on the existing handle, without opening a second network connection.
      if !source.isLive, !source.airPlay, source.drm == nil,
         UserDefaults.standard.bool(forKey: YlHDRVideoPolicy.baseLayerPreference) {
        for index in 0..<media.info.stream_count {
          var stream = YLFStreamInfo()
          guard ylf_copy_stream_info(context, index, &stream) == 0,
                Int(stream.kind) == YLFStreamVideo else { continue }
          guard Int(stream.codec) == YLFCodecHEVC, ylf_stream_dolby_vision_profile(context, stream.index) == 8,
                let format = try? YlVideoToolboxDecoder.makeFormatDescription(context: context,
                  streamIndex: stream.index) else { return false }
          return YlHDRVideoPolicy.compatibleBaseLayer(format) != nil
        }
      }
      #endif
      return false
    } catch {
      try token.throwIfCancelled()
      return false
    }
  }
}

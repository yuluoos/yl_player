import Foundation
#if os(macOS)
import Security
#endif
import YlFFmpegBridge

/// Exact measurement identity; frame rate is a positive rational, dimensions are pixels.
/// Build/OS/model changes require new evidence, never nearest-profile matching.
struct YlSoftwareDecodeKey: Hashable, Codable {
  let model: String; let osBuild: String; let decoderBuild: String
  let codec: Int32; let profile: Int32; let bitDepth: Int; let chroma: Int
  let width: Int; let height: Int; let fpsNumerator: Int; let fpsDenominator: Int
  let threads: Int; let outputPixelFormat: UInt32
}

/// All sizes are owned bytes, counts are frames, time values are nanoseconds.
struct YlSoftwareDecodeLimits: Codable, Equatable {
  let maxOwnedBytes: Int; let maxFrames: Int; let maxPacketBytes: Int
  let windowNs: UInt64; let maxCpuNs: UInt64; let maxDecodeWallNs: UInt64
}

/// Internal measured allowlist. Production starts empty; tests inject synthetic records.
struct YlSoftwareDecodeAdmission {
  let entries: [YlSoftwareDecodeKey: YlSoftwareDecodeLimits]
  init(entries: [YlSoftwareDecodeKey: YlSoftwareDecodeLimits] = [:]) { self.entries = entries }

  // A profile is an application publisher's release resource. Never consult
  // preferences, environment variables or a path supplied by a media source.
  static let production: Self = {
    #if os(macOS)
    let app = Bundle.main
    guard let url = app.url(forResource: "yl-player-qualified-av1", withExtension: "json") else { return .init() }
    var code: SecStaticCode?
    guard SecStaticCodeCreateWithPath(app.bundleURL as CFURL, [], &code) == errSecSuccess,
          let code, SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), nil) == errSecSuccess,
          let data = try? Data(contentsOf: url) else { return .init() }
    return Self(qualifiedProfile: data)
    #elseif os(iOS) && !targetEnvironment(simulator)
    // iOS seals this publisher-supplied resource in the application bundle.
    guard let url = Bundle.main.url(forResource: "yl-player-qualified-mpeg2", withExtension: "json"),
          let data = try? Data(contentsOf: url) else { return .init() }
    return Self(qualifiedProfile: data)
    #else
    return .init()
    #endif
  }()

  private struct Profile: Decodable {
    let schemaVersion: Int
    let key: YlSoftwareDecodeKey
    let limits: YlSoftwareDecodeLimits
    let baselineSHA256: String
    let verificationSHA256: String
  }

  init(qualifiedProfile data: Data) {
    #if os(macOS)
    let codec = YLFCodecAV1
    #else
    let codec = YLFCodecMPEG2Video
    #endif
    guard let profile = try? JSONDecoder().decode(Profile.self, from: data), profile.schemaVersion == 1,
          Int(profile.key.codec) == codec, profile.baselineSHA256 != profile.verificationSHA256,
          [profile.baselineSHA256, profile.verificationSHA256].allSatisfy({
            $0.utf8.count == 64 && $0.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
          }) else { self.init(); return }
    self.init(entries: [profile.key: profile.limits])
  }
  func limits(for key: YlSoftwareDecodeKey) -> YlSoftwareDecodeLimits? {
    guard key.isValid, let limits = entries[key], limits.isValid else { return nil }
    return limits
  }
}

private extension YlSoftwareDecodeKey {
  var isValid: Bool {
    guard !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      !osBuild.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      !decoderBuild.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      codec > 0, profile >= 0, [8, 10, 12].contains(bitDepth),
      [400, 420, 422, 444].contains(chroma), width > 0, height > 0,
      fpsNumerator > 0, fpsDenominator > 0, threads > 0, outputPixelFormat > 0
    else { return false }
    let pixels = width.multipliedReportingOverflow(by: height)
    let bytes = pixels.partialValue.multipliedReportingOverflow(by: 8)
    return !pixels.overflow && !bytes.overflow
  }
}

extension YlSoftwareDecodeLimits {
  var isValid: Bool {
    maxOwnedBytes > 0 && maxFrames > 0 && maxPacketBytes > 0
      && maxPacketBytes <= maxOwnedBytes && windowNs > 0
      && maxCpuNs > 0 && maxDecodeWallNs > 0
  }
}

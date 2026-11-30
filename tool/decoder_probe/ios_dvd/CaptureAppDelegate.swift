// Isolated qualification host only. The public runner uses GeneratedPluginRegistrant.
import Flutter
import UIKit
import integration_test
import yl_player_media_core
import yl_player_media_delivery
@testable import yl_player_apple

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    let registry = engineBridge.pluginRegistry
    IntegrationTestPlugin.register(with: registry.registrar(forPlugin: "IntegrationTestPlugin")!)
    YlPlayerMediaCorePlugin.register(with: registry.registrar(forPlugin: "YlPlayerMediaCorePlugin")!)
    YlPlayerMediaDeliveryPlugin.register(with: registry.registrar(forPlugin: "YlPlayerMediaDeliveryPlugin")!)
    UIApplication.shared.isIdleTimerDisabled = true
    let phase = ProcessInfo.processInfo.environment["DVD_PHASE"] ?? "baseline"
    let pool = YlSoftwareDecodePool(measuring: true)
    let run = UUID().uuidString
    print("DVD_SESSION", phase, run)
    let apple = registry.registrar(forPlugin: "YlPlayerApplePlugin")!
    YlPlayerApplePlugin.register(with: apple, useFlutterTexture: false) { services in
      guard let id = YlSoftwareDecodeIdentity.current else { fatalError("missing decoder identity") }
      let key = YlSoftwareDecodeKey(model: id.model, osBuild: id.osBuild, decoderBuild: id.decoderBuild,
        codec: 13, profile: 4, bitDepth: 8, chroma: 420, width: 352, height: 240,
        fpsNumerator: 30000, fpsDenominator: 1001, threads: 2,
        outputPixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
      let trial = YlSoftwareDecodeLimits(maxOwnedBytes: 33554432, maxFrames: 64, maxPacketBytes: 1048576,
        windowNs: 1000000000, maxCpuNs: 1000000000, maxDecodeWallNs: 34000000)
      let limits = phase == "baseline" ? trial : try! JSONDecoder().decode(YlSoftwareDecodeLimits.self,
        from: Data(ProcessInfo.processInfo.environment["DVD_LIMITS"]!.utf8))
      print("DVD_KEY", String(data: try! JSONEncoder().encode(key), encoding: .utf8)!)
      print("DVD_LIMITS", String(data: try! JSONEncoder().encode(limits), encoding: .utf8)!)
      services.softwareDecodeServices.pool = pool
      services.softwareDecodeServices.admission = .init(entries: [key: limits])
    }
    Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
      let m = pool.measured!
      print("DVD_SAMPLE", DispatchTime.now().uptimeNanoseconds, m.decodedFrames, m.maxOwnedBytes,
        m.maxFrames, m.maxPacketBytes, m.maxCpuNs, m.maxDecodeWallNs,
        ProcessInfo.processInfo.thermalState.rawValue, ProcessInfo.processInfo.isLowPowerModeEnabled)
      fflush(stdout)
    }
  }
}

import yl_player_media_core
#if os(iOS)
import Flutter
import UIKit
#elseif os(macOS)
import Cocoa
import FlutterMacOS
#endif

public final class YlPlayerApplePlugin: NSObject, FlutterPlugin {
  private let registry: YlApplePlayerRegistry
  private let hostMessenger: FlutterBinaryMessenger
  private init(registry: YlApplePlayerRegistry, hostMessenger: FlutterBinaryMessenger) {
    self.registry = registry
    self.hostMessenger = hostMessenger
    super.init()
  }

  public static func register(with registrar: FlutterPluginRegistrar) {
    register(with: registrar, useFlutterTexture: false)
  }

  /// Use Flutter composition for ordinary video on a dedicated external-display
  /// engine (for example CarPlay). This avoids UIKit platform-view composition
  /// using the phone screen's scale for an external screen. Texture output uses
  /// Flutter's SDR pipeline; protected FairPlay output remains a secure view.
  /// Configure once at registration, before creating any players on this engine.
  public static func register(with registrar: FlutterPluginRegistrar, useFlutterTexture: Bool) {
    register(with: registrar, useFlutterTexture: useFlutterTexture, configureServices: { _ in })
  }

  /// Internal host composition seam. Public registration always uses production admission.
  static func register(with registrar: FlutterPluginRegistrar, useFlutterTexture: Bool,
      configureServices: @escaping (inout YlPlatformServices) -> Void) {
    #if os(iOS)
    let messenger = registrar.messenger()
    let hostMessenger = messenger
    let lifecycle = YlIosLifecycle()
    let nativeViews = YlIosVideoViewFactory()
    registrar.register(nativeViews, withId: YlIosVideoViewFactory.viewType)
    let services: (ApplePlayerOptionsMessage) throws -> YlPlatformServices = { [weak registrar] _ in
      guard let registrar else { throw YlAppleFailureMapper.invalid("player.detached") }
      // appManaged must not mutate application-owned AVAudioSession state.
      return YlIosPlatformAdapter.makeServices(textures: registrar.textures(), activateAudioSession: {}, nativeViews: useFlutterTexture ? nil : nativeViews)
    }
    #else
    let messenger = registrar.messenger
    let hostMessenger = YlMacosHostMessenger(messenger)
    let lifecycle = YlMacosLifecycle()
    if let title = Bundle.main.object(forInfoDictionaryKey: "YlPlayerProfile8MenuTitle") as? String,
       !title.isEmpty {
      DispatchQueue.main.async {
        if let menu = NSApp.mainMenu?.items.first?.submenu {
          YlProfile8PlaybackMenu.shared.install(in: menu, title: title)
        }
      }
    }
    let nativeViews = YlMacosVideoViewFactory()
    registrar.register(nativeViews, withId: YlMacosVideoViewFactory.viewType)
    let services: (ApplePlayerOptionsMessage) throws -> YlPlatformServices = { [weak registrar] _ in
      guard let registrar else { throw YlAppleFailureMapper.invalid("player.detached") }
      return YlMacosPlatformAdapter.makeServices(textures: registrar.textures,
        displayView: registrar.view, activateAudioSession: {}, nativeViews: useFlutterTexture ? nil : nativeViews)
    }
    #endif
    #if DEBUG && YL_BOUND_AV
    YlBoundFlutterProbe.register(messenger: messenger)
    #endif
    let airPlay = YlAirPlayChannels(messenger: hostMessenger)
    let delivery = YlMediaDeliveryChannels(messenger: hostMessenger)
    registrar.register(airPlay.picker, withId: YlAirPlayRoutePickerFactory.viewType)
    let protectedViews = YlFairPlayViewRegistry()
    registrar.register(YlFairPlayViewFactory(registry: protectedViews), withId: YlFairPlayViewFactory.viewType)
    let engineIdentity = ObjectIdentifier(messenger as AnyObject)
    let registry = YlApplePlayerRegistry(makeServices: { options in
      var result = try services(options)
      configureServices(&result)
      result.mediaDeliveryService = { try YlMediaDeliveryRegistry.service(for: engineIdentity) }
      return result
    },
      makeCallbacks: { makeCallbacks(messenger: messenger, suffix: $0) },
      installHost: { suffix, host in
        ApplePlayerHostApiSetup.setUp(binaryMessenger: hostMessenger, api: host, messageChannelSuffix: suffix)
        airPlay.install(suffix: suffix, host: host as? YlApplePlayerHost)
        delivery.install(suffix: suffix, host: host as? YlApplePlayerHost)
      }, lifecycle: lifecycle, makeDrmBridge: { id, suffix in
        let bridge = YlFairPlayBridge(playerId: id, views: protectedViews,
          callbacks: AppleDrmFlutterApi(binaryMessenger: YlApplePlatformMessenger(messenger), messageChannelSuffix: suffix))
        AppleDrmHostApiSetup.setUp(binaryMessenger: hostMessenger, api: bridge, messageChannelSuffix: suffix)
        return bridge
      }, uninstallDrm: { suffix in
        AppleDrmHostApiSetup.setUp(binaryMessenger: hostMessenger, api: nil, messageChannelSuffix: suffix)
      })
    ApplePlayerFactoryHostApiSetup.setUp(binaryMessenger: hostMessenger, api: registry)
    registrar.publish(YlPlayerApplePlugin(registry: registry, hostMessenger: hostMessenger))
  }

  static func makeCallbacks(messenger: FlutterBinaryMessenger, suffix: String) -> ApplePlayerFlutterApi {
    ApplePlayerFlutterApi(binaryMessenger: YlApplePlatformMessenger(messenger), messageChannelSuffix: suffix)
  }

  /// Opt in only for an application-owned external playback session (for example
  /// CarPlay). Call on the platform thread, use an isolated engine, configure the
  /// app's audio session/background mode, and revoke on disconnect or stop.
  /// This does not acquire an audio session or ignore audio interruptions.
  public func setExternalPlaybackActive(_ active: Bool) {
    precondition(Thread.isMainThread)
    registry.setExternalPlaybackActive(active)
  }

  public func detachFromEngine(for registrar: FlutterPluginRegistrar) {
    registry.detach()
    ApplePlayerFactoryHostApiSetup.setUp(binaryMessenger: hostMessenger, api: nil)
  }
}

/// Pigeon's nonisolated async FlutterApi methods can leave MainActor before
/// reaching send(onChannel:). Marshal at the binary boundary, after encoding,
/// so every callback uses Flutter's platform thread without editing generated code.
/// The host's acknowledged FIFO continues to control ordering and backpressure.
private final class YlApplePlatformMessenger: NSObject, FlutterBinaryMessenger {
  private let messenger: FlutterBinaryMessenger
  init(_ messenger: FlutterBinaryMessenger) { self.messenger = messenger }

  func send(onChannel channel: String, message: Data?) {
    onPlatformThread { [messenger] in
      messenger.send(onChannel: channel, message: message)
    }
  }

  func send(onChannel channel: String, message: Data?, binaryReply: FlutterBinaryReply?) {
    onPlatformThread { [messenger] in
      messenger.send(onChannel: channel, message: message, binaryReply: binaryReply)
    }
  }

  private func onPlatformThread(_ send: @escaping () -> Void) {
    if Thread.isMainThread { send() }
    else { DispatchQueue.main.async(execute: send) }
  }

  // Only outbound FlutterApi channels use this adapter. Host channel registration
  // uses a separate messenger; this adapter does not manage host connections.
  func setMessageHandlerOnChannel(_ channel: String,
      binaryMessageHandler handler: FlutterBinaryMessageHandler?) -> FlutterBinaryMessengerConnection {
    messenger.setMessageHandlerOnChannel(channel, binaryMessageHandler: handler)
  }

  func cleanUpConnection(_ connection: FlutterBinaryMessengerConnection) {
    messenger.cleanUpConnection(connection)
  }
}

#if os(macOS)
/// Generated setUp(api: nil) creates fresh channels without their original
/// connection IDs. macOS's nil-handler registration retains an engine record.
/// Keep IDs across setup calls so disposal removes only our own registrations.
/// These Pigeon host APIs use the platform thread and no background task queue.
private final class YlMacosHostMessenger: NSObject, FlutterBinaryMessenger {
  private let messenger: FlutterBinaryMessenger
  private var connections: [String: FlutterBinaryMessengerConnection] = [:]

  init(_ messenger: FlutterBinaryMessenger) { self.messenger = messenger }

  func send(onChannel channel: String, message: Data?) {
    messenger.send(onChannel: channel, message: message)
  }

  func send(onChannel channel: String, message: Data?, binaryReply: FlutterBinaryReply?) {
    messenger.send(onChannel: channel, message: message, binaryReply: binaryReply)
  }

  func setMessageHandlerOnChannel(_ channel: String,
      binaryMessageHandler handler: FlutterBinaryMessageHandler?) -> FlutterBinaryMessengerConnection {
    if let handler {
      let connection = messenger.setMessageHandlerOnChannel(channel, binaryMessageHandler: handler)
      connections[channel] = connection
      return connection
    }
    if let connection = connections.removeValue(forKey: channel) {
      messenger.cleanUpConnection(connection)
    }
    return 0
  }

  func cleanUpConnection(_ connection: FlutterBinaryMessengerConnection) {
    connections = connections.filter { $0.value != connection }
    messenger.cleanUpConnection(connection)
  }
}
#endif

#if os(macOS)
/// The host supplies the localized text and explicitly opts into the menu.
/// A second engine must not duplicate the command or reset a user's choice.
@MainActor
final class YlProfile8PlaybackMenu: NSObject {
  static let shared = YlProfile8PlaybackMenu()
  private let defaults: UserDefaults

  init(defaults: UserDefaults = .standard) { self.defaults = defaults }

  func install(in menu: NSMenu, title: String) {
    let action = #selector(toggle(_:))
    guard !menu.items.contains(where: { $0.action == action && $0.target === self }) else { return }
    let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
    item.target = self
    item.state = defaults.bool(forKey: YlHDRVideoPolicy.baseLayerPreference) ? .on : .off
    menu.insertItem(item, at: min(1, menu.numberOfItems))
  }

  @objc func toggle(_ item: NSMenuItem) {
    let enabled = item.state != .on
    defaults.set(enabled, forKey: YlHDRVideoPolicy.baseLayerPreference)
    item.state = enabled ? .on : .off
  }
}
#endif

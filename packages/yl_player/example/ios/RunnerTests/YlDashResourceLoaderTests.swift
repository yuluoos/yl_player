@testable import yl_player_media_core
@testable import yl_player_apple
import AVFoundation
import CoreImage
import Network
import OSLog
import XCTest
#if os(iOS)
import UIKit
#endif

private final class DashLoaderProtocol: URLProtocol {
  static let lock = NSLock()
  static var handler: ((DashLoaderProtocol) -> Void)?
  static var requests: [URLRequest] = []
  static func configuration(_ handler: @escaping (DashLoaderProtocol) -> Void) -> URLSessionConfiguration {
    lock.lock(); self.handler = handler; requests = []; lock.unlock()
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [DashLoaderProtocol.self]
    return config
  }
  static var captured: [URLRequest] { lock.lock(); defer { lock.unlock() }; return requests }
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    Self.lock.lock(); Self.requests.append(request); let handler = Self.handler; Self.lock.unlock()
    handler?(self)
  }
  override func stopLoading() {}
  func respond(_ data: Data, status: Int = 200, headers: [String: String] = [:], finalURL: URL? = nil, finish: Bool = true) {
    client?.urlProtocol(self, didReceive: HTTPURLResponse(url: finalURL ?? request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: data)
    if finish { client?.urlProtocolDidFinishLoading(self) }
  }
}

private final class DashLoadingRequest: YlHlsLoadingRequest {
  let url: URL
  var requestedOffset: Int64 = 0
  var currentOffset: Int64 = 0
  var requestedLength = 0
  var requestsAllDataToEnd = true
  var received = Data()
  var error: NativePlayerError?
  var contentType: String?
  var contentLength: Int64 = 0
  var rangeSupported = false
  var finishCount = 0
  var finished: XCTestExpectation?
  var redirectRequest: URLRequest?
  init(_ url: URL) { self.url = url }
  func setContentInformation(contentType: String?, contentLength: Int64, byteRangeAccessSupported: Bool) {
    self.contentType = contentType; self.contentLength = contentLength; rangeSupported = byteRangeAccessSupported
  }
  func redirect(to request: URLRequest) { redirectRequest = request }
  func respond(with data: Data) { received.append(data) }
  func finishLoading() { finishCount += 1; finished?.fulfill() }
  func finishLoading(with error: NativePlayerError) { self.error = error; finishLoading() }
}

// Experimental policy for the owned 320/640 fixture only. No production hook.
private enum AbrDiagnosticRecoveryEligibility {
  static func permitsPolicy(peakBitRate: Double, maximumResolution: CGSize, fixedTrackId: String?) -> Bool {
    peakBitRate == 0 && maximumResolution == .zero && fixedTrackId == nil
  }
}

private struct AbrDiagnosticRecoveryPolicy {
  struct Sample {
    let time: Double, generation: Int, allowed: Bool, width: Int
    let position: Double, remaining: Double, bufferAhead: Double
    let bytes: Int64, transfer: Double, requests: Int, overdue: Int
    var intentRevision: UInt64 = 0
    var credentialRevision: UInt64 = 0
  }
  struct Ticket { let id: UUID, generation: Int, attempt: Int, due: Double; let intentRevision: UInt64; let credentialRevision: UInt64 }
  private(set) var attempts = 0
  private(set) var decision: [String: Any] = [:]
  private var generation: Int?
  private var intentRevision: UInt64?
  private var credentialRevision: UInt64?
  private var sawHigh = false
  private var anchor: Sample?
  private var windows = 0
  private var last: Sample?
  private var pending: Ticket?
  private var inFlight: Ticket?
  static func contiguousAhead(position: Double, ranges: [(Double, Double)]) -> Double {
    guard position.isFinite, position >= 0 else { return 0 }
    var end = position
    for range in ranges.filter({ $0.0.isFinite && $0.1.isFinite && $0.1 >= $0.0 }).sorted(by: { $0.0 < $1.0 }) {
      if range.1 < position { continue }
      if range.0 > end { break }
      end = max(end, range.1)
    }
    return max(0, end - position)
  }
  mutating func invalidateIntent() {
    pending = nil; inFlight = nil; anchor = nil; windows = 0; last = nil
  }
  private func eligible(_ s: Sample) -> Bool {
    s.allowed && s.time.isFinite && s.position.isFinite && s.remaining.isFinite &&
      s.bufferAhead.isFinite && s.transfer.isFinite && s.time >= 0 && s.position >= 0 &&
      s.transfer >= 0 && s.bytes >= 0 && s.requests >= 0 && s.remaining >= 20 && s.bufferAhead >= 5
  }
  mutating func observe(_ s: Sample) -> Ticket? {
    var reason = "invalidSample"
    var windowBitrate: Double?
    var windowRequests: Int?
    func finite(_ value: Double) -> Any { value.isFinite ? value as Any : NSNull() }
    defer {
      decision = ["elapsed": finite(s.time), "generation": s.generation, "intentRevision": s.intentRevision, "credentialRevision": s.credentialRevision, "allowed": s.allowed,
        "width": s.width, "position": finite(s.position), "remaining": finite(s.remaining),
        "bufferAhead": finite(s.bufferAhead), "bytes": s.bytes, "transfer": finite(s.transfer),
        "requests": s.requests, "overdue": s.overdue, "reason": reason, "attempts": attempts,
        "qualifiedWindows": windows, "sawHigh": sawHigh,
        "windowBitrate": windowBitrate.map(finite) ?? NSNull(),
        "windowRequests": windowRequests as Any? ?? NSNull(),
        "pendingDue": pending.map { finite($0.due) } ?? NSNull()]
    }
    if generation != s.generation {
      generation = s.generation; sawHigh = false; anchor = nil; windows = 0
      pending = nil; inFlight = nil; last = nil
    }
    if intentRevision != s.intentRevision { intentRevision = s.intentRevision; invalidateIntent() }
    if credentialRevision != s.credentialRevision { credentialRevision = s.credentialRevision; invalidateIntent() }
    guard eligible(s), last.map({ s.time > $0.time && s.position >= $0.position }) ?? true else {
      if !s.allowed { reason = "playbackIneligible" }
      else if s.bufferAhead.isFinite && s.bufferAhead < 5 { reason = "insufficientBuffer" }
      else if s.remaining.isFinite && s.remaining < 20 { reason = "nearEnd" }
      else if eligible(s) { reason = "nonMonotonic" }
      anchor = nil; windows = 0; pending = nil; inFlight = nil; last = nil; return nil
    }
    last = s
    if s.width == 640 { reason = "highOutput"; sawHigh = true; anchor = nil; windows = 0; pending = nil; return nil }
    guard sawHigh, s.width == 320, s.overdue > 0 else { reason = !sawHigh ? "highNotObserved" : (s.width != 320 ? "notLowOutput" : "noOverdue"); anchor = nil; windows = 0; pending = nil; return nil }
    if let pending {
      guard s.time >= pending.due else { reason = "backoff"; return nil }
      reason = "ticketReady"
      self.pending = nil; inFlight = pending; return pending
    }
    guard inFlight == nil, attempts < 2 else { reason = inFlight != nil ? "inFlight" : "budgetExhausted"; return nil }
    guard let start = anchor else { reason = "windowStarted"; anchor = s; return nil }
    guard s.bytes >= start.bytes, s.transfer >= start.transfer, s.requests >= start.requests else {
      reason = "countersReset"; anchor = s; windows = 0; return nil
    }
    guard s.time - start.time >= 8 else { reason = "windowPending"; return nil }
    anchor = s
    let duration = s.transfer - start.transfer
    let bitrate = duration > 0 ? Double(s.bytes - start.bytes) * 8 / duration : 0
    windowBitrate = bitrate; windowRequests = s.requests - start.requests
    guard s.position > start.position, s.requests - start.requests >= 3,
          bitrate.isFinite, bitrate >= 764_000 * 1.25 else {
      reason = s.position <= start.position ? "noProgress" : (s.requests - start.requests < 3 ? "insufficientRequests" : "insufficientBandwidth")
      windows = 0; return nil
    }
    windows += 1
    guard windows >= 2 else { reason = "firstQualifiedWindow"; return nil }
    reason = "reserved"
    attempts += 1; windows = 0; anchor = nil
    pending = Ticket(id: UUID(), generation: s.generation, attempt: attempts,
      due: s.time + (attempts == 1 ? 0.5 : 1.0), intentRevision: s.intentRevision, credentialRevision: s.credentialRevision)
    return nil
  }
  func authorizes(_ ticket: Ticket, _ s: Sample) -> Bool {
    eligible(s) && s.width == 320 && s.generation == ticket.generation && s.intentRevision == ticket.intentRevision && s.credentialRevision == ticket.credentialRevision &&
      inFlight?.id == ticket.id && s.time >= ticket.due && s.time <= ticket.due + 5
  }
  mutating func finish(_ ticket: Ticket) {
    guard inFlight?.id == ticket.id else { return }
    inFlight = nil; anchor = nil; windows = 0
  }
}

private final class AbrHeldMetadataLoader: NSObject, AVAssetResourceLoaderDelegate {
  private let lock = NSLock()
  private var pending: [AVAssetResourceLoadingRequest] = []
  private let started: XCTestExpectation, cancelled: XCTestExpectation
  private var didStart = false, didCancel = false
  private var ownerCancels = 0, terminatedRequests = 0
  var cancellationState: (pending: Int, owner: Int, terminated: Int) {
    lock.lock(); defer { lock.unlock() }; return (pending.count, ownerCancels, terminatedRequests)
  }
  func cancelAll() {
    lock.lock(); let requests = pending; pending.removeAll(); ownerCancels += 1
    let first = !didCancel; didCancel = true; lock.unlock()
    for request in requests { request.finishLoading(with: URLError(.cancelled)) }
    lock.lock(); terminatedRequests += requests.filter { $0.isFinished }.count; lock.unlock()
    if first { cancelled.fulfill() }
  }
  init(started: XCTestExpectation, cancelled: XCTestExpectation) {
    self.started = started; self.cancelled = cancelled
  }
  func resourceLoader(_ loader: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
    lock.lock(); pending.append(request)
    let first = !didStart; didStart = true; lock.unlock()
    if first { started.fulfill() }
    return true
  }
  func resourceLoader(_ loader: AVAssetResourceLoader, didCancel request: AVAssetResourceLoadingRequest) {
    lock.lock(); pending.removeAll { $0 === request }; terminatedRequests += 1
    let first = !didCancel; didCancel = true; lock.unlock()
    if first { cancelled.fulfill() }
  }
}

// Owned diagnostic experiment only; never a production recovery hook.
private enum AbrDiagnosticCandidatePreparation {
  static func prepareReplacement(originURL: URL, headers: [String: String], credentials: [String: String],
    credentialContext: YlHlsCredentialContext) throws -> YlPreparedHlsAsset {
    try YlPreparedHlsAsset(originURL: originURL, isDash: true, headers: headers,
      credentials: credentials, configuration: .init(map: [:]), cancellationToken: .init(), credentialContext: credentialContext)
  }

  @MainActor static func loadMetadata(_ asset: AVURLAsset, deadlineUptime: Double,
    allowed: () -> Bool = { true }, onStarted: () -> Void = {},
    cancelPending: () -> Void) async -> String {
    // AVAsset cancellation alone does not guarantee that an owned resource
    // loader has terminated its requests. Every abort releases both owners.
    func abort(_ outcome: String) -> String {
      asset.cancelLoading(); cancelPending(); return outcome
    }
    guard deadlineUptime.isFinite else { return abort("failed") }
    guard !Task.isCancelled, allowed() else { return abort("cancelled") }
    guard ProcessInfo.processInfo.systemUptime < deadlineUptime else { return abort("timedOut") }
    let keys = ["playable", "tracks", "duration"]
    asset.loadValuesAsynchronously(forKeys: keys, completionHandler: {})
    onStarted() // Diagnostic injection only after the loading operation is issued.
    while !Task.isCancelled {
      guard allowed() else { return abort("cancelled") }
      guard ProcessInfo.processInfo.systemUptime < deadlineUptime else {
        return abort("timedOut")
      }
      var allLoaded = true
      for key in keys {
        var error: NSError?
        switch asset.statusOfValue(forKey: key, error: &error) {
        case .loaded: break
        case .failed:
          return abort("failed")
        case .cancelled:
          return abort("cancelled")
        case .unknown, .loading: allLoaded = false
        @unknown default:
          return abort("failed")
        }
      }
      if allLoaded {
        guard !Task.isCancelled, allowed() else { return abort("cancelled") }
        guard ProcessInfo.processInfo.systemUptime < deadlineUptime else { return abort("timedOut") }
        if asset.isPlayable { return "loaded" }
        return abort("unplayable")
      }
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return abort("cancelled")
  }
}

// Completion callbacks may arrive on AVFoundation queues after cancellation.
private final class AbrPrerollCompletion: @unchecked Sendable {
  private let lock = NSLock()
  private var value: Bool?
  func finish(_ result: Bool) { lock.lock(); value = result; lock.unlock() }
  var result: Bool? { lock.lock(); defer { lock.unlock() }; return value }
}

// Diagnostic only: the final backend still performs its exact resume seek.
private enum AbrDiagnosticPreroll {
  @MainActor static func prepare(_ asset: AVURLAsset, position: CMTime, deadlineUptime: Double,
    allowed: () -> Bool, onReady: @escaping @MainActor () async -> Void = {},
    onOperationStarted: (String) -> Void = { _ in }, cancelPending: () -> Void) async
    -> (outcome: String, item: AVPlayerItem?, detached: Bool, stage: String, reusesPrerolledItem: Bool, readyCommand: Task<Void, Never>?) {
    var candidate: AVPlayer?
    var readyCommand: Task<Void, Never>?
    var stage = "beforeLoading"
    func finish(_ outcome: String, item: AVPlayerItem? = nil)
      -> (outcome: String, item: AVPlayerItem?, detached: Bool, stage: String, reusesPrerolledItem: Bool, readyCommand: Task<Void, Never>?) {
      let reusesPrerolledItem = item != nil && item === candidate?.currentItem
      candidate?.pause(); candidate?.cancelPendingPrerolls()
      candidate?.currentItem?.cancelPendingSeeks()
      candidate?.replaceCurrentItem(with: nil)
      if item == nil { asset.cancelLoading(); cancelPending() }
      return (outcome, item, candidate?.currentItem == nil, stage, reusesPrerolledItem, readyCommand)
    }
    func rejection() -> String? {
      if Task.isCancelled || !allowed() { return "cancelled" }
      if ProcessInfo.processInfo.systemUptime >= deadlineUptime { return "timedOut" }
      return nil
    }
    guard deadlineUptime.isFinite, CMTimeGetSeconds(position).isFinite,
      CMTimeGetSeconds(position) >= 0 else { return finish("failed") }
    if let reason = rejection() { return finish(reason) }
    let player = AVPlayer()
    player.isMuted = true; player.allowsExternalPlayback = false
    let item = AVPlayerItem(asset: asset)
    item.preferredForwardBufferDuration = 10
    item.preferredPeakBitRate = 0
    candidate = player
    player.replaceCurrentItem(with: item)
    stage = "waitingReady"
    while player.status != .readyToPlay || item.status != .readyToPlay {
      if let reason = rejection() { return finish(reason) }
      if player.status == .failed || item.status == .failed { return finish("failed") }
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
    if let reason = rejection() { return finish(reason) }
    let commandCompletion = AbrPrerollCompletion()
    // Public commands have independent ownership. Keep enforcing the candidate's
    // deadline while they wait; the caller joins this task after recording cleanup.
    readyCommand = Task { @MainActor in
      await onReady()
      commandCompletion.finish(true)
    }
    while commandCompletion.result == nil {
      if let reason = rejection() { return finish(reason) }
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
    if let reason = rejection() { return finish(reason) }
    stage = "seeking"
    let seek = AbrPrerollCompletion()
    player.seek(to: position, toleranceBefore: .zero, toleranceAfter: .zero) { seek.finish($0) }
    onOperationStarted(stage)
    while seek.result == nil {
      if let reason = rejection() { return finish(reason) }
      if player.status == .failed || item.status == .failed { return finish("failed") }
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
    guard seek.result == true else { return finish("seekFailed") }
    if let reason = rejection() { return finish(reason) }
    // SDK contract: preroll throws unless the player is ready and rate is zero.
    guard player.status == .readyToPlay, item.status == .readyToPlay, player.rate == 0 else {
      return finish("failed")
    }
    stage = "preroll"
    let preroll = AbrPrerollCompletion()
    player.preroll(atRate: 1) { preroll.finish($0) }
    onOperationStarted(stage)
    while preroll.result == nil {
      if let reason = rejection() { return finish(reason) }
      if player.status == .failed || item.status == .failed { return finish("failed") }
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
    if let reason = rejection() { return finish(reason) }
    guard preroll.result == true else { return finish("prerollFailed") }
    stage = "ready"
    // A detached, prerolled AVPlayerItem still raised a cross-player association
    // exception on the physical device. Never transfer it. Only share the asset;
    // a fresh item must perform the backend's normal exact resume seek again.
    return finish("ready", item: AVPlayerItem(asset: asset))
  }
}

private enum AbrDiagnosticCaptureURL {
  static func permits(_ url: URL, ownedHost: String?) -> Bool {
    guard url.scheme == "http", url.user == nil, url.password == nil,
      url.query == nil, url.fragment == nil, url.path == "/manifest.mpd",
      let port = url.port, (1...65535).contains(port) else { return false }
    guard let ownedHost else { return url.host == "127.0.0.1" }
    guard url.host == ownedHost else { return false }
    let parts = ownedHost.split(separator: ".", omittingEmptySubsequences: false)
    let octets = parts.compactMap { Int($0) }
    guard parts.count == 4, octets.count == 4,
      zip(parts, octets).allSatisfy({ String($0.1) == $0.0 && (0...255).contains($0.1) }) else { return false }
    return octets[0] == 10 || (octets[0] == 172 && (16...31).contains(octets[1]))
      || (octets[0] == 192 && octets[1] == 168)
  }
}

private struct AbrDiagnosticFaultGate {
  private var first: Double?, last: Double?, lastPosition: Double?
  private var identity: Int?, count = 0, fired = false
  mutating func observe(elapsed: Double, generation: Int, frames: Int, width: Int,
    position: Double, rate: Float, itemStatus: Int, seekPending: Bool,
    installedElapsed: Double?, attempts: Int) -> [String: Any]? {
    guard !fired else { return nil }
    guard let installedElapsed, installedElapsed.isFinite, elapsed.isFinite, position.isFinite,
      elapsed > installedElapsed, generation > 0, (1...2).contains(attempts),
      position >= 0, position <= 70, rate > 0, itemStatus == 1, !seekPending else {
      first = nil; last = nil; lastPosition = nil; count = 0; return nil
    }
    if frames <= 0 {
      if let last, elapsed - last > 0.5 { first = nil; count = 0 }
      return nil
    }
    guard width == 640 else { first = nil; last = nil; lastPosition = nil; count = 0; return nil }
    if identity != generation || last.map({ elapsed <= $0 || elapsed - $0 > 0.5 }) == true ||
        lastPosition.map({ position <= $0 }) == true {
      first = nil; count = 0
    }
    if first == nil { first = elapsed }
    identity = generation; last = elapsed; lastPosition = position; count += frames
    guard let first, elapsed - first >= 2, count >= 48 else { return nil }
    fired = true
    return ["version": 1, "elapsed": elapsed, "generation": generation, "position": position,
      "installedElapsed": installedElapsed, "attempts": attempts, "firstHighElapsed": first,
      "lastHighElapsed": elapsed, "highFrames": count]
  }
}

final class YlDashResourceLoaderTests: XCTestCase {
  func testFastHlsLimitsPrefetchOnlyAtSwitchBoundaries() {
    func target(_ current: Double, ahead: Double, recovering: Bool, high: Double = 18.75) -> Double {
      YlAvPlayerStatePolicy.hlsRefillTarget(high: high, minimum: 10, current: current,
        ahead: ahead, recovering: recovering)
    }
    XCTAssertEqual(target(18.75, ahead: 12, recovering: true), 12.5)
    XCTAssertEqual(target(12.5, ahead: 18, recovering: true), 12.5)
    XCTAssertEqual(target(12.5, ahead: 12, recovering: false), 18.75)
    XCTAssertEqual(target(12.5, ahead: 18, recovering: false), 12.5)
    XCTAssertEqual(target(10, ahead: 8, recovering: true, high: 8), 8)
  }

  func testVodStartupReordersOnlySmallCompatiblePairs() throws {
    let attrs = "CODECS=\"avc1.42c01e,mp4a.40.2\",AUDIO=\"main\""
    let low = "#EXT-X-STREAM-INF:BANDWIDTH=420000,RESOLUTION=320x180," + attrs
    let high = "#EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=640x360," + attrs
    let header = ["#EXTM3U", "#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"main\",URI=\"audio.m3u8\""]
    for separator in ["\n", "\r\n"] {
      func master(_ variants: [String]) -> Data {
        Data((header + variants).joined(separator: separator).utf8)
      }
      let ordered = master([high, "high?x=1", low, "low?x=2"])
      XCTAssertEqual(YlHlsResourceLoader.startupMaster(master([low, "low?x=2", high, "high?x=1"])), ordered)
      XCTAssertNil(YlHlsResourceLoader.startupMaster(ordered))
      #if os(iOS)
      let session = DashLoaderProtocol.configuration { $0.respond(Data("#EXTM3U\n#EXTINF:1,\nsegment.m4s\n#EXT-X-ENDLIST".utf8)) }
      let loader = try YlHlsResourceLoader(originURL: origin, headers: [:],
        configuration: .init(map: [:]), sessionConfiguration: session, resumeVod: true)
      defer { loader.cancelAll() }
      try loader.preflight(cancellationToken: .init(),
        directMaster: master([low, "low?x=2", high, "high?x=1"]))
      let root = try loader.encodedAssetURL()
      func currentMaster() -> Data {
        let request = DashLoadingRequest(root)
        XCTAssertTrue(loader.startLoading(request))
        XCTAssertNil(request.error)
        XCTAssertEqual(request.finishCount, 1)
        return request.received
      }
      let initial = currentMaster()
      XCTAssertFalse(loader.prepareVodResume(preferHigh: true, pausedFor: 20))
      XCTAssertEqual(currentMaster(), initial)
      let size = CGSize(width: 320, height: 180)
      XCTAssertEqual(loader.openingVideoSize, size)
      XCTAssertEqual(loader.refillVideoSize, CGSize(width: 640, height: 360))
      for path in ["low?x=2", "audio.m3u8", "high?x=1", "low?x=2"] {
        let url = try XCTUnwrap(URL(string: path, relativeTo: origin)?.absoluteURL)
        let req = try DashLoadingRequest(YlHlsURLCodec.encode(url, kind: .manifest))
        let done = expectation(description: path)
        req.finished = done
        XCTAssertTrue(loader.startLoading(req))
        wait(for: [done], timeout: 3)
        XCTAssertNil(req.error)
        let manifest = String(decoding: req.received, as: UTF8.self)
        XCTAssertEqual(manifest.contains("high=1"), path == "high?x=1")
        XCTAssertEqual(manifest.contains("audio=1"), path == "audio.m3u8")
        XCTAssertEqual(loader.openingVideoSize, DashLoaderProtocol.captured.count < 3 ? size : nil)
        XCTAssertEqual(loader.refillVideoSize, CGSize(width: 640, height: 360))
      }
      XCTAssertTrue(loader.prepareVodResume(preferHigh: true, pausedFor: 20))
      XCTAssertEqual(currentMaster(), try XCTUnwrap(YlHlsResourceLoader.startupMaster(initial)))
      XCTAssertFalse(loader.prepareVodResume(preferHigh: false, pausedFor: 20))
      XCTAssertEqual(currentMaster(), initial)
      XCTAssertEqual(DashLoaderProtocol.captured.count, 4)
      loader.cancelAll()
      XCTAssertFalse(loader.prepareVodResume(preferHigh: true, pausedFor: 20))
      #endif
      for invalid in [[low, "low"], [low, "low", high], [low, "low", high, "#comment"],
                      [low, "low", high, "high", high, "third"],
                      [low, "low", high + ",BANDWIDTH=680000", "high"]] {
        XCTAssertNil(YlHlsResourceLoader.startupMaster(master(invalid)))
      }
      for (from, to) in [("avc1", "hvc1"), ("main", "other"), ("800000", "1800000"),
                         ("800000", "900000"), ("640x360", "1280x720"), ("640x360", "bad")] {
        XCTAssertNil(YlHlsResourceLoader.startupMaster(master([low, "low",
          high.replacingOccurrences(of: from, with: to), "high"])))
      }
    }
  }

  func testVodVideoPlaylistRetriesShareBudgetWithoutReplayingPartialData() throws {
    func backoff(_ loss: Double?, retries: Int = 0) -> Double {
      YlHlsResourceLoader.playlistBackoff(delayMs: 500, retries: retries, loss: loss, now: 10)
    }
    XCTAssertEqual(backoff(nil), 0.5)
    XCTAssertEqual(backoff(9.875), 0.375)
    XCTAssertEqual(backoff(9.625), 0.25)
    XCTAssertEqual(backoff(9.5), 0.5)
    XCTAssertEqual(backoff(10.1), 0.5)
    XCTAssertEqual(backoff(9.875, retries: 1), 0.5)
    let master = Data("""
      #EXTM3U
      #EXT-X-MEDIA:TYPE=AUDIO,URI="audio"
      #EXT-X-STREAM-INF:BANDWIDTH=420000,RESOLUTION=320x180,CODECS="avc1.4d401e"
      low
      #EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=640x360,CODECS="avc1.4d401e"
      high
      """.utf8)
    for (path, retries, count) in [("low", 2, 3), ("low", 1, 2), ("low", 0, 1), ("audio", 2, 1)] {
      let config = DashLoaderProtocol.configuration { task in
        if DashLoaderProtocol.captured.count <= 2 {
          task.client?.urlProtocol(task, didFailWithError: URLError(.networkConnectionLost))
        } else {
          task.respond(Data("#EXTM3U\n#EXTINF:1,\nclip.m4s\n#EXT-X-ENDLIST".utf8))
        }
      }
      let loader = try YlHlsResourceLoader(originURL: origin, headers: [:],
        configuration: .init(map: ["maxRetries": retries, "baseRetryDelayMs": 20]),
        sessionConfiguration: config, resumeVod: true)
      defer { loader.cancelAll() }
      try loader.preflight(cancellationToken: .init(), directMaster: master)
      let url = try XCTUnwrap(URL(string: path, relativeTo: origin)?.absoluteURL)
      let encoded = try YlHlsURLCodec.encode(url, kind: .manifest)
      let readers = (0..<(count == 3 ? 2 : 1)).map { _ in DashLoadingRequest(encoded) }
      for reader in readers {
        reader.finished = expectation(description: path)
        XCTAssertTrue(loader.startLoading(reader))
      }
      wait(for: readers.compactMap(\.finished), timeout: 3)
      XCTAssertEqual(DashLoaderProtocol.captured.map(\.url), Array(repeating: url, count: count))
      for reader in readers {
        XCTAssertEqual(reader.finishCount, 1)
        XCTAssertEqual(reader.error == nil, count == 3)
        XCTAssertEqual(reader.received.isEmpty, count != 3)
      }
    }

    #if os(iOS)
    // Return while the origin is offline. The first attempt has no
    // headers and the second loses the connection just after HTTP 200.
    for path in ["audio", "low"] {
      let config = DashLoaderProtocol.configuration { task in
        switch DashLoaderProtocol.captured.count {
        case 1:
          task.client?.urlProtocol(task, didFailWithError: URLError(.networkConnectionLost))
        case 2:
          task.respond(Data(), headers: ["Content-Type": "application/vnd.apple.mpegurl"], finish: false)
          DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
            task.client?.urlProtocol(task, didFailWithError: URLError(.networkConnectionLost))
          }
        default:
          task.respond(Data("#EXTM3U\n#EXTINF:1,\nclip.m4s\n#EXT-X-ENDLIST".utf8))
        }
      }
      let loader = try YlHlsResourceLoader(originURL: origin, headers: [:],
        configuration: .init(map: ["maxRetries": 2, "baseRetryDelayMs": 20]),
        sessionConfiguration: config, resumeVod: true)
      defer { loader.cancelAll() }
      try loader.preflight(cancellationToken: .init(), directMaster: master)
      _ = loader.prepareVodResume(preferHigh: false, pausedFor: 25)
      let url = try XCTUnwrap(URL(string: path, relativeTo: origin)?.absoluteURL)
      let encoded = try YlHlsURLCodec.encode(url, kind: .manifest)
      let readers = [DashLoadingRequest(encoded), DashLoadingRequest(encoded)]
      for reader in readers {
        reader.finished = expectation(description: path)
        XCTAssertTrue(loader.startLoading(reader))
      }
      wait(for: readers.compactMap(\.finished), timeout: 3)
      XCTAssertEqual(DashLoaderProtocol.captured.map(\.url), [url, url, url])
      for reader in readers {
        XCTAssertEqual(reader.finishCount, 1)
        XCTAssertNil(reader.error)
        XCTAssertFalse(reader.received.isEmpty)
      }
    }

    // Both child playlists can lose a published HTTP 200 in the middle
    // of the body on return. No manifest bytes have reached the player.
    for path in ["/low", "/audio"] {
      let scope = try YlManagedBufferLedger(maxBytes: 1024 * 1024).makeScope(maxBytes: nil)
      let partial = Data(("#EXTM3U\n#old-attempt\n#" + String(repeating: "x", count: 4096)).utf8)
      let valid = Data("#EXTM3U\n#EXTINF:1,\nclip.m4s\n#EXT-X-ENDLIST".utf8)
      let server = try DashHTTPServer(beforeTruncation: {
        let end = Date().addingTimeInterval(2)
        while scope.networkBytesReceived != Int64(partial.count), Date() < end {
          Thread.sleep(forTimeInterval: 0.005)
        }
      })
      defer { server.close() }
      server.handler = { [weak server] _ in
        let first = server?.requests.count == 1
        return (200, ["Content-Type": "application/vnd.apple.mpegurl",
                      "Content-Length": String(first ? 8192 : valid.count)], first ? partial : valid)
      }
      let loader = try YlHlsResourceLoader(originURL: server.url("/master"), headers: [:],
        configuration: .init(map: ["maxRetries": 1, "baseRetryDelayMs": 10]), trafficScope: scope, resumeVod: true)
      defer { loader.cancelAll() }
      try loader.preflight(cancellationToken: .init(), directMaster: master)
      _ = loader.prepareVodResume(preferHigh: false, pausedFor: 25)
      let url = try YlHlsURLCodec.encode(server.url(path), kind: .manifest)
      let readers = [DashLoadingRequest(url), DashLoadingRequest(url)]
      for reader in readers {
        reader.finished = expectation(description: path)
        XCTAssertTrue(loader.startLoading(reader))
      }
      wait(for: readers.compactMap(\.finished), timeout: 4)
      XCTAssertEqual(server.requests.map(\.path), [path, path])
      XCTAssertTrue(server.requests.allSatisfy { $0.headers["range"] == nil })
      XCTAssertEqual(scope.networkBytesReceived, Int64(partial.count + valid.count))
      for reader in readers {
        XCTAssertEqual(reader.finishCount, 1)
        XCTAssertNil(reader.error)
        let text = String(decoding: reader.received, as: UTF8.self)
        XCTAssertTrue(text.contains("#EXT-X-ENDLIST"))
        XCTAssertFalse(text.contains("old-attempt"))
      }
    }
    #endif

    // A URLProtocol error can overtake its response callback. A malformed
    // body cannot authorize a playlist retry, even in the resume window.
    let scope = try YlManagedBufferLedger(maxBytes: 4 * 1024 * 1024).makeScope(maxBytes: nil)
    let body = Data(repeating: 65, count: 16384)
    let server = try DashHTTPServer(beforeTruncation: {
      let deadline = ProcessInfo.processInfo.systemUptime + 2
      while scope.networkBytesReceived != Int64(body.count), ProcessInfo.processInfo.systemUptime < deadline {
        Thread.sleep(forTimeInterval: 0.005)
      }
    })
    defer { server.close() }
    server.handler = { _ in
      (200, ["Content-Length": "32768", "Content-Type": "application/vnd.apple.mpegurl"], body)
    }
    let loader = try YlHlsResourceLoader(originURL: server.url("/master"), headers: [:],
      configuration: .init(map: ["maxRetries": 2, "baseRetryDelayMs": 10]), trafficScope: scope, resumeVod: true)
    defer { loader.cancelAll() }
    try loader.preflight(cancellationToken: .init(), directMaster: master)
    #if os(iOS)
    _ = loader.prepareVodResume(preferHigh: false, pausedFor: 25)
    #endif
    let reader = try DashLoadingRequest(YlHlsURLCodec.encode(server.url("/low"), kind: .manifest))
    let done = expectation(description: "truncated playlist")
    reader.finished = done
    XCTAssertTrue(loader.startLoading(reader))
    wait(for: [done], timeout: 3)
    XCTAssertNotNil(reader.error)
    XCTAssertTrue(reader.received.isEmpty)
    XCTAssertEqual(scope.networkBytesReceived, Int64(body.count))
    XCTAssertEqual(server.requests.count, 1)
  }

  func testVodAlternateAudioMatchesOnlyDeclaredRendition() throws {
    let master = Data("""
      #EXTM3U
      #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",NAME="one,two",URI="play.m3u8?id=a,b"
      #EXT-X-MEDIA:NAME="TYPE=AUDIO",TYPE=SUBTITLES,URI="play.m3u8?id=s"
      #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="inband",NAME="x"
      #EXT-X-STREAM-INF:BANDWIDTH=1200000,AUDIO="a"
      play.m3u8?id=v
      """.utf8)
    XCTAssertEqual(YlHlsResourceLoader.alternateAudioURLs(master, baseURL: origin),
      ["https://origin.test/root/play.m3u8?id=a,b"])
    let config = DashLoaderProtocol.configuration {
      $0.respond(Data("""
        #EXTM3U
        #EXT-X-MAP:URI="part.m4s?id=0"
        #EXTINF:1,
        part.m4s?id=1
        #EXT-X-ENDLIST
        """.utf8))
    }
    let loader = try YlHlsResourceLoader(originURL: origin, headers: [:],
      configuration: .init(map: [:]), sessionConfiguration: config, resumeVod: true)
    defer { loader.cancelAll() }
    #if os(iOS)
    XCTAssertFalse(loader.hasAlternateAudio)
    #endif
    try loader.preflight(cancellationToken: .init(), directMaster: master)
    #if os(iOS)
    XCTAssertTrue(loader.hasAlternateAudio)
    #endif
    for id in ["a,b", "v", "s"] {
      let url = try XCTUnwrap(URL(string: "play.m3u8?id=" + id, relativeTo: origin)?.absoluteURL)
      let request = DashLoadingRequest(try YlHlsURLCodec.encode(url, kind: .manifest))
      let done = expectation(description: "rewrote " + id)
      request.finished = done
      XCTAssertTrue(loader.startLoading(request))
      wait(for: [done], timeout: 3)
      XCTAssertNil(request.error)
      let segment = try XCTUnwrap(String(decoding: request.received, as: UTF8.self)
        .split(separator: "\n").first { $0.hasPrefix("http://") })
      XCTAssertEqual(segment.hasSuffix("?audio=1"), id == "a,b")
      let map = try XCTUnwrap(String(decoding: request.received, as: UTF8.self)
        .split(separator: "\n").first { $0.hasPrefix("#EXT-X-MAP:") })
      #if os(iOS)
      XCTAssertEqual(map.contains("?audio=1&map=1"), id == "a,b")
      #else
      XCTAssertEqual(map.contains("?audio=1"), id == "a,b")
      #endif
      XCTAssertFalse(segment.contains("map=1"))
    }
  }

  func testFastVodOpeningTargetExpiresBeforeFillingReserve() {
    func target(_ position: Double, rate: Float = 1.25, high: Double = 18.75) -> Double {
      YlAvPlayerStatePolicy.hlsOpeningTarget(high, position: position, rate: rate)
    }
    XCTAssertEqual(target(0), 3)
    #if os(macOS)
    XCTAssertEqual(target(3.49), 3)
    XCTAssertEqual(target(3.5), 18.75)
    XCTAssertEqual(target(3.5, rate: 1.5), 18.75)
    XCTAssertEqual(target(3.5, rate: 1.75), 3.5)
    XCTAssertEqual(target(3.75), 18.75)
    XCTAssertEqual(target(3.75, rate: 1.5), 18.75)
    XCTAssertEqual(target(3.75, rate: 1.75), 3.5)
    XCTAssertEqual(target(3.99, rate: 2), 4)
    #else
    XCTAssertEqual(target(3.99), 3)
    #endif
    func step(_ position: Double, rate: Float = 1.25, tick: Int64 = 250,
              low: CGSize? = CGSize(width: 320, height: 180)) -> YlAvPlayerStatePolicy.OpeningStep {
      YlAvPlayerStatePolicy.openingStep(position: position, rate: rate, intervalMs: tick,
        displayed: CGSize(width: 320, height: 180), low: low)
    }
    XCTAssertEqual(step(3.87), .normal)
    XCTAssertEqual(step(4), .finishLowRead)
    XCTAssertEqual(step(4.125), .selectVariant)
    XCTAssertEqual(step(4.25), .selectVariant)
    XCTAssertEqual(step(4.5), .normal)
    XCTAssertEqual(step(4, low: nil), .normal)
    XCTAssertEqual(step(4, low: CGSize(width: 640, height: 360)), .normal)
    XCTAssertEqual(step(4, tick: 500), .normal)
    XCTAssertEqual(step(4, rate: 1), .normal)
    XCTAssertEqual(step(4, rate: 2), .normal)
    XCTAssertEqual(step(.nan), .normal)
    XCTAssertEqual(target(4), 18.75)
    XCTAssertEqual(target(0, rate: 2), 4)
    XCTAssertEqual(target(0, rate: 3), 6)
    XCTAssertEqual(target(.nan), 18.75)
    XCTAssertEqual(target(0, rate: 1), 18.75)
    XCTAssertEqual(target(0, high: 2), 2)
  }

  func testVodRepeatedLossOnlyRestartsUnpublishedVideo() async throws {
    func yieldMs(_ values: [String: Any?]) -> Int64 {
      YlHlsMediaProxy.trackYieldMs(configuration: .init(map: values))
    }
    XCTAssertEqual(yieldMs([:]), 1000)
    XCTAssertEqual(yieldMs(["readTimeoutMs": 750]), 75)
    XCTAssertEqual(yieldMs(["baseRetryDelayMs": 0]), 0)
    XCTAssertEqual(yieldMs(["baseRetryDelayMs": 15]), 30)
    XCTAssertEqual(yieldMs(["maxRetryDelayMs": 250]), 250)
    XCTAssertFalse(YlHlsMediaProxy.shouldStageVideo(age: 2.99, attempts: 0))
    XCTAssertTrue(YlHlsMediaProxy.shouldStageVideo(age: 3, attempts: 0))
    XCTAssertFalse(YlHlsMediaProxy.shouldStageVideo(age: 6, attempts: 1))
    XCTAssertFalse(YlHlsMediaProxy.shouldStageVideo(age: 12, attempts: 0))
    #if os(macOS)
    XCTAssertFalse(YlHlsMediaProxy.shouldStageAudioRetry(age: 2.99))
    XCTAssertTrue(YlHlsMediaProxy.shouldStageAudioRetry(age: 3))
    XCTAssertTrue(YlHlsMediaProxy.shouldStageAudioRetry(age: 8))
    XCTAssertFalse(YlHlsMediaProxy.shouldStageAudioRetry(age: 12))
    let scope = try YlManagedBufferLedger(maxBytes: 1024 * 1024).makeScope(maxBytes: nil)
    let ready = DispatchSemaphore(value: 0)
    let prefix = Data(repeating: 0x11, count: 16384)
    let replacement = Data(repeating: 0x22, count: 32768)
    let server = try DashHTTPServer(beforeTruncation: {
      _ = ready.wait(timeout: .now() + 5)
    })
    defer { ready.signal(); server.close() }
    let origin = server.url("/video.m4s")
    let proxy = try YlHlsMediaProxy(originURL: origin, headers: [:],
      configuration: .init(map: ["maxRetries": 2, "baseRetryDelayMs": 10]),
      trafficScope: scope, resumeVod: true)
    defer { proxy.cancelAll() }
    let url = try proxy.proxyURL(for: origin)
    let headers = ["Content-Type": "video/mp4", "Cache-Control": "no-store", "Content-Length": "32768"]
    server.handler = { _ in (200, headers, prefix) }
    let client = URLSession(configuration: .ephemeral)
    defer { client.invalidateAndCancel() }
    let initial = client.dataTask(with: url)
    initial.resume()
    let deadline = Date().addingTimeInterval(3)
    while scope.networkBytesReceived != 16384 && Date() < deadline {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    ready.signal()
    while proxy.lastVodLossTime == nil && Date() < deadline {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertNotNil(proxy.lastVodLossTime)
    try await Task.sleep(nanoseconds: 3_050_000_000)
    async let first = client.data(from: url)
    let secondDeadline = Date().addingTimeInterval(3)
    while scope.networkBytesReceived != 32768 && Date() < secondDeadline {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertEqual(scope.ledger.snapshot.currentBytes, 32768)
    async let second = URLSession.shared.data(from: url)
    while proxy.diagnosticSnapshot["joinedRequests"] == nil && Date() < secondDeadline {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertEqual(proxy.diagnosticSnapshot["joinedRequests"], 1)
    ready.signal()
    // A third reader joins while a replacement is partially downloaded.
    let retryDeadline = Date().addingTimeInterval(3)
    while scope.networkBytesReceived != 49152 && Date() < retryDeadline {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertEqual(scope.networkBytesReceived, 49152)
    XCTAssertEqual(scope.ledger.snapshot.currentBytes, 32768)
    server.handler = { _ in (200, headers, replacement) }
    let lateClient = URLSession(configuration: .ephemeral)
    defer { lateClient.invalidateAndCancel() }
    async let third = lateClient.data(from: url)
    while proxy.diagnosticSnapshot["joinedRequests"] != 2 && Date() < retryDeadline {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertEqual(proxy.diagnosticSnapshot["joinedRequests"], 2)
    ready.signal()
    let (a, b, c) = try await (first, second, third)
    XCTAssertEqual(a.0, replacement)
    XCTAssertEqual(b.0, replacement)
    XCTAssertEqual(c.0, replacement)
    XCTAssertEqual(scope.networkBytesReceived, 81920)
    XCTAssertEqual(server.requests.count, 4)
    XCTAssertTrue(server.requests.allSatisfy { $0.headers["range"] == nil && $0.headers["if-range"] == nil })
    let fresh = Data(repeating: 0x33, count: 32768)
    server.handler = { _ in (200, headers, fresh) }
    let (next, _) = try await client.data(from: url)
    XCTAssertEqual(next, fresh)
    XCTAssertEqual(server.requests.count, 5)
    #endif
  }

  func testVodInterruptedAudioJoinsDuringBodyAndDiscardsTruncation() async throws {
    try await checkInterruptedReopen(audio: true)
  }

  #if os(iOS)
  func testVodVideoReopenJoinsOnlyAfterSecondInterruption() async throws {
    try await checkInterruptedReopen(audio: false)
  }
  #endif

  private func checkInterruptedReopen(audio: Bool) async throws {
    let gate = DispatchSemaphore(value: 0)
    let server = try DashHTTPServer(beforeTruncation: { _ = gate.wait(timeout: .now() + 5) })
    defer { gate.signal(); server.close() }
    let origin = server.url("/track.m4s")
    let scope = try YlManagedBufferLedger(maxBytes: 1024 * 1024).makeScope(maxBytes: nil)
    let proxy = try YlHlsMediaProxy(originURL: origin, headers: [:],
      configuration: .init(map: ["maxRetries": 1, "baseRetryDelayMs": 20]),
      trafficScope: scope, resumeVod: true)
    defer { proxy.cancelAll() }
    let url = try proxy.proxyURL(for: origin, alternateAudio: audio)
    let client = URLSession(configuration: .ephemeral)
    defer { client.invalidateAndCancel() }
    let headers = ["Content-Type": audio ? "audio/mp4" : "video/mp4", "Cache-Control": "no-store", "Content-Length": "16384"]
    let prefix = Data(repeating: 0x11, count: 8192)
    server.handler = { _ in (200, headers, prefix) }

    // Prime a separate video loss on this origin. A first read of a
    // different segment must still stream, even in the recovery window.
    let warmBytes: Int64 = audio ? 0 : 8192
    if !audio {
      let warm = client.dataTask(with: try proxy.proxyURL(for: server.url("/first.m4s")))
      warm.resume()
      let end = Date().addingTimeInterval(3)
      while scope.networkBytesReceived != warmBytes && Date() < end {
        try await Task.sleep(nanoseconds: 10_000_000)
      }
      XCTAssertEqual(scope.networkBytesReceived, warmBytes)
      XCTAssertEqual(scope.ledger.snapshot.currentBytes, 0)
      gate.signal()
      while warm.state != .completed && Date() < end {
        try await Task.sleep(nanoseconds: 10_000_000)
      }
      XCTAssertEqual(warm.state, .completed)
      XCTAssertNotNil(proxy.lastVodLossTime)
    }
    let initial = client.dataTask(with: url)
    initial.resume()
    let firstDeadline = Date().addingTimeInterval(3)
    while scope.networkBytesReceived != warmBytes + 8192 && Date() < firstDeadline {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertEqual(scope.ledger.snapshot.currentBytes, 0)
    gate.signal()
    while initial.state != .completed && Date() < firstDeadline {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertEqual(initial.state, .completed)
    async let first = client.data(from: url)
    let deadline = Date().addingTimeInterval(3)
    while scope.networkBytesReceived != warmBytes + 16384 && Date() < deadline {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertEqual(scope.ledger.snapshot.currentBytes, 16384)
    let replacement = Data(repeating: 0x22, count: 16384)
    server.handler = { _ in (200, headers, replacement) }
    async let second = URLSession.shared.data(from: url)
    while proxy.diagnosticSnapshot["joinedRequests"] == nil && Date() < deadline {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertEqual(proxy.diagnosticSnapshot["joinedRequests"], 1)
    gate.signal()
    let (a, b) = try await (first, second)
    XCTAssertEqual(a.0, replacement)
    XCTAssertEqual(b.0, replacement)
    XCTAssertEqual(server.requests.count, audio ? 3 : 4)
    XCTAssertEqual(scope.networkBytesReceived, warmBytes + 32768)
    if audio {
      XCTAssertNil(proxy.videoRecoveryTime(for: origin))
      XCTAssertNil(proxy.lastVodLossTime)
    }
    let fresh = Data(repeating: 0x33, count: 16384)
    server.handler = { _ in (200, headers, fresh) }
    let (body, _) = try await client.data(from: url)
    XCTAssertEqual(body, fresh)
    XCTAssertEqual(server.requests.count, audio ? 4 : 5)
    XCTAssertTrue(server.requests.allSatisfy { $0.headers["range"] == nil && $0.headers["if-range"] == nil })
  }

  #if os(iOS)
  @MainActor
  func testVodBackgroundWithoutReserveKeepsOnlyBriefGraceAndOriginalItem() {
    let url = URL(string: "https://example.test/empty.m3u8")!
    let item = AVPlayerItem(url: url)
    let start = Date()
    item.preferredForwardBufferDuration = 10
    let paused = YlApplePlayerHost.PausedVod(item: item, start: start, recovering: false)
    XCTAssertEqual(paused.lifetime, 1)
    paused.limitPrefetch()
    XCTAssertEqual(item.preferredForwardBufferDuration, 10)
    XCTAssertTrue(paused.canResume(item, at: start.addingTimeInterval(0.9)))
    XCTAssertFalse(paused.canReuseSession(item, at: start.addingTimeInterval(1)))
    XCTAssertFalse(paused.canResume(item, at: start.addingTimeInterval(1)))
    XCTAssertFalse(paused.canResume(item, at: start.addingTimeInterval(-1)))
    XCTAssertFalse(paused.canResume(AVPlayerItem(url: url), at: start))
    XCTAssertFalse(paused.canResume(nil, at: start))
  }

  @MainActor
  private func bufferedVodServer() throws -> DashHTTPServer {
    let frameworks = try XCTUnwrap(Bundle.main.privateFrameworksURL)
    let app = try XCTUnwrap(Bundle(url: frameworks.appendingPathComponent("App.framework")))
    let root = try XCTUnwrap(app.resourceURL).appendingPathComponent("flutter_assets/assets/test_media/dash_timeline")
    let server = try DashHTTPServer()
    server.handler = { request in
      let name = String(request.path.dropFirst())
      guard !name.contains(".."), name.hasSuffix(".m3u8") || name.hasSuffix(".m4s"),
            let body = try? Data(contentsOf: root.appendingPathComponent(name)) else { return (404, [:], Data()) }
      let type = name.hasSuffix(".m3u8") ? "application/vnd.apple.mpegurl" : "video/mp4"
      return (200, ["Content-Type": type, "Cache-Control": "no-store"], body)
    }
    return server
  }

  @MainActor
  func testVodBufferedInternalPauseRestartsSameItemOnceAndHonorsExplicitPause() async throws {
    let server = try bufferedVodServer()
    defer { server.close() }
    let fixture = AppleHostFixture()
    defer { fixture.host.close() }
    try fixture.host.attach()
    let loaded = try await fixture.load(AppleHostFixture.request("internal-pause",
      url: server.url("/baseline.m3u8").absoluteString, format: .hls, autoplay: true))
    try await AppleHostCharacterizations.waitFor({
      guard let item = fixture.av.currentItem, !fixture.output.frames.isEmpty,
            fixture.av.rate > 0, !item.isPlaybackBufferEmpty else { return false }
      return YlDashAutoRecoveryPolicy.contiguousAhead(position: item.currentTime().seconds,
        ranges: item.loadedTimeRanges.map {
          ($0.timeRangeValue.start.seconds, CMTimeRangeGetEnd($0.timeRangeValue).seconds)
        }) >= 6
    }, timeout: 10)
    let item = try XCTUnwrap(fixture.av.currentItem)
    func interrupt(_ type: AVAudioSession.InterruptionType) {
      NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: nil,
        userInfo: [AVAudioSessionInterruptionTypeKey: type.rawValue])
    }

    // The OS may deliver the end only after the host has explicitly
    // started output on return. It must not veto a later network recovery.
    try fixture.host.pause(command: .init(sessionId: loaded.sessionId))
    interrupt(.began)
    try await fixture.host.play(command: .init(sessionId: loaded.sessionId))
    try await AppleHostCharacterizations.waitFor { fixture.av.rate > 0 }
    interrupt(.ended)
    let position = item.currentTime().seconds
    fixture.av.pause()
    XCTAssertTrue(fixture.host.playbackIntent)
    try await AppleHostCharacterizations.waitFor {
      fixture.av.rate > 0 && item.currentTime().seconds > position + 0.1
    }
    XCTAssertTrue(fixture.av.currentItem === item)
    XCTAssertEqual(server.requests.filter { $0.path == "/baseline.m3u8" }.count, 1)

    fixture.av.pause()
    try await Task.sleep(nanoseconds: 700_000_000)
    XCTAssertEqual(fixture.av.rate, 0, "No second automatic restart at the same position")
    try fixture.host.pause(command: .init(sessionId: loaded.sessionId))
    try await fixture.host.play(command: .init(sessionId: loaded.sessionId))
    try await AppleHostCharacterizations.waitFor { fixture.av.rate > 0 }
    fixture.av.pause()
    try await Task.sleep(nanoseconds: 100_000_000)
    try fixture.host.pause(command: .init(sessionId: loaded.sessionId))
    try await Task.sleep(nanoseconds: 600_000_000)
    XCTAssertFalse(fixture.host.playbackIntent)
    XCTAssertEqual(fixture.av.rate, 0)

    // App-managed audio interruptions can arrive after KVO observed the pause.
    try await fixture.host.play(command: .init(sessionId: loaded.sessionId))
    try await AppleHostCharacterizations.waitFor { fixture.av.rate > 0 }
    fixture.av.pause()
    try await Task.sleep(nanoseconds: 100_000_000)
    interrupt(.began)
    interrupt(.ended)
    try await Task.sleep(nanoseconds: 600_000_000)
    XCTAssertEqual(fixture.av.rate, 0)
    XCTAssertTrue(fixture.av.currentItem === item)
  }

  @MainActor
  func testVodBriefBackgroundKeepsReadyItemAndHonorsPauseAndExpiry() async throws {
    let server = try bufferedVodServer()
    defer { server.close() }
    let fixture = AppleHostFixture()
    defer { fixture.host.close() }
    try fixture.host.attach()
    let loaded = try await fixture.load(AppleHostFixture.request("fast-return",
      url: server.url("/baseline.m3u8").absoluteString, format: .hls, autoplay: true))
    try await AppleHostCharacterizations.waitFor({
      !fixture.output.frames.isEmpty && fixture.av.rate > 0
    }, timeout: 10)
    let item = try XCTUnwrap(fixture.av.currentItem)
    item.preferredForwardBufferDuration = 15
    let recoveringItem = YlApplePlayerHost.PausedVod(item: item, start: Date(), recovering: true)
    XCTAssertFalse(recoveringItem.needsFreshSelection(at: recoveringItem.start.addingTimeInterval(0.99)))
    XCTAssertTrue(recoveringItem.needsFreshSelection(at: recoveringItem.start.addingTimeInterval(1)))
    recoveringItem.limitPrefetch()
    XCTAssertEqual(item.preferredForwardBufferDuration, 15)
    let deep = YlApplePlayerHost.PausedVod(item: item, start: Date(), recovering: true, bufferedHigh: true)
    deep.limitPrefetch()
    XCTAssertEqual(item.preferredForwardBufferDuration, 1)
    XCTAssertTrue(deep.needsFreshSelection(at: deep.start.addingTimeInterval(12)))
    deep.restorePrefetch()
    XCTAssertEqual(item.preferredForwardBufferDuration, 15)
    deep.limitPrefetch()
    item.preferredForwardBufferDuration = 6
    deep.restorePrefetch()
    XCTAssertEqual(item.preferredForwardBufferDuration, 6)
    item.preferredForwardBufferDuration = 15
    fixture.host.suspend(briefBackground: true)
    XCTAssertEqual(item.preferredForwardBufferDuration, 1)
    XCTAssertEqual(fixture.av.rate, 0)
    XCTAssertTrue(fixture.av.currentItem === item)
    fixture.host.resume()
    XCTAssertEqual(item.preferredForwardBufferDuration, 15)
    try await AppleHostCharacterizations.waitFor { fixture.av.rate > 0 }
    XCTAssertTrue(fixture.av.currentItem === item)
    XCTAssertEqual(server.requests.filter { $0.path == "/baseline.m3u8" }.count, 1)
    fixture.host.suspend(briefBackground: true)
    try fixture.host.pause(command: .init(sessionId: loaded.sessionId))
    fixture.host.resume()
    await fixture.settle()
    XCTAssertEqual(fixture.av.rate, 0)
    XCTAssertTrue(fixture.av.currentItem === item)
    try await fixture.host.play(command: .init(sessionId: loaded.sessionId))
    fixture.host.suspend(briefBackground: true)
    XCTAssertTrue(fixture.av.currentItem === item)
    let start = Date()
    let paused = YlApplePlayerHost.PausedVod(item: item, start: start, recovering: false)
    XCTAssertEqual(paused.lifetime, 120)
    XCTAssertFalse(paused.needsFreshSelection(at: start.addingTimeInterval(30)))
    XCTAssertTrue(paused.canReuseSession(item, at: start.addingTimeInterval(119)))
    XCTAssertFalse(paused.canReuseSession(nil, at: start))
    XCTAssertFalse(paused.canReuseSession(item, at: start.addingTimeInterval(120)))
    XCTAssertTrue(paused.canResume(item, at: start.addingTimeInterval(119)))
    XCTAssertFalse(paused.canResume(item, at: start.addingTimeInterval(120)))
    // Cross the old one-second teardown while the item is buffered.
    try await Task.sleep(nanoseconds: 1_350_000_000)
    XCTAssertTrue(fixture.av.currentItem === item)
    XCTAssertEqual(fixture.av.rate, 0)
    fixture.host.resume()
    try await AppleHostCharacterizations.waitFor { fixture.av.rate > 0 }
    XCTAssertTrue(fixture.av.currentItem === item)
    XCTAssertEqual(server.requests.filter { $0.path == "/baseline.m3u8" }.count, 1)
    fixture.host.suspend(briefBackground: true)
    fixture.host.handleMemoryWarning()
    try await AppleHostCharacterizations.waitFor { fixture.av.currentItem == nil }
    XCTAssertFalse(fixture.host.isActive)
  }

  func testVodImmutableLowVideoKeepsReaderThroughSuffixAndJoinsReopen() async throws {
    try await checkVideoContinuation(accepted: true)
  }

  func testVodImmutableLowVideoNeverAppendsFullReplacementToPublishedPrefix() async throws {
    try await checkVideoContinuation(accepted: false)
  }

  private func checkVideoContinuation(accepted: Bool, high: Bool = false) async throws {
    let origin = URL(string: "https://example.test/")!
    let prefix = Data(repeating: 0x11, count: 4096)
    let suffix = Data(repeating: 0x22, count: 4096)
    let fresh = Data(repeating: 0x33, count: 8192)
    let headers = ["Content-Length": "8192", "Accept-Ranges": "bytes",
                   "Content-Type": "video/mp4", "Cache-Control": "no-store"]
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    let config = DashLoaderProtocol.configuration { task in
      switch DashLoaderProtocol.captured.count {
      case 1:
        task.respond(prefix, headers: headers, finish: false)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
          task.client?.urlProtocol(task, didFailWithError: URLError(.networkConnectionLost))
        }
      case 2:
        DispatchQueue.global().async {
          _ = gate.wait(timeout: .now() + 5)
          if accepted {
            task.respond(suffix, status: 206, headers: ["Content-Length": "4096",
              "Content-Range": "bytes 4096-8191/8192", "Content-Type": "video/mp4"])
          } else {
            task.respond(fresh, headers: headers)
          }
        }
      default:
        task.respond(fresh, headers: headers)
      }
    }
    let proxy = try YlHlsMediaProxy(originURL: origin, headers: [:],
      configuration: .init(map: ["baseRetryDelayMs": 20]), resumeVod: true,
      immutableVideoOrigins: [origin.absoluteString],
      sessionFactory: { _, delegate, queue in URLSession(configuration: config, delegate: delegate, delegateQueue: queue) })
    defer { proxy.cancelAll() }
    let url = try proxy.proxyURL(for: origin.appendingPathComponent("video.m4s"), highVideo: high, lowVideo: !high)
    let client = URLSession(configuration: .ephemeral)
    defer { client.invalidateAndCancel() }
    if high { proxy.noteHighReserve(seconds: 9) }
    let (bytes, _) = try await client.bytes(from: url)
    var body = Data()
    var iterator = bytes.makeAsyncIterator()
    while body.count < prefix.count, let byte = try await iterator.next() { body.append(byte) }
    XCTAssertEqual(body, prefix)
    let deadline = Date().addingTimeInterval(3)
    while DashLoaderProtocol.captured.count < 2 && Date() < deadline {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertEqual(DashLoaderProtocol.captured.count, 2)
    XCTAssertEqual(DashLoaderProtocol.captured.last?.value(forHTTPHeaderField: "Range"), "bytes=4096-8191")
    XCTAssertTrue(DashLoaderProtocol.captured.allSatisfy { $0.url?.query == nil })
    if accepted {
      async let peer = URLSession.shared.data(from: url)
      while proxy.diagnosticSnapshot["joinedRequests"] == nil && Date() < deadline {
        try await Task.sleep(nanoseconds: 10_000_000)
      }
      XCTAssertEqual(proxy.diagnosticSnapshot["joinedRequests"], 1)
      gate.signal()
      while let byte = try await iterator.next() { body.append(byte) }
      let (copy, _) = try await peer
      XCTAssertEqual(body, prefix + suffix)
      XCTAssertEqual(copy, body)
    } else {
      gate.signal()
      do {
        while let byte = try await iterator.next() { body.append(byte) }
      } catch {
        XCTAssertEqual((error as NSError).domain, NSURLErrorDomain)
      }
      XCTAssertEqual(body, prefix)
    }
    XCTAssertEqual(DashLoaderProtocol.captured.count, 2)
    let (replacement, _) = try await client.data(from: url)
    XCTAssertEqual(replacement, fresh)
    XCTAssertEqual(DashLoaderProtocol.captured.count, 3)
    XCTAssertNil(DashLoaderProtocol.captured.last?.value(forHTTPHeaderField: "Range"))
    if high && accepted {
      XCTAssertNil(proxy.lossForPeak)
      XCTAssertFalse(proxy.canLimitFastRefill(at: ProcessInfo.processInfo.systemUptime, coasting: true))
    }
  }

  func testVodImmutableAudioTailContinuesOnSameReaderDuringFallback() async throws {
    let check = YlHlsMediaProxy.continueAudioTail
    XCTAssertTrue(check(8192, 7168, 9, 0, 10))
    XCTAssertFalse(check(8192, 7167, 9, 0, 10))
    XCTAssertFalse(check(4096, 3583, 9, 0, 10))
    XCTAssertFalse(check(8387, 8192, 8, 0, 10))
    XCTAssertFalse(check(8387, 8192, 11, 0, 12))
    XCTAssertFalse(check(8387, 8192, 9, nil, 10))
    XCTAssertFalse(check(8387, 8192, nil, 9, 10))
    XCTAssertFalse(check(8387, 8387, 9, 0, 10))
    try await checkFallbackAudioTail(acceptRange: true)
    try await checkFallbackAudioTail(acceptRange: false)
  }

  private func checkFallbackAudioTail(acceptRange: Bool) async throws {
    let origin = URL(string: "https://example.test/")!
    let audio = Data((0..<8387).map { UInt8(truncatingIfNeeded: $0 / 17) })
    let low = Data(repeating: 0x81, count: 64)
    let headers = ["Content-Type": "audio/mp4", "Content-Length": "8387",
                   "Accept-Ranges": "bytes", "Cache-Control": "no-store"]
    let config = DashLoaderProtocol.configuration { task in
      switch DashLoaderProtocol.captured.count {
      case 1:
        task.client?.urlProtocol(task, didFailWithError: URLError(.networkConnectionLost))
      case 2:
        task.respond(low, headers: ["Content-Length": "64", "Content-Type": "video/mp4"])
      case 3:
        task.respond(audio.prefix(8192), headers: headers, finish: false)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
          task.client?.urlProtocol(task, didFailWithError: URLError(.networkConnectionLost))
        }
      case 4 where acceptRange:
        task.respond(audio.suffix(195), status: 206, headers: ["Content-Length": "195",
          "Content-Range": "bytes 8192-8386/8387", "Content-Type": "audio/mp4"])
      default:
        task.respond(Data(repeating: 0xee, count: audio.count), headers: headers)
      }
    }
    let proxy = try YlHlsMediaProxy(originURL: origin, headers: [:],
      configuration: .init(map: ["maxRetries": 2, "baseRetryDelayMs": 20]), resumeVod: true,
      immutableVideoOrigins: [origin.absoluteString], immutableAudioOrigins: [origin.absoluteString],
      sessionFactory: { _, delegate, queue in URLSession(configuration: config, delegate: delegate, delegateQueue: queue) })
    defer { proxy.cancelAll() }
    let client = URLSession(configuration: .ephemeral)
    defer { client.invalidateAndCancel() }
    let videoURL = try proxy.proxyURL(for: origin.appendingPathComponent("low.m4s"), lowVideo: true)
    let audioURL = try proxy.proxyURL(for: origin.appendingPathComponent("audio.m4s"), alternateAudio: true)
    let (video, _) = try await client.data(from: videoURL)
    XCTAssertEqual(video, low)
    XCTAssertNotNil(proxy.videoRecoveryTime(for: origin))
    let (stream, _) = try await client.bytes(from: audioURL)
    var received = Data()
    do {
      for try await byte in stream { received.append(byte) }
      XCTAssertTrue(acceptRange)
    } catch {
      XCTAssertFalse(acceptRange)
    }
    XCTAssertEqual(received, acceptRange ? audio : Data(audio.prefix(8192)))
    XCTAssertEqual(DashLoaderProtocol.captured.count, 4)
    XCTAssertEqual(DashLoaderProtocol.captured.last?.value(forHTTPHeaderField: "Range"), "bytes=8192-8386")
    XCTAssertNil(DashLoaderProtocol.captured.last?.value(forHTTPHeaderField: "If-Range"))
  }

  func testVodImmutableAudioTailRetryCanJoinWithoutVideoLoss() async throws {
    try await checkAudioRetry(join: true, audioOnly: true)
  }

  func testVodSlowLowSuffixRecoveryGraceIsShortLivedAndCapped() {
    func grace(_ recovery: TimeInterval?, _ now: TimeInterval, cap: Int = 8_000, base: Int = 500) -> Int64 {
      YlHlsMediaProxy.lowSuffixGrace(
        configuration: .init(map: ["maxRetryDelayMs": cap, "baseRetryDelayMs": base]),
        delay: 1_000, lastRecovery: recovery, now: now)
    }
    XCTAssertEqual(grace(nil, 7), 0)
    XCTAssertEqual(grace(7, 6), 0)
    XCTAssertEqual(grace(7, 7), 500)
    XCTAssertEqual(grace(7, 18.999), 500)
    XCTAssertEqual(grace(7, 19), 0)
    XCTAssertEqual(grace(7, 8, base: 100), 100)
    XCTAssertEqual(grace(7, 8, cap: 1_100), 100)
    XCTAssertEqual(grace(7, 8, cap: 1_000), 0)
  }

  func testVodLowVideoSuffixJoinNeedsDeepRecentReserveAndRetryBudget() {
    func wait(_ reserve: Double, age: Double = 0, cap: Int = 8_000) -> Int64 {
      YlHlsMediaProxy.lowVideoJoinMs(configuration: .init(map: ["maxRetryDelayMs": cap]),
        scheduledMs: 1_000, reserve: reserve, age: age)
    }
    XCTAssertEqual(wait(6.5, age: 0.5), 1_500)
    XCTAssertEqual(wait(6.49, age: 0.5), 0)
    XCTAssertEqual(wait(9, age: 0.6), 0)
    XCTAssertEqual(wait(9, age: -1), 0)
    XCTAssertEqual(wait(.infinity), 0)
    XCTAssertEqual(wait(9, cap: 1_100), 100)
    XCTAssertEqual(wait(9, cap: 1_000), 0)
  }

  func testVodLowVideoReopenJoinsSecondSuffixBeforeDownloadingMoreBytes() async throws {
    try await checkLowRetryJoin(prefixSent: true)
  }

  func testVodLowVideoReopenJoinsUnansweredRetryBeforeBodyStarts() async throws {
    try await checkLowRetryJoin(prefixSent: false)
  }

  private func checkLowRetryJoin(prefixSent: Bool) async throws {
    let origin = URL(string: "https://example.test/")!
    let prefix = Data(repeating: 0x11, count: 4096)
    let suffix = Data(repeating: 0x22, count: 4096)
    let headers = ["Content-Length": "8192", "Accept-Ranges": "bytes",
                   "Content-Type": "video/mp4", "Cache-Control": "no-store"]
    let config = DashLoaderProtocol.configuration { task in
      switch DashLoaderProtocol.captured.count {
      case 1:
        if prefixSent { task.respond(prefix, headers: headers, finish: false) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
          task.client?.urlProtocol(task, didFailWithError: URLError(.networkConnectionLost))
        }
      case 2:
        task.client?.urlProtocol(task, didFailWithError: URLError(.networkConnectionLost))
      case 3 where !prefixSent:
        task.respond(prefix + suffix, headers: headers)
      case 3:
        task.respond(suffix, status: 206, headers: ["Content-Length": "4096",
          "Content-Range": "bytes 4096-8191/8192", "Content-Type": "video/mp4"])
      default:
        task.respond(Data(repeating: 0x33, count: 8192), headers: headers)
      }
    }
    let proxy = try YlHlsMediaProxy(originURL: origin, headers: [:],
      configuration: .init(map: ["baseRetryDelayMs": 100]), resumeVod: true,
      immutableVideoOrigins: [origin.absoluteString],
      sessionFactory: { _, delegate, queue in URLSession(configuration: config, delegate: delegate, delegateQueue: queue) })
    defer { proxy.cancelAll() }
    let url = try proxy.proxyURL(for: origin.appendingPathComponent("video.m4s"), lowVideo: true)
    let client = URLSession(configuration: .ephemeral)
    defer { client.invalidateAndCancel() }
    proxy.noteAudioReserve(seconds: 8)
    async let first = client.data(from: url)
    let deadline = Date().addingTimeInterval(3)
    while proxy.diagnosticSnapshot["lowVideoJoinWaits"] == nil && Date() < deadline {
      proxy.noteAudioReserve(seconds: 8)
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertEqual(proxy.diagnosticSnapshot["lowVideoJoinWaits"], 1)
    XCTAssertEqual(DashLoaderProtocol.captured.count, 2)
    let (copy, _) = try await URLSession.shared.data(from: url)
    let (body, _) = try await first
    XCTAssertEqual(proxy.diagnosticSnapshot["joinedRequests"], 1)
    XCTAssertEqual(body, prefix + suffix)
    XCTAssertEqual(copy, body)
    let range = prefixSent ? "bytes=4096-8191" : nil
    XCTAssertEqual(DashLoaderProtocol.captured.map { $0.value(forHTTPHeaderField: "Range") },
                   [nil, range, range])
    let (replacement, _) = try await client.data(from: url)
    XCTAssertEqual(replacement, Data(repeating: 0x33, count: 8192))
    XCTAssertEqual(DashLoaderProtocol.captured.count, 4)
  }

  func testVodSlowerHighReadRestoresRefillBeforeTheReadWindowRunsOut() {
    func target(_ current: Double, ahead: Double, high: Bool = true, recovering: Bool = false,
                limited: Bool = false, slow: Bool = false, window: Double = 15) -> Double {
      YlAvPlayerStatePolicy.hlsRefillTarget(high: 18.75, minimum: 10, current: current,
        ahead: ahead, recovering: recovering, limitAlternateAudio: limited, highWithAudio: high,
        slowHighRead: slow, readWindow: window)
    }
    XCTAssertEqual(target(13.625, ahead: 15.25), 13.625)
    XCTAssertEqual(target(13.625, ahead: 15), 16.625)
    XCTAssertEqual(target(13.625, ahead: 15, window: 0), 13.625)
    XCTAssertEqual(target(13.625, ahead: 16, window: 30), 13.625)
    XCTAssertEqual(target(13.625, ahead: 15, high: false), 18.75)
    XCTAssertEqual(target(13.625, ahead: 15, recovering: true), 12.5)
    XCTAssertEqual(target(13.625, ahead: 15, limited: true), 10)
    XCTAssertEqual(target(16.625, ahead: 14, slow: true), 16.625)
    XCTAssertEqual(target(16.625, ahead: 13, slow: true), 10)
  }

  func testVodImmutableHighPrefixUsesOneBoundedReservationAndResumesExactly() async throws {
    let origin = URL(string: "https://example.test/")!
    let scope = try YlManagedBufferLedger(maxBytes: 1024 * 1024).makeScope(maxBytes: nil)
    let prefix = Data(repeating: 0x15, count: 48 * 1024)
    let suffix = Data(repeating: 0x42, count: 80 * 1024)
    let config = DashLoaderProtocol.configuration { task in
      if let range = task.request.value(forHTTPHeaderField: "Range") {
        XCTAssertEqual(range, "bytes=49152-131071")
        task.respond(suffix, status: 206, headers: ["Content-Length": "81920",
          "Content-Range": "bytes 49152-131071/131072", "Content-Type": "video/mp4"])
      } else {
        let length = task.request.url?.lastPathComponent == "oversize.m4s" ? 131073 : 131072
        task.respond(prefix, headers: ["Content-Length": String(length), "Content-Type": "video/mp4",
          "Accept-Ranges": "bytes", "Cache-Control": "no-store"], finish: false)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
          task.client?.urlProtocol(task, didFailWithError: URLError(.networkConnectionLost))
        }
      }
    }
    let proxy = try YlHlsMediaProxy(originURL: origin, headers: [:], configuration: .init(map: [:]),
      trafficScope: scope, resumeVod: true, immutableVideoOrigins: [origin.absoluteString],
      sessionFactory: { _, delegate, queue in URLSession(configuration: config, delegate: delegate, delegateQueue: queue) })
    defer { proxy.cancelAll() }
    let client = URLSession(configuration: .ephemeral)
    defer { client.invalidateAndCancel() }
    for name in ["oversize.m4s", "ordinary.m4s", "high.m4s"] {
      let url = try proxy.proxyURL(for: origin.appendingPathComponent(name), highVideo: name != "ordinary.m4s")
      do {
        _ = try await client.data(from: url)
        XCTFail("Truncated high video must fail")
      } catch {
        XCTAssertEqual((error as NSError).domain, NSURLErrorDomain)
      }
      XCTAssertEqual(scope.ledger.snapshot.currentBytes, name == "high.m4s" ? 131072 : 0)
      if name == "high.m4s" {
        let (body, _) = try await client.data(from: url)
        XCTAssertEqual(body, prefix + suffix)
      }
    }
    XCTAssertEqual(DashLoaderProtocol.captured.count, 4)
    XCTAssertEqual(scope.networkBytesReceived, 3 * 49152 + 81920)
  }

  func testVodHighVideoContinuesThroughLossAndSharesValidatedSuffix() async throws {
    try await checkVideoContinuation(accepted: true, high: true)
  }

  func testVodHighVideoRejectsReplacementAfterPublishingPrefix() async throws {
    try await checkVideoContinuation(accepted: false, high: true)
  }

  func testVodHighTailReopenUsesSameLiveTransfer() async throws {
    try await checkHighTailReopen(.immediate)
  }

  func testVodHighTailHandoffExpiresToExactSuffix() async throws {
    try await checkHighTailReopen(.expired)
  }

  func testVodHighTailReleasesReservationWhenSwitchingToLow() async throws {
    try await checkHighTailReopen(.switchToLow)
  }

  func testVodHighTailRequiresRecentProgressAndBoundedRemainder() {
    func eligible(_ received: Int, _ length: Int, idle: TimeInterval = 0) -> Bool {
      YlHlsMediaProxy.canHandOffTail(received: received, length: length, idle: idle)
    }
    XCTAssertTrue(eligible(49152, 65536, idle: 0.249))
    XCTAssertFalse(eligible(49151, 65536))
    XCTAssertFalse(eligible(100000, 120000))
    XCTAssertFalse(eligible(65536, 65536))
    XCTAssertFalse(eligible(65537, 65536))
    XCTAssertFalse(eligible(65535, 65536, idle: 0.25))
    XCTAssertFalse(eligible(65535, 65536, idle: -0.01))
  }

  func testVodEarlyHighYieldNeedsSlowTransferAndFreshDeepReserve() {
    func eligible(_ elapsed: TimeInterval, _ bytes: Int, reserve: Double = 6.25, age: Double = 0.25) -> Bool {
      YlHlsMediaProxy.earlyHighYield(elapsed: elapsed, received: bytes, length: 70000, reserve: reserve, age: age)
    }
    XCTAssertTrue(eligible(0.25, 10000))
    XCTAssertFalse(eligible(0.25, 10001))
    XCTAssertFalse(eligible(0.249, 5000))
    XCTAssertFalse(eligible(0.5, 5000))
    XCTAssertFalse(eligible(0.3, 0))
    XCTAssertFalse(eligible(0.3, 5000, reserve: 6.24))
    XCTAssertFalse(eligible(0.3, 5000, reserve: 8, age: 0.6))

    func steady(_ elapsed: Double, _ bytes: Int, reserve: Double = 6.25) -> Bool {
      YlHlsMediaProxy.earlyHighYield(elapsed: elapsed, received: bytes, length: 70000,
        reserve: reserve, age: 0.25, refilled: true, recovering: false)
    }
    XCTAssertFalse(steady(0.399, 12000))
    XCTAssertTrue(steady(0.25, 10000, reserve: 8.25))
    XCTAssertFalse(steady(0.249, 9000, reserve: 8.25))
    XCTAssertFalse(steady(0.25, 10000, reserve: 8.249))
    XCTAssertFalse(steady(0.25, 10001, reserve: 8.25))
    XCTAssertFalse(YlHlsMediaProxy.earlyHighYield(elapsed: 0.25, received: 10000, length: 70000,
      reserve: 8.25, age: 0.25, refilled: false, recovering: false))
    XCTAssertTrue(steady(0.4, 16000))
    XCTAssertTrue(steady(0.48, 13000))
    XCTAssertFalse(steady(0.48, 13000, reserve: 6.24))
    XCTAssertFalse(steady(0.4, 16001))
    XCTAssertFalse(steady(0.5, 12000))
  }

  private enum HighTailReopen { case immediate, expired, switchToLow }

  private func checkHighTailReopen(_ mode: HighTailReopen) async throws {
    let origin = URL(string: "https://example.test/")!
    let scope = try YlManagedBufferLedger(maxBytes: 1024 * 1024).makeScope(maxBytes: nil)
    let data = Data((0..<65536).map { UInt8(truncatingIfNeeded: $0 / 239) })
    let headers = ["Content-Type": "video/mp4", "Content-Length": "65536",
                   "Accept-Ranges": "bytes", "Cache-Control": "no-store"]
    let lock = NSLock()
    var held: DashLoaderProtocol?
    let config = DashLoaderProtocol.configuration { task in
      if DashLoaderProtocol.captured.count == 1 {
        lock.withLock { held = task }
        task.respond(data.prefix(53248), headers: headers, finish: false)
      } else if let range = task.request.value(forHTTPHeaderField: "Range"),
                let start = Int(range.dropFirst(6).prefix(while: { $0.isNumber })) {
        task.respond(Data(data.dropFirst(start)), status: 206, headers: [
          "Content-Length": String(data.count - start), "Content-Type": "video/mp4",
          "Content-Range": "bytes \(start)-65535/65536"])
      } else {
        task.respond(data, headers: headers)
      }
    }
    let proxy = try YlHlsMediaProxy(originURL: origin, headers: [:], configuration: .init(map: [:]),
      trafficScope: scope, resumeVod: true, immutableVideoOrigins: [origin.absoluteString],
      sessionFactory: { _, delegate, queue in URLSession(configuration: config, delegate: delegate, delegateQueue: queue) })
    defer { proxy.cancelAll() }
    let high = try proxy.proxyURL(for: origin.appendingPathComponent("high.m4s"), highVideo: true)
    let client = URLSession(configuration: .ephemeral)
    let (stream, _) = try await client.bytes(from: high)
    var iterator = stream.makeAsyncIterator()
    let byte = try await iterator.next()
    XCTAssertEqual(byte, data.first)
    let task = try XCTUnwrap(lock.withLock { held })
    client.invalidateAndCancel()
    // Drive the socket until the proxy has observed the first reader leaving.
    var sent = 53248
    for _ in 0..<8 {
      try await Task.sleep(nanoseconds: 15_000_000)
      if proxy.diagnosticSnapshot["activeConnections"] == 0 { break }
      task.client?.urlProtocol(task, didLoad: data.subdata(in: sent..<(sent + 1024)))
      sent += 1024
    }
    XCTAssertEqual(proxy.diagnosticSnapshot["activeConnections"], 0)
    if mode == .expired {
      try await Task.sleep(nanoseconds: 300_000_000)
      XCTAssertEqual(proxy.diagnosticSnapshot["activeTasks"], 0)
      let (body, _) = try await URLSession.shared.data(from: high)
      XCTAssertEqual(body, data)
      XCTAssertEqual(DashLoaderProtocol.captured.last?.value(forHTTPHeaderField: "Range"), "bytes=\(sent)-65535")
      XCTAssertEqual(scope.networkBytesReceived, 65536)
      return
    }
    if mode == .switchToLow {
      let low = try proxy.proxyURL(for: origin.appendingPathComponent("low.m4s"), lowVideo: true)
      _ = try await URLSession.shared.data(from: low)
      _ = try await URLSession.shared.data(from: high)
      XCTAssertEqual(DashLoaderProtocol.captured.count, 3)
      XCTAssertTrue(DashLoaderProtocol.captured.allSatisfy { $0.value(forHTTPHeaderField: "Range") == nil })
      return
    }
    let (replacement, _) = try await URLSession.shared.bytes(from: high)
    if DashLoaderProtocol.captured.count == 1 {
      task.client?.urlProtocol(task, didLoad: data.subdata(in: sent..<data.count))
      task.client?.urlProtocolDidFinishLoading(task)
    }
    var body = Data()
    for try await part in replacement { body.append(part) }
    XCTAssertEqual(body, data)
    XCTAssertEqual(DashLoaderProtocol.captured.count, 1)
    XCTAssertEqual(scope.networkBytesReceived, 65536)
    // After completion a new GET must reach the origin.
    _ = try await URLSession.shared.data(from: high)
    XCTAssertEqual(DashLoaderProtocol.captured.count, 2)
  }

  func testVodAudioRetryDoesNotHoldUpInterruptedHighReopen() async throws {
    try await checkAudioDuringHighReopen(suffix: false)
  }

  func testVodProgressingHighSuffixGetsPriorityUntilReserveFalls() async throws {
    try await checkAudioDuringHighReopen(suffix: true)
    try await checkAudioDuringHighReopen(suffix: true, streamPrefix: true)
    try await checkAudioDuringHighReopen(suffix: true, streamPrefix: true, rebuilding: true)
  }

  private func checkAudioDuringHighReopen(suffix: Bool, streamPrefix: Bool = false,
                                          rebuilding: Bool = false) async throws {
    let origin = URL(string: "https://example.test/")!
    let lock = NSLock()
    var held: DashLoaderProtocol?
    let config = DashLoaderProtocol.configuration { task in
      if let range = task.request.value(forHTTPHeaderField: "Range") {
        XCTAssertEqual(range, "bytes=1-8191")
        lock.withLock { held = task }
        task.respond(Data([3]), status: 206, headers: ["Content-Length": "8191",
          "Content-Range": "bytes 1-8191/8192", "Content-Type": "video/mp4"], finish: false)
      } else if task.request.url?.lastPathComponent == "high.m4s" {
        lock.withLock { held = task }
        task.respond(Data([1]), headers: ["Content-Length": "8192", "Content-Type": "video/mp4",
          "Accept-Ranges": "bytes", "Cache-Control": "no-store"], finish: false)
      } else if !suffix && DashLoaderProtocol.captured.count < 4 {
        task.client?.urlProtocol(task, didFailWithError: URLError(.networkConnectionLost))
      } else {
        task.respond(Data([2]), headers: ["Content-Length": "1", "Content-Type": "audio/mp4"])
      }
    }
    let proxy = try YlHlsMediaProxy(originURL: origin, headers: [:],
      configuration: .init(map: ["baseRetryDelayMs": 50]), resumeVod: true,
      immutableVideoOrigins: [origin.absoluteString], immutableAudioOrigins: [origin.absoluteString],
      sessionFactory: { _, delegate, queue in URLSession(configuration: config, delegate: delegate, delegateQueue: queue) })
    defer { proxy.cancelAll() }
    if rebuilding {
      _ = proxy.retireVodTimeline(pausedFor: 20, rebuildUntil: ProcessInfo.processInfo.systemUptime + 15)
    }
    let client = URLSession(configuration: .ephemeral)
    defer { client.invalidateAndCancel() }
    let high = try proxy.proxyURL(for: origin.appendingPathComponent("high.m4s"), highVideo: true)
    let audio = try proxy.proxyURL(for: origin.appendingPathComponent("audio.m4s"), alternateAudio: true)
    let (stream, _) = try await client.bytes(from: high)
    var iterator = stream.makeAsyncIterator()
    let first = try await iterator.next()
    XCTAssertEqual(first, 1)
    let task = try XCTUnwrap(lock.withLock { held })
    proxy.noteHighReserve(seconds: 9)
    task.client?.urlProtocol(task, didFailWithError: URLError(.networkConnectionLost))
    do {
      while try await iterator.next() != nil {}
      XCTFail("Truncated high response must close")
    } catch {
      XCTAssertEqual((error as NSError).domain, NSURLErrorDomain)
    }
    XCTAssertTrue(proxy.recoveringHigh)
    proxy.noteAudioReserve(seconds: 9)
    if suffix {
      proxy.noteHighReserve(seconds: rebuilding ? 0 : (streamPrefix ? 9 : 3))
      var live: URLSession.AsyncBytes.AsyncIterator?
      if streamPrefix {
        // A validated prefix and the first byte of the 206 must reach
        // the player before the upstream body finishes.
        let (reopened, response) = try await client.bytes(for: URLRequest(url: high, timeoutInterval: 3))
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(response.expectedContentLength, 8192)
        var bytes = reopened.makeAsyncIterator()
        let firstTwo = try await [bytes.next(), bytes.next()]
        XCTAssertEqual(firstTwo, [1, 3])
        live = bytes
      }
      async let video = client.data(from: high)
      let deadline = Date().addingTimeInterval(2)
      let ready = streamPrefix ? "joinedRequests" : "receivedBodyBytes"
      while proxy.diagnosticSnapshot[ready] != (streamPrefix ? 1 : 2) && Date() < deadline {
        try await Task.sleep(nanoseconds: 5_000_000)
      }
      XCTAssertEqual(proxy.diagnosticSnapshot["joinedRequests"] ?? 0, streamPrefix ? 1 : 0)
      XCTAssertEqual(proxy.diagnosticSnapshot["receivedBodyBytes"], 2)
      let pending = try XCTUnwrap(lock.withLock { held })
      // The audio map and media both have an m4s extension. Only the
      // media should spend the single yield on the in-flight video.
      let map = try proxy.proxyURL(for: origin.appendingPathComponent("setup.m4s"),
        alternateAudio: true, audioInitialization: true)
      proxy.noteHighReserve(seconds: 9)
      let (setup, _) = try await client.data(from: map)
      XCTAssertEqual(setup, Data([2]))
      XCTAssertNil(proxy.diagnosticSnapshot["audioYields"])
      XCTAssertNil(DashLoaderProtocol.captured.last?.url?.query)
      pending.client?.urlProtocol(pending, didLoad: Data([4]))
      // The suffix can still finish when less than the ordinary
      // six-second cushion is left. Audio is released at two seconds.
      proxy.noteHighReserve(seconds: 3)
      async let sound = client.data(from: audio)
      while proxy.diagnosticSnapshot["audioYields"] == nil && Date() < deadline {
        try await Task.sleep(nanoseconds: 5_000_000)
      }
      XCTAssertEqual(proxy.diagnosticSnapshot["audioYields"], 1)
      XCTAssertEqual(DashLoaderProtocol.captured.count, 3)
      proxy.noteHighReserve(seconds: 2)
      let (audioData, _) = try await sound
      XCTAssertEqual(audioData, Data([2]))
      let tail = Data(repeating: 4, count: 8189)
      pending.client?.urlProtocol(pending, didLoad: tail)
      pending.client?.urlProtocolDidFinishLoading(pending)
      let (videoData, _) = try await video
      XCTAssertEqual(videoData, Data([1, 3, 4]) + tail)
      if var bytes = live {
        var rest = Data()
        while let byte = try await bytes.next() { rest.append(byte) }
        XCTAssertEqual(rest, Data([4]) + tail)
      }
      XCTAssertEqual(DashLoaderProtocol.captured.count, 4)
      return
    }
    let (body, _) = try await client.data(from: audio)
    XCTAssertEqual(body, Data([2]))
    XCTAssertEqual(DashLoaderProtocol.captured.count, 4)
    XCTAssertEqual(proxy.diagnosticSnapshot["audioJoinWaits"] ?? 0, 0)
  }

  @MainActor func testVodSurfaceRebuildsOnlyInvalidLayerAfterBackground() throws {
    let center = NotificationCenter()
    var invalid = false
    let renderer = YlSampleBufferVideoRenderer(center: center, requiresFlush: { _ in invalid })
    defer { renderer.dispose() }
    let container = CALayer()
    renderer.attach(container)
    let initial = try XCTUnwrap(container.sublayers?.first as? AVSampleBufferDisplayLayer)
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
    XCTAssertTrue(container.sublayers?.first === initial)

    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    invalid = true
    var buffer: CVPixelBuffer?
    XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA,
      [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer), kCVReturnSuccess)
    let pixel = try XCTUnwrap(buffer)
    weak var previous: NSObject?
    weak var latest: NSObject?
    autoreleasepool {
      let first = NSObject(), second = NSObject()
      previous = first
      latest = second
      renderer.publish(pixel, retaining: first)
      renderer.publish(pixel, retaining: second)
    }
    XCTAssertNil(previous)
    XCTAssertNotNil(latest)
    XCTAssertTrue(container.sublayers?.first === initial)
    center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
    let replacement = try XCTUnwrap(container.sublayers?.first as? AVSampleBufferDisplayLayer)
    XCTAssertNil(initial.superlayer)
    XCTAssertFalse(initial === replacement)
    XCTAssertNotNil(latest)
    center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
    XCTAssertTrue(container.sublayers?.first === replacement)
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    invalid = false
    XCTAssertFalse(renderer.recoverFailedReplay(replacement))
    center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
    XCTAssertFalse(renderer.recoverFailedReplay(initial))
    XCTAssertTrue(renderer.recoverFailedReplay(replacement))
    let replay = try XCTUnwrap(container.sublayers?.first as? AVSampleBufferDisplayLayer)
    XCTAssertFalse(renderer.recoverFailedReplay(replacement))
    XCTAssertFalse(renderer.recoverFailedReplay(replay))
    XCTAssertNotNil(latest)
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
    renderer.publish(pixel)
    XCTAssertFalse(renderer.recoverFailedReplay(replay))
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    renderer.detach(container)
    center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
    XCTAssertNil(replay.superlayer)
    XCTAssertNil(replacement.superlayer)
    XCTAssertTrue(container.sublayers?.isEmpty ?? true)
  }

  func testVodDelayedHighReadMeasuresTransferAfterYieldToAudio() async throws {
    let origin = URL(string: "https://example.test/")!
    let config = DashLoaderProtocol.configuration { task in
      let delays = ["first.m4s": 1.05, "second.m4s": 0.6]
      let delay = delays[task.request.url?.lastPathComponent ?? ""] ?? 0
      DispatchQueue.global().asyncAfter(deadline: .now() + delay) {
        task.respond(Data([1]), headers: ["Content-Length": "1"])
      }
    }
    let proxy = try YlHlsMediaProxy(originURL: origin, headers: [:],
      configuration: .init(map: [:]), resumeVod: true, immutableVideoOrigins: [origin.absoluteString],
      sessionFactory: { _, delegate, queue in URLSession(configuration: config, delegate: delegate, delegateQueue: queue) })
    defer { proxy.cancelAll() }
    let client = URLSession(configuration: .ephemeral)
    defer { client.invalidateAndCancel() }
    let first = try proxy.proxyURL(for: origin.appendingPathComponent("first.m4s"), highVideo: true)
    let audio = try proxy.proxyURL(for: origin.appendingPathComponent("audio.m4s"), alternateAudio: true)
    let second = try proxy.proxyURL(for: origin.appendingPathComponent("second.m4s"), highVideo: true)
    _ = try await client.data(from: first)
    _ = try await client.data(from: audio)
    proxy.noteHighReserve(seconds: 9)
    _ = try await client.data(from: second)
    let deadline = Date().addingTimeInterval(1)
    while proxy.diagnosticSnapshot["activeTasks"] != 0 && Date() < deadline {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertEqual(proxy.diagnosticSnapshot["videoYields"], 1)
    XCTAssertTrue(proxy.needsHighHeadroom(now: ProcessInfo.processInfo.systemUptime))
    XCTAssertEqual(DashLoaderProtocol.captured.count, 3)
  }

  func testVodRefilledAudioProtectsOnlyHighReadsAtRiskOfTimeout() async throws {
    func eligible(_ bytes: Int, reserve: Double = 4.25, age: Double = 0.25) -> Bool {
      YlHlsMediaProxy.earlyHighYield(elapsed: 0.25, received: bytes, length: 65536,
                                     reserve: reserve, age: age, refilled: true)
    }
    XCTAssertTrue(eligible(8192))
    XCTAssertFalse(eligible(8193))
    XCTAssertFalse(eligible(8192, reserve: 4.249))
    XCTAssertFalse(eligible(8192, reserve: 8, age: 0.6))
    XCTAssertFalse(eligible(0))
    XCTAssertFalse(eligible(65536))

    // A prior low suffix finished without publishing a transport
    // failure. The ordinary high GET has no playable sample yet.
    let origin = URL(string: "https://example.test/")!
    let lock = NSLock()
    var held: DashLoaderProtocol?
    let config = DashLoaderProtocol.configuration { task in
      if task.request.url?.lastPathComponent == "high.m4s" {
        lock.withLock { held = task }
        task.respond(Data([1]), headers: ["Content-Length": "16", "Content-Type": "video/mp4",
          "Accept-Ranges": "bytes", "Cache-Control": "no-store"], finish: false)
      } else {
        task.respond(Data([2]), headers: ["Content-Length": "1", "Content-Type": "video/mp4"])
      }
    }
    let proxy = try YlHlsMediaProxy(originURL: origin, headers: [:], configuration: .init(map: [:]),
      resumeVod: true, immutableVideoOrigins: [origin.absoluteString], immutableAudioOrigins: [origin.absoluteString],
      sessionFactory: { _, delegate, queue in URLSession(configuration: config, delegate: delegate, delegateQueue: queue) })
    defer { proxy.cancelAll() }
    _ = proxy.retireVodTimeline(pausedFor: 25, rebuildUntil: ProcessInfo.processInfo.systemUptime + 15)
    let client = URLSession(configuration: .ephemeral)
    defer { client.invalidateAndCancel() }
    let url = try proxy.proxyURL(for: origin.appendingPathComponent("high.m4s"), highVideo: true)
    let audio = try (1...3).map { index in
      try proxy.proxyURL(for: origin.appendingPathComponent("audio-\(index).m4s"), alternateAudio: true)
    }
    let (stream, _) = try await client.bytes(from: url)
    var iterator = stream.makeAsyncIterator()
    let first = try await iterator.next()
    XCTAssertEqual(first, 1)
    for segment in audio.prefix(2) { _ = try await client.data(from: segment) }
    XCTAssertNil(proxy.diagnosticSnapshot["audioYields"])
    let video = try XCTUnwrap(lock.withLock { held })
    try await Task.sleep(nanoseconds: 550_000_000)
    video.client?.urlProtocol(video, didLoad: Data([3]))
    let next = try await iterator.next()
    XCTAssertEqual(next, 3)
    async let pending = client.data(from: audio[2])
    let deadline = Date().addingTimeInterval(1)
    while proxy.diagnosticSnapshot["audioYields"] == nil && Date() < deadline {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertEqual(proxy.diagnosticSnapshot["audioYields"], 1)
    video.client?.urlProtocol(video, didLoad: Data(repeating: 4, count: 14))
    video.client?.urlProtocolDidFinishLoading(video)
    let (body, _) = try await pending
    XCTAssertEqual(body, Data([2]))
    XCTAssertEqual(DashLoaderProtocol.captured.count, 4)
  }

  func testVodRetriedHighPrefixReopensOnSameTransfer() async throws {
    try await checkRetriedPrefix(audio: false)
  }

  func testVodRetriedAudioPrefixSurvivesDelayedReopen() async throws {
    try await checkRetriedPrefix(audio: true)
  }

  func testVodRetriedAudioHandoffExpiresToExactRange() async throws {
    try await checkRetriedPrefix(audio: true, expire: true)
  }

  private func checkRetriedPrefix(audio: Bool, expire: Bool = false) async throws {
    let origin = URL(string: "https://example.test/")!
    let data = Data((0..<16384).map { UInt8(truncatingIfNeeded: $0 / 19) })
    let mime = audio ? "audio/mp4" : "video/mp4"
    let headers = ["Content-Type": mime, "Content-Length": "16384",
                   "Accept-Ranges": "bytes", "Cache-Control": "no-store"]
    let scope = try YlManagedBufferLedger(maxBytes: 65536).makeScope(maxBytes: nil)
    let lock = NSLock()
    var held: DashLoaderProtocol?
    let config = DashLoaderProtocol.configuration { task in
      switch DashLoaderProtocol.captured.count {
      case 1, 2:
        task.client?.urlProtocol(task, didFailWithError: URLError(.networkConnectionLost))
      case 3:
        lock.withLock { held = task }
        task.respond(data.prefix(1024), headers: headers, finish: false)
      default:
        if let range = task.request.value(forHTTPHeaderField: "Range"),
           let start = Int(range.dropFirst(6).prefix(while: { $0.isNumber })) {
          task.respond(Data(data.dropFirst(start)), status: 206, headers: [
            "Content-Length": String(data.count - start), "Content-Type": mime,
            "Content-Range": "bytes \(start)-16383/16384"])
        } else {
          task.respond(data, headers: headers)
        }
      }
    }
    let proxy = try YlHlsMediaProxy(originURL: origin, headers: [:],
      configuration: .init(map: ["baseRetryDelayMs": 20]), trafficScope: scope, resumeVod: true,
      immutableVideoOrigins: [origin.absoluteString], immutableAudioOrigins: [origin.absoluteString],
      sessionFactory: { _, delegate, queue in URLSession(configuration: config, delegate: delegate, delegateQueue: queue) })
    defer { proxy.cancelAll() }
    let url = try proxy.proxyURL(for: origin.appendingPathComponent("track.m4s"), alternateAudio: audio, highVideo: !audio)
    let client = URLSession(configuration: .ephemeral)
    let (stream, _) = try await client.bytes(from: url)
    var iterator = stream.makeAsyncIterator()
    let first = try await iterator.next()
    XCTAssertEqual(first, data.first)
    let task = try XCTUnwrap(lock.withLock { held })
    client.invalidateAndCancel()
    var sent = 1024
    for _ in 0..<8 {
      try await Task.sleep(nanoseconds: 15_000_000)
      if proxy.diagnosticSnapshot["activeConnections"] == 0 { break }
      task.client?.urlProtocol(task, didLoad: data.subdata(in: sent..<(sent + 512)))
      sent += 512
    }
    XCTAssertEqual(proxy.diagnosticSnapshot["activeConnections"], 0)
    if audio { try await Task.sleep(nanoseconds: expire ? 850_000_000 : 450_000_000) }
    if expire {
      XCTAssertEqual(proxy.diagnosticSnapshot["activeTasks"], 0)
      let (body, _) = try await URLSession.shared.data(from: url)
      XCTAssertEqual(body, data)
      XCTAssertEqual(DashLoaderProtocol.captured.last?.value(forHTTPHeaderField: "Range"), "bytes=\(sent)-16383")
    } else {
      let (replacement, _) = try await URLSession.shared.bytes(from: url)
      if DashLoaderProtocol.captured.count == 3 {
        task.client?.urlProtocol(task, didLoad: data.subdata(in: sent..<data.count))
        task.client?.urlProtocolDidFinishLoading(task)
      }
      var body = Data()
      for try await byte in replacement { body.append(byte) }
      XCTAssertEqual(body, data)
      XCTAssertEqual(DashLoaderProtocol.captured.count, 3)
    }
    XCTAssertEqual(scope.networkBytesReceived, 16384)
    _ = try await URLSession.shared.data(from: url)
    XCTAssertNil(DashLoaderProtocol.captured.last?.value(forHTTPHeaderField: "Range"))
    XCTAssertEqual(DashLoaderProtocol.captured.count, expire ? 5 : 4)
  }

  func testVodRefilledAudioJustBeforeNormalCheckRequiresFullYieldBudget() {
    func eligible(_ elapsed: TimeInterval, reserve: Double = 3.5, refilled: Bool = true,
                  received: Int = 8192) -> Bool {
      YlHlsMediaProxy.earlyHighYield(elapsed: elapsed, received: received, length: 65536,
                                     reserve: reserve, age: 0.25, refilled: refilled)
    }
    // A short audio fragment ends just before the next audio group.
    // The video has only just started sending bytes at this point.
    XCTAssertTrue(eligible(0.125, reserve: 4.25, received: 4096))
    XCTAssertTrue(eligible(0.173, reserve: 4.25, received: 1024))
    XCTAssertFalse(eligible(0.124, reserve: 5, received: 1024))
    XCTAssertFalse(eligible(0.125, reserve: 4.249, received: 1024))
    XCTAssertFalse(eligible(0.125, reserve: 6.249, refilled: false, received: 1024))
    XCTAssertTrue(eligible(0.125, reserve: 6.25, refilled: false, received: 2048))
    XCTAssertFalse(eligible(0.125, reserve: 6.25, refilled: false, received: 2049))
    XCTAssertFalse(eligible(0.124, reserve: 8, refilled: false, received: 1024))
    XCTAssertFalse(eligible(0.125, reserve: 5, received: 4097))
    XCTAssertFalse(eligible(0.173, reserve: 5, received: 0))
    XCTAssertTrue(eligible(0.497))
    XCTAssertTrue(eligible(0.4))
    XCTAssertFalse(eligible(0.399))
    XCTAssertFalse(eligible(0.497, reserve: 3.499))
    XCTAssertFalse(eligible(0.497, refilled: false))
    XCTAssertFalse(eligible(0.497, received: 16384))
    XCTAssertFalse(eligible(0.5))
  }

  func testVodAbandonedFirstHighReadKeepsOnlyUnfinishedBytesForNextReopen() async throws {
    try await checkAbandonedVideoRead(switchRendition: false)
  }

  func testVodAbandonedHighReadYieldsItsReservationToAnotherRendition() async throws {
    try await checkAbandonedVideoRead(switchRendition: true)
  }

  func testVodRetiredHighRetryLeavesRoomForLowSuffix() async throws {
    try await checkAbandonedVideoRead(switchRendition: true, afterRetry: true)
  }

  func testVodRetiredLowSuffixLeavesRoomForHighReopen() async throws {
    try await checkAbandonedVideoRead(switchRendition: true, afterRetry: true, startingLow: true)
  }

  func testVodTimelineRejectsRetiredReaderAndResumesOnlyMissingBytes() async throws {
    let source = URL(string: "https://example.test/")!
    let segment = source.appendingPathComponent("video.m4s")
    let body = Data(repeating: 0x58, count: 8192)
    let session = DashLoaderProtocol.configuration { task in
      let common = ["Content-Type": "video/mp4", "Cache-Control": "no-store", "Accept-Ranges": "bytes"]
      if task.request.url != segment {
        XCTAssertNil(task.request.value(forHTTPHeaderField: "Range"))
        task.respond(body, headers: common)
      } else if DashLoaderProtocol.captured.count == 1 {
        task.respond(body.prefix(4096), headers: common.merging(["Content-Length": "8192"]) { _, rhs in rhs },
          finish: false)
      } else {
        XCTAssertEqual(task.request.value(forHTTPHeaderField: "Range"), "bytes=4096-8191")
        task.respond(Data(body.suffix(4096)), status: 206, headers: [
          "Content-Range": "bytes 4096-8191/8192", "Content-Length": "4096", "Content-Type": "video/mp4"])
      }
    }
    let proxy = try YlHlsMediaProxy(originURL: source, headers: [:], configuration: .init(map: [:]),
      resumeVod: true, immutableVideoOrigins: [source.absoluteString],
      sessionFactory: { _, delegate, queue in URLSession(configuration: session, delegate: delegate, delegateQueue: queue) })
    defer { proxy.cancelAll() }
    let client = URLSession(configuration: .ephemeral)
    defer { client.invalidateAndCancel() }
    let old = try proxy.proxyURL(for: segment, highVideo: true)
    let (input, _) = try await client.bytes(from: old)
    var reader = input.makeAsyncIterator()
    let first = try await reader.next()
    XCTAssertEqual(first, body.first)
    XCTAssertFalse(proxy.retireVodTimeline(pausedFor: 20))
    let fresh = try proxy.proxyURL(for: segment, highVideo: true)
    XCTAssertNotEqual(old, fresh)
    let (_, stale) = try await client.data(from: old)
    XCTAssertEqual((stale as? HTTPURLResponse)?.statusCode, 404)
    XCTAssertEqual(DashLoaderProtocol.captured.count, 1)
    let fallback = try proxy.proxyURL(for: source.appendingPathComponent("fallback.m4s"), lowVideo: true)
    let (low, _) = try await client.data(from: fallback)
    XCTAssertEqual(low, body)
    let prior = try proxy.proxyURL(for: source.appendingPathComponent("prior.m4s"), highVideo: true)
    let (earlier, _) = try await client.data(from: prior)
    XCTAssertEqual(earlier, body)
    let (continued, _) = try await client.data(from: fresh)
    XCTAssertEqual(continued, body)
    XCTAssertEqual(DashLoaderProtocol.captured.count, 4)
    XCTAssertFalse(proxy.canLimitFastRefill(at: ProcessInfo.processInfo.systemUptime + 3))
  }

  func testVodHighReplayNeedsExplicitFreshness() throws {
    let url = URL(string: "https://example.test/high.m4s")!
    let stamp = "Sun, 06 Nov 1994 08:49:37 GMT"
    let sent = Date(timeIntervalSince1970: 784111777)
    func expiry(_ policy: String, age: Double = 1, extra: [String: String] = [:]) -> Date? {
      let fields = ["Date": stamp, "Cache-Control": policy].merging(extra) { _, new in new }
      let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: fields)!
      return YlHlsMediaProxy.highExpiry(response, now: sent.addingTimeInterval(age))
    }
    XCTAssertEqual(expiry("PRIVATE, max-age=15"), sent.addingTimeInterval(15))
    XCTAssertEqual(expiry("max-age=86400, public, immutable"), sent.addingTimeInterval(120))
    XCTAssertNil(expiry("max-age=5", age: 5))
    XCTAssertNil(expiry("max-age=30", age: -1))
    for policy in ["no-store", "max-age=120, no-store", "no-cache, max-age=15", "max-age=0",
                   "max-age=30,max-age=5", "max-age=+20", "immutable", "public, private, max-age=1"] {
      XCTAssertNil(expiry(policy, age: 0), policy)
    }
    for field in ["Vary", "Set-Cookie", "Pragma", "Age", "Date", "Transfer-Encoding"] {
      XCTAssertNil(expiry("max-age=120", extra: [field: "1"]), field)
    }
  }

  func testVodHighReplayOnlyOnceOnNextTimeline() async throws {
    let origin = URL(string: "https://example.test/")!
    let scope = try YlManagedBufferLedger(maxBytes: 1024 * 1024).makeScope(maxBytes: nil)
    let format = DateFormatter()
    format.locale = Locale(identifier: "en_US_POSIX")
    format.timeZone = TimeZone(secondsFromGMT: 0)
    format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
    let date = format.string(from: Date())
    let body = Data(repeating: 0x47, count: 4096)
    let session = DashLoaderProtocol.configuration { task in
      let policy = task.request.url?.lastPathComponent == "excluded.m4s" ? "no-store" : "private, max-age=120"
      task.respond(body, headers: ["Content-Type": "video/mp4", "Content-Length": String(body.count),
        "Accept-Ranges": "bytes", "Cache-Control": policy, "Date": date])
    }
    let proxy = try YlHlsMediaProxy(originURL: origin, headers: [:], configuration: .init(map: [:]),
      trafficScope: scope, resumeVod: true, immutableVideoOrigins: [origin.absoluteString],
      sessionFactory: { _, delegate, queue in URLSession(configuration: session, delegate: delegate, delegateQueue: queue) })
    defer { proxy.cancelAll() }
    let config = URLSessionConfiguration.ephemeral
    config.urlCache = nil
    let client = URLSession(configuration: config)
    defer { client.invalidateAndCancel() }
    func read(_ name: String, high: Bool = true) async throws {
      let url = try proxy.proxyURL(for: origin.appendingPathComponent(name + ".m4s"), highVideo: high)
      let (data, _) = try await client.data(from: url)
      XCTAssertEqual(data, body)
    }
    try await read("excluded")
    try await read("clip")
    try await read("clip")
    try await read("other")
    XCTAssertEqual(DashLoaderProtocol.captured.count, 4)
    XCTAssertEqual(scope.ledger.snapshot.currentBytes, 8192)
    _ = proxy.retireVodTimeline(pausedFor: 30)
    try await read("clip")
    XCTAssertEqual(DashLoaderProtocol.captured.count, 4)
    XCTAssertEqual(scope.networkBytesReceived, 16384)
    try await read("excluded")
    try await read("clip")
    try await read("other", high: false)
    XCTAssertEqual(DashLoaderProtocol.captured.count, 7)
    _ = proxy.retireVodTimeline(pausedFor: 10)
    _ = proxy.retireVodTimeline(pausedFor: 10)
    try await read("clip")
    XCTAssertEqual(DashLoaderProtocol.captured.count, 8)

    // The replacement can express the same whole-body read as an
    // open-ended range. A second request still goes to the origin.
    _ = proxy.retireVodTimeline(pausedFor: 25)
    let url = try proxy.proxyURL(for: origin.appendingPathComponent("clip.m4s"), highVideo: true)
    var fullRange = URLRequest(url: url)
    fullRange.setValue("bytes=0-", forHTTPHeaderField: "Range")
    let (data, response) = try await client.data(for: fullRange)
    let http = try XCTUnwrap(response as? HTTPURLResponse)
    XCTAssertEqual(data, body)
    XCTAssertEqual(http.statusCode, 206)
    XCTAssertEqual(http.value(forHTTPHeaderField: "Content-Range"), "bytes 0-4095/4096")
    XCTAssertEqual(http.value(forHTTPHeaderField: "Cache-Control"), "no-store")
    XCTAssertEqual(DashLoaderProtocol.captured.count, 8)
    XCTAssertEqual(scope.networkBytesReceived, 32768)
    try await read("clip")
    XCTAssertEqual(DashLoaderProtocol.captured.count, 9)
    proxy.cancelAll()
    XCTAssertEqual(scope.ledger.snapshot.currentBytes, 0)
  }

  func testVodPlaybackBufferNeedsMatchingUnplayedMedia() throws {
    let playlist = URL(string: "https://example.test/high/v.m3u8")!
    let clip = "https://example.test/high/clip.m4s"
    let tail = "https://example.test/high/tail.m4s"
    let manifest = "#EXTM3U\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXTINF:4,\nclip.m4s\n#EXTINF:5,\ntail.m4s\n#EXT-X-ENDLIST"
    func index(_ text: String) -> [String: YlHlsPlaybackBuffer.Segment] {
      YlHlsPlaybackBuffer.index(Data(text.utf8), playlist: playlist)
    }
    for (from, to) in [("VOD", "EVENT"), ("#EXT-X-ENDLIST", ""), ("4,", "nan,"),
                       ("#EXTM3U", "#BAD"), ("4,", "4"), ("clip.m4s", "clip.m4s#fragment"),
                       ("clip.m4s", "tail.m4s"), ("clip.m4s", "https://elsewhere.test/a.m4s"),
                       ("clip.m4s", "#EXT-X-BYTERANGE:12@0\nclip.m4s"),
                       ("clip.m4s", "#EXT-X-KEY:METHOD=AES-128\nclip.m4s")] {
      XCTAssertTrue(index(manifest.replacingOccurrences(of: from, with: to)).isEmpty, to)
    }
    for extra in ["Vary", "Set-Cookie", "Pragma", "Age", "Expires", "Transfer-Encoding"] {
      let response = try XCTUnwrap(HTTPURLResponse(url: playlist, statusCode: 200, httpVersion: "HTTP/1.1",
        headerFields: ["Cache-Control": "no-store", extra: "1"]))
      XCTAssertFalse(YlHlsPlaybackBuffer.eligible(response), extra)
    }
    let items = index(manifest)
    XCTAssertEqual(items[tail]?.interval, 4..<9)
    let scope = try YlManagedBufferLedger(maxBytes: 1024 * 1024).makeScope(maxBytes: nil)
    let buffer = YlHlsPlaybackBuffer()
    func prepare() throws {
      buffer.discard()
      buffer.install(items, track: .video)
      buffer.advance(to: 1)
      for key in [clip, tail] {
        let ticket = try XCTUnwrap(buffer.ticket(for: key, track: .video))
        let token = try XCTUnwrap(scope.reserve(category: .networkCache, bytes: 8))
        buffer.append(.init(ticket: ticket, data: Data(count: 8), type: "video/mp4", reservation: token))
      }
    }
    func take(_ key: String, loss: String? = nil, now: Double = 12) -> Bool {
      buffer.take(key, track: .video, interruptedHigh: loss, now: now) != nil
    }
    try prepare()
    XCTAssertFalse(take(clip))
    XCTAssertFalse(take(tail, loss: clip))
    XCTAssertTrue(take(clip, loss: tail))
    XCTAssertFalse(take(clip, loss: tail))
    buffer.advance(to: 9)
    XCTAssertEqual(scope.ledger.snapshot.currentBytes, 0)
    try prepare()
    buffer.freeze(position: 1, ahead: 3)
    buffer.retire(until: 15, now: 10)
    XCTAssertFalse(take(clip))
    buffer.install(items, track: .video)
    XCTAssertFalse(take(tail))
    XCTAssertFalse(take(clip, now: 15))
    XCTAssertEqual(scope.ledger.snapshot.currentBytes, 0)
    try prepare()
    buffer.freeze(position: 4, ahead: 5)
    buffer.retire(until: 15, now: 10)
    buffer.install(index(manifest.replacingOccurrences(of: "5,", with: "6,")), track: .video)
    XCTAssertFalse(take(clip))
    XCTAssertFalse(take(tail))
    try prepare()
    buffer.advance(to: 0)
    XCTAssertFalse(take(clip, loss: tail))
    XCTAssertEqual(scope.ledger.snapshot.currentBytes, 0)
  }

  func testVodPlaybackBufferRebuildSharesVideoAndAudioOnce() async throws {
    let origin = URL(string: "https://example.test/")!
    let scope = try YlManagedBufferLedger(maxBytes: 1024 * 1024).makeScope(maxBytes: nil)
    let session = DashLoaderProtocol.configuration { task in
      let audio = task.request.url?.lastPathComponent == "audio.m4s"
      task.respond(Data(repeating: audio ? 1 : 2, count: 4096), headers: [
        "Content-Type": audio ? "audio/mp4" : "video/mp4", "Content-Length": "4096",
        "Accept-Ranges": "bytes", "Cache-Control": "no-store"])
    }
    let config = URLSessionConfiguration.ephemeral
    config.urlCache = nil
    let client = URLSession(configuration: config)
    defer { client.invalidateAndCancel() }
    for allowed in [false, true] {
      let origins = [origin.absoluteString]
      let proxy = try YlHlsMediaProxy(originURL: origin, headers: [:], configuration: .init(map: [:]),
        trafficScope: scope, resumeVod: true, immutableVideoOrigins: origins, immutableAudioOrigins: origins,
        playbackBufferOrigins: allowed ? origins : ["https://example.test:444"],
        sessionFactory: { _, delegate, queue in URLSession(configuration: session, delegate: delegate, delegateQueue: queue) })
      defer { proxy.cancelAll() }
      func index() {
        for track in ["video", "audio"] {
          let vod = "#EXTM3U\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXTINF:8,\n\(track).m4s\n#EXT-X-ENDLIST"
          proxy.indexPlaybackMedia(Data(vod.utf8), playlist: origin.appendingPathComponent(track + ".m3u8"),
                                   audio: track == "audio")
        }
      }
      func readPair(range: Bool = false) async throws {
        for audio in [false, true] {
          let dest = origin.appendingPathComponent(audio ? "audio.m4s" : "video.m4s")
          let url = try proxy.proxyURL(for: dest, alternateAudio: audio, highVideo: !audio)
          var request = URLRequest(url: url)
          if range { request.setValue("bytes=0-", forHTTPHeaderField: "Range") }
          let (data, raw) = try await client.data(for: request)
          XCTAssertEqual(data, Data(repeating: audio ? 1 : 2, count: 4096))
          if range && allowed {
            let http = try XCTUnwrap(raw as? HTTPURLResponse)
            XCTAssertEqual(http.statusCode, 206)
            XCTAssertEqual(http.value(forHTTPHeaderField: "Content-Range"), "bytes 0-4095/4096")
            XCTAssertEqual(http.value(forHTTPHeaderField: "Cache-Control"), "no-store")
          }
        }
      }
      index()
      proxy.notePlayback(position: 0)
      try await readPair()
      XCTAssertEqual(scope.ledger.snapshot.currentBytes, allowed ? 8192 : 0)
      let before = try XCTUnwrap(scope.networkBytesReceived)
      // A small loaded interval still survives a long suspension even
      // if it was too short to pause upstream prefetch.
      proxy.freezePlaybackBuffer(position: 1.5, ahead: 6.5)
      _ = proxy.retireVodTimeline(pausedFor: 25)
      index()
      try await readPair(range: true)
      let after = try XCTUnwrap(scope.networkBytesReceived)
      XCTAssertEqual(after - before, allowed ? 0 : 8192)
      try await readPair()
      XCTAssertEqual(try XCTUnwrap(scope.networkBytesReceived) - after, 8192)
      proxy.freezePlaybackBuffer(position: 2, ahead: 6)
      _ = proxy.retireVodTimeline(pausedFor: 1, rebuildUntil: ProcessInfo.processInfo.systemUptime + 15)
      XCTAssertEqual(scope.ledger.snapshot.currentBytes, 0, "Refill pacing cannot authorize a short-pause handoff")
      index()
      proxy.notePlayback(position: 2)
      try await readPair()
      XCTAssertEqual(try XCTUnwrap(scope.networkBytesReceived) - after, 16384)
      proxy.discardPlaybackBuffer()
      XCTAssertEqual(scope.ledger.snapshot.currentBytes, 0)
    }
  }

  func testVodFallbackRefillRequiresHighPlaybackAndContiguousHeadroom() {
    var refill = YlAvPlayerStatePolicy.FallbackRefill()
    func drain(_ now: Double, ahead: Double = 12.5, position: Double = 9, rate: Float = 1.25) -> Bool {
      refill.drainOpening(position: position, rate: rate, ahead: ahead, now: now)
    }
    XCTAssertFalse(drain(2), "Never defer the first high request")
    XCTAssertFalse(refill.releasePeak(loss: 1, low: true, rate: 1.25, ahead: 8, now: 4))
    XCTAssertNil(refill.target(high: true, low: false, rate: 1.25, ahead: 15, now: 2))
    XCTAssertFalse(refill.releasePeak(loss: 3, low: false, rate: 1.25, ahead: 8, now: 6))
    XCTAssertFalse(refill.releasePeak(loss: 3, low: true, rate: 1.25, ahead: 8, now: 4.99))
    XCTAssertFalse(refill.releasePeak(loss: 3, low: true, rate: 1.25, ahead: 2.499, now: 6))
    XCTAssertFalse(refill.releasePeak(loss: 3, low: true, rate: 1, ahead: 8, now: 6))
    XCTAssertFalse(refill.releasePeak(loss: 3, low: true, rate: 1.25, ahead: .infinity, now: 6))
    XCTAssertEqual(refill.peakLoss(3), 3)
    XCTAssertTrue(refill.releasePeak(loss: 3, low: true, rate: 1.25, ahead: 2.5, now: 5))
    XCTAssertNil(refill.peakLoss(3))
    XCTAssertEqual(refill.peakLoss(6), 6)
    XCTAssertFalse(refill.releasePeak(loss: 3, low: true, rate: 1.25, ahead: 8, now: 7))
    XCTAssertFalse(refill.releasePeak(loss: 6, low: true, rate: 1.25, ahead: 8, now: 12))
    XCTAssertFalse(drain(2.499))
    XCTAssertFalse(drain(2.5, ahead: 12.499))
    XCTAssertFalse(drain(2.5, ahead: .infinity))
    XCTAssertFalse(drain(2.5, position: 15))
    XCTAssertFalse(drain(2.5, rate: 1))
    XCTAssertFalse(drain(2.5, ahead: 30, rate: 2))
    XCTAssertFalse(refill.pausedAfterOpening(now: 18, elapsed: 12))
    XCTAssertTrue(drain(2.5))
    XCTAssertTrue(drain(5, ahead: 10.625))
    XCTAssertFalse(drain(5, ahead: 10.624))
    XCTAssertFalse(drain(6))
    XCTAssertFalse(refill.pausedAfterOpening(now: 10, elapsed: 5.99))
    XCTAssertTrue(refill.pausedAfterOpening(now: 14, elapsed: 6))
    XCTAssertFalse(refill.pausedAfterOpening(now: 13, elapsed: 12))
    XCTAssertFalse(refill.pausedAfterOpening(now: 26.5, elapsed: 12))
    XCTAssertNil(refill.initialResumeLimit(rate: 1.25, now: 1))
    func canResume(_ ranges: [(Double, Double)], rate: Float = 1.25, now: Double = 5,
                   reason: AVPlayer.WaitingReason? = .toMinimizeStalls) -> Bool {
      refill.canResumeRefill(rate: rate, now: now, reason: reason, position: 10, ranges: ranges)
    }
    XCTAssertFalse(canResume([(0, 20)]))
    refill = .init(resumingHigh: true, rebuildWindow: 15, rebuildUntil: 16)
    XCTAssertTrue(canResume([(8, 12), (12, 13.75)]))
    XCTAssertFalse(canResume([(8, 13.749)]))
    XCTAssertFalse(canResume([(8, 11), (12, 20)]))
    XCTAssertFalse(canResume([(8, 20)], rate: 1))
    XCTAssertFalse(canResume([(8, 20)], rate: 2))
    XCTAssertFalse(canResume([(8, 20)], reason: .evaluatingBufferingRate))
    XCTAssertFalse(canResume([(8, 20)], reason: nil))
    XCTAssertFalse(canResume([(8, 20)], now: 16))
    XCTAssertNil(refill.initialResumeLimit(rate: 1, now: 1))
    XCTAssertNil(refill.initialResumeLimit(rate: 1.51, now: 1))
    XCTAssertEqual(refill.initialResumeLimit(rate: 1.25, now: 1), 7.5)
    XCTAssertEqual(refill.initialResumeLimit(rate: 1.5, now: 15.999), 9)
    XCTAssertNil(refill.initialResumeLimit(rate: 1.25, now: 16))
    XCTAssertNil(refill.target(high: true, low: false, rate: 1.25, ahead: 15, now: 2))
    XCTAssertEqual(refill.initialResumeLimit(rate: 1.25, now: 3.999), 7.5)
    XCTAssertFalse(refill.releasePeak(loss: 3, low: true, rate: 1.25, ahead: 8, now: 6))
    XCTAssertNil(refill.initialResumeLimit(rate: 1.25, now: 4))
    XCTAssertTrue(canResume([(9, 13.125)]))
    XCTAssertFalse(canResume([(9, 13.124)]))
    XCTAssertFalse(canResume([(9, 12), (12.125, 14)]))
    XCTAssertFalse(canResume([(9, 13.125)], now: 16))
    XCTAssertFalse(refill.allowsFastLimit(high: true, now: 8))
    XCTAssertFalse(refill.allowsFastLimit(high: true, now: 16.999))
    XCTAssertTrue(refill.allowsFastLimit(high: true, now: 17))
    XCTAssertTrue(refill.allowsFastLimit(high: false, now: 8))
    XCTAssertFalse(drain(3))
    refill = .init()
    XCTAssertNil(refill.target(high: true, low: false, rate: 1.25, ahead: 15, now: 2))
    XCTAssertTrue(drain(3))
    XCTAssertFalse(drain(8))
    refill = .init()
    func target(_ ahead: Double, high: Bool = false, low: Bool = true, rate: Float = 1.25) -> Double? {
      refill.target(high: high, low: low, rate: rate, ahead: ahead, now: 20)
    }
    XCTAssertNil(target(20), "No change to initial low playback")
    XCTAssertFalse(refill.sawHigh)
    func filled(_ now: Double, ahead: Double = 10, rate: Float = 1.25) -> Bool {
      refill.canCoastAfterLoss(recoveringHigh: true, now: now, rate: rate, ahead: ahead)
    }
    XCTAssertFalse(filled(20))
    XCTAssertTrue(refill.allowsFastLimit(high: false, now: 20))
    XCTAssertNil(target(20, high: true, low: false))
    XCTAssertFalse(refill.allowsFastLimit(high: true, now: 20.49))
    XCTAssertTrue(refill.allowsFastLimit(high: true, now: 20.5))
    XCTAssertFalse(filled(20.49))
    XCTAssertTrue(filled(20.5))
    XCTAssertFalse(refill.canCoastAfterLoss(recoveringHigh: false, now: 21, rate: 1.25, ahead: 16))
    XCTAssertFalse(filled(21, ahead: 9.999))
    XCTAssertTrue(filled(25.99, ahead: 12, rate: 1.5))
    XCTAssertFalse(filled(21, ahead: .infinity))
    XCTAssertFalse(filled(21, rate: 1))
    XCTAssertFalse(filled(21, ahead: 20, rate: 2))
    XCTAssertFalse(filled(26))
    XCTAssertNil(target(20, low: false))
    XCTAssertNil(target(9.99))
    XCTAssertEqual(target(10), 6.25)
    XCTAssertTrue(refill.sawHigh)
    XCTAssertEqual(target(7.5), 6.25)
    // High segments can be loading well ahead of the picture. A fast
    // upgrade exits the low refill cycle without publishing a new frame.
    XCTAssertNil(refill.target(high: false, low: true, rate: 1.25, ahead: 11, now: 21,
                               refillingUpgrade: true))
    XCTAssertNil(target(8))
    XCTAssertEqual(target(10), 6.25)
    XCTAssertNil(target(7.49))
    XCTAssertNil(target(9))
    XCTAssertEqual(target(10), 6.25)
    XCTAssertNil(target(.infinity))
    XCTAssertNil(target(20, rate: 1))
    XCTAssertNil(target(20, rate: 2))
    XCTAssertEqual(target(12, rate: 1.5), 7.5)
    XCTAssertNil(target(20, high: true))
    XCTAssertNil(refill.target(high: true, low: false, rate: 1.25, ahead: 12, now: 28))
    XCTAssertTrue(refill.allowsFastLimit(high: true, now: 28))
    XCTAssertFalse(filled(28.5))
    refill = .init()
    XCTAssertFalse(filled(21))
    XCTAssertNil(target(20))
    XCTAssertFalse(refill.sawHigh)

    // After a deep opening batch on the previous item, there need
    // not have been a high picture yet on the replacement.
    refill = .init(resumingHigh: true, rebuildWindow: 15, rebuildUntil: 16)
    XCTAssertNil(target(9.99))
    XCTAssertEqual(target(10), 6.25)
    XCTAssertFalse(refill.sawHigh)
    XCTAssertEqual(target(7.5), 6.25)
    XCTAssertNil(target(7.49))
    XCTAssertNil(target(14, low: false))
    XCTAssertNil(target(14, high: true, low: false))
    XCTAssertTrue(refill.sawHigh)
    XCTAssertFalse(refill.allowsFastLimit(high: true, now: 34.999))
    refill = .init(resumingHigh: true)
    XCTAssertNil(target(14))
    XCTAssertNil(target(14, high: true, low: false))
    XCTAssertFalse(filled(21, ahead: 14))
    XCTAssertFalse(refill.allowsFastLimit(high: true, now: 25.999))
    XCTAssertTrue(refill.allowsFastLimit(high: true, now: 26))
    XCTAssertNil(refill.target(high: true, low: false, rate: 1.25, ahead: 10, now: 27))
    XCTAssertTrue(refill.allowsFastLimit(high: true, now: 27))
    refill = .init()
    XCTAssertNil(target(14, high: true, low: false))
    XCTAssertTrue(filled(21, ahead: 14))

    func filling(_ position: Double, _ ahead: Double, start: Double? = 15, rate: Float = 1.25) -> Bool {
      YlAvPlayerStatePolicy.fillingResumedHigh(start: start, position: position, rate: rate,
        ahead: ahead, target: 18.75)
    }
    XCTAssertFalse(filling(16, 15.5, start: nil))
    XCTAssertFalse(filling(14, 15.5))
    XCTAssertTrue(filling(21, 15.5))
    XCTAssertFalse(filling(21, 17.75))
    XCTAssertFalse(filling(21, 0))
    XCTAssertFalse(filling(22.5, 15.5))
    XCTAssertFalse(filling(21, 15.5, rate: 2))
  }

  func testVodSlowHighTailYieldRequiresAnIncompleteBodyAndFreshReserve() {
    func budget(_ elapsed: Double, sent: Int = 40, reserve: Double = 8, age: Double = 0) -> Double {
      YlHlsMediaProxy.tailYield(configuration: .init(map: [:]), elapsed: elapsed,
        received: sent, length: 100, reserve: reserve, age: age)
    }
    XCTAssertEqual(budget(0.75), 1.25)
    XCTAssertEqual(budget(0.5, sent: 20), 1.5)
    XCTAssertEqual(budget(0.5, sent: 20, reserve: 6), 1)
    XCTAssertEqual(budget(1.5, sent: 85), 0.5)
    XCTAssertEqual(budget(0.75, sent: 50), 0)
    XCTAssertEqual(budget(0.75, sent: 0), 0)
    XCTAssertEqual(budget(1.75, sent: 100), 0)
    XCTAssertEqual(budget(0.75, reserve: 6, age: 0.01), 0)
    XCTAssertEqual(budget(0.75, reserve: .infinity), 0)
    XCTAssertEqual(budget(0.75, age: 0.6), 0)
    XCTAssertEqual(budget(0.24, sent: 1), 0)
    XCTAssertEqual(budget(1.75), 0)
    func refilled(_ elapsed: Double, _ sent: Int, _ reserve: Double) -> Double {
      YlHlsMediaProxy.tailYield(configuration: .init(map: [:]), elapsed: elapsed, received: sent,
        length: 100, reserve: reserve, age: 0, recoveryRefilled: true)
    }
    XCTAssertEqual(refilled(0.125, 4, 4), 1.5)
    XCTAssertEqual(refilled(0.124, 4, 4), 0)
    XCTAssertEqual(refilled(0.5, 20, 3.5), 1.5)
    XCTAssertEqual(refilled(0.5, 20, 3.25), 1.25)
    XCTAssertEqual(refilled(1.75, 89, 2.5), 0.25)
    XCTAssertEqual(refilled(1.75, 89, 2.49), 0)
    XCTAssertEqual(refilled(2, 99, 9), 0)
    XCTAssertEqual(refilled(1.75, 100, 9), 0)
    XCTAssertEqual(YlHlsMediaProxy.tailYield(configuration: .init(map: ["maxRetryDelayMs": 500]),
      elapsed: 0.75, received: 40, length: 100, reserve: 8, age: 0), 0.5)
  }

  func testVodHighResumeRequiresContiguousReserveAtCurrentRate() {
    func covers(_ ranges: [(Double, Double)], rate: Float = 1.25, position: Double = 10) -> Bool {
      YlAvPlayerStatePolicy.recoveryReserve(rate: rate, position: position, ranges: ranges)?.pausePrefetch == true
    }
    let short = YlAvPlayerStatePolicy.recoveryReserve(rate: 1.25, position: 20.5, ranges: [(19, 27), (30, 40)])
    XCTAssertEqual(short?.ahead, 6.5)
    XCTAssertEqual(short?.pausePrefetch, false)
    XCTAssertTrue(covers([(14, 17.5), (9, 14)]))
    XCTAssertFalse(covers([(9, 17.49)]))
    XCTAssertFalse(covers([(9, 14), (14.01, 40)]))
    XCTAssertFalse(covers([(9, 17.5)], rate: 1.5))
    XCTAssertTrue(covers([(9, 19)], rate: 1.5))
    XCTAssertFalse(covers([(9, 40)], rate: 1))
    XCTAssertFalse(covers([(9, 40)], rate: 2))
    XCTAssertFalse(covers([(9, 40)], position: .nan))
    XCTAssertFalse(covers([(9, .infinity)]))
    XCTAssertFalse(covers([]))
  }

  func testVodInactivityOnlyCoastsOnDepartureWithEnoughPlayableTime() {
    func target(_ ahead: Double, age: Double = 0.25, rate: Float = 1.25, limit: Double = 12.5) -> Double {
      YlAvPlayerStatePolicy.leavingForegroundTarget(limit, ahead: ahead, rate: rate, sinceActive: age)
    }
    XCTAssertEqual(target(7.5), 6.25)
    XCTAssertEqual(target(7.49), 12.5)
    XCTAssertEqual(target(9, rate: 1.5), 7.5)
    XCTAssertEqual(target(8, rate: 1.5), 12.5)
    XCTAssertEqual(target(10, rate: 1), 12.5)
    XCTAssertEqual(target(15, rate: 2), 12.5)
    XCTAssertEqual(target(8, age: 0.99), 6.25)
    XCTAssertEqual(target(8, age: 1), 12.5)
    XCTAssertEqual(target(8, age: -1), 12.5)
    XCTAssertEqual(target(.infinity), 12.5)
    XCTAssertEqual(target(8, limit: 3), 3)
  }

  func testVodFastRefillRequiresCompletedHighAndExpiresOnRetirement() async throws {
    let source = URL(string: "https://example.test/")!
    let body = Data(repeating: 0x35, count: 4096)
    let session = DashLoaderProtocol.configuration { task in
      task.respond(body, headers: ["Content-Type": "video/mp4", "Cache-Control": "no-store"])
    }
    let proxy = try YlHlsMediaProxy(originURL: source, headers: [:], configuration: .init(map: [:]),
      resumeVod: true, sessionFactory: { _, delegate, queue in
        URLSession(configuration: session, delegate: delegate, delegateQueue: queue)
      })
    defer { proxy.cancelAll() }
    let client = URLSession(configuration: .ephemeral)
    defer { client.invalidateAndCancel() }
    func canLimit(_ extra: Double = 0, coasting: Bool = false) -> Bool {
      proxy.canLimitFastRefill(at: ProcessInfo.processInfo.systemUptime + extra, coasting: coasting)
    }

    let low = try proxy.proxyURL(for: source.appendingPathComponent("low.m4s"), lowVideo: true)
    let high = try proxy.proxyURL(for: source.appendingPathComponent("high.m4s"), highVideo: true)
    _ = try await client.data(from: low)
    XCTAssertFalse(canLimit(coasting: true))
    _ = try await client.data(from: high)
    // No high frame or playback headroom has been reported to the proxy yet.
    XCTAssertTrue(canLimit())
    XCTAssertFalse(canLimit(3))
    XCTAssertTrue(canLimit(3, coasting: true))
    // Deliberately coasting through suspension is not a slow transfer.
    XCTAssertFalse(canLimit(30))
    XCTAssertTrue(canLimit(30, coasting: true))
    _ = proxy.retireVodTimeline(pausedFor: 20)
    XCTAssertFalse(canLimit(coasting: true))
    let newHigh = try proxy.proxyURL(for: source.appendingPathComponent("high.m4s"), highVideo: true)
    _ = try await client.data(from: newHigh)
    XCTAssertEqual(DashLoaderProtocol.captured.count, 3)
    XCTAssertFalse(proxy.refillingUpgrade(at: ProcessInfo.processInfo.systemUptime),
                   "The active rendition must be identifiable on this source")

    let tracked = try YlHlsMediaProxy(originURL: source, headers: [:], configuration: .init(map: [:]),
      resumeVod: true, immutableVideoOrigins: [source.absoluteString],
      sessionFactory: { _, delegate, queue in
        URLSession(configuration: session, delegate: delegate, delegateQueue: queue)
      })
    defer { tracked.cancelAll() }
    func upgrading(_ extra: Double = 0) -> Bool {
      tracked.refillingUpgrade(at: ProcessInfo.processInfo.systemUptime + extra)
    }
    let lower = try tracked.proxyURL(for: source.appendingPathComponent("low.m4s"), lowVideo: true)
    let higher = try tracked.proxyURL(for: source.appendingPathComponent("high.m4s"), highVideo: true)
    _ = try await client.data(from: lower)
    XCTAssertFalse(upgrading())
    _ = try await client.data(from: higher)
    XCTAssertTrue(upgrading())
    XCTAssertFalse(upgrading(1))
    _ = try await client.data(from: lower)
    XCTAssertFalse(upgrading(), "The next low request supersedes the measured high read")
    _ = try await client.data(from: higher)
    XCTAssertTrue(upgrading())
    _ = tracked.retireVodTimeline(pausedFor: 25)
    XCTAssertFalse(upgrading())
  }

  func testVodResumeHighObservationExcludesOnlyTimePaused() {
    func fast(_ age: Double, duration: Double = 0.2, paused: Double = 20) -> Bool {
      YlHlsMediaProxy.recentFastHigh(duration: duration, age: age, pausedFor: paused)
    }
    XCTAssertTrue(fast(21.99))
    XCTAssertTrue(fast(1, paused: 0))
    XCTAssertFalse(fast(22))
    XCTAssertFalse(fast(20, duration: 0.5))
    XCTAssertFalse(fast(-1))
    XCTAssertFalse(fast(20, paused: .infinity))
    XCTAssertFalse(fast(20, paused: -1))

    func interrupted(_ loss: Double?) -> Bool {
      YlHlsResourceLoader.lossNearPause(lastLoss: loss, now: 40, pausedFor: 20)
    }
    XCTAssertFalse(interrupted(nil))
    XCTAssertFalse(interrupted(14))
    XCTAssertTrue(interrupted(14.01))
    XCTAssertTrue(interrupted(20))
    XCTAssertTrue(interrupted(39))
  }

  func testVodHighReopenRequiresFreshReserveBeyondTwoBackoffs() {
    func eligible(_ seconds: Double, age: Double = 0, retries: Int = 3, base: Int = 500) -> Bool {
      YlHlsMediaProxy.canReopenHigh(configuration: .init(map: ["maxRetries": retries, "baseRetryDelayMs": base]),
                                   reserve: seconds, age: age)
    }
    XCTAssertTrue(eligible(4.25, age: 0.25))
    XCTAssertFalse(eligible(4.24, age: 0.25))
    XCTAssertFalse(eligible(8, age: 0.6))
    XCTAssertFalse(eligible(8, age: -0.01))
    XCTAssertFalse(eligible(.infinity))
    XCTAssertFalse(eligible(8, retries: 1))
    XCTAssertFalse(eligible(5, base: 1000))
    XCTAssertTrue(eligible(5.5, base: 1000))
  }

  func testVodHighReopenKeepsTransportLossSeparateFromBitrateAdvice() async throws {
    let origin = URL(string: "https://example.test/")!
    let body = Data(repeating: 0x24, count: 8192)
    let lock = NSLock()
    var held: DashLoaderProtocol?
    let config = DashLoaderProtocol.configuration { task in
      if let range = task.request.value(forHTTPHeaderField: "Range") {
        XCTAssertEqual(range, "bytes=4096-8191")
        task.respond(Data(body.suffix(4096)), status: 206, headers: ["Content-Length": "4096",
          "Content-Range": "bytes 4096-8191/8192", "Content-Type": "video/mp4"])
      } else {
        lock.withLock { held = task }
        task.respond(body.prefix(4096), headers: ["Content-Length": "8192", "Content-Type": "video/mp4",
          "Accept-Ranges": "bytes", "Cache-Control": "no-store"], finish: false)
      }
    }
    // Two backoffs alone exceed the original GET's continuation budget.
    let proxy = try YlHlsMediaProxy(originURL: origin, headers: [:],
      configuration: .init(map: ["baseRetryDelayMs": 1000]), resumeVod: true,
      immutableVideoOrigins: [origin.absoluteString],
      sessionFactory: { _, delegate, queue in URLSession(configuration: config, delegate: delegate, delegateQueue: queue) })
    defer { proxy.cancelAll() }
    let client = URLSession(configuration: .ephemeral)
    defer { client.invalidateAndCancel() }
    for (index, reserve) in [9.0, 6.0, 2.0, 2.0, 2.0, 2.0].enumerated() {
      let url = try proxy.proxyURL(for: origin.appendingPathComponent("video-\(index).m4s"), highVideo: true)
      let (stream, _) = try await client.bytes(from: url)
      var iterator = stream.makeAsyncIterator()
      let first = try await iterator.next()
      XCTAssertEqual(first, body.first)
      let task = try XCTUnwrap(lock.withLock { held })
      proxy.noteHighReserve(seconds: reserve)
      let timedOut = index == 3 || index == 4
      task.client?.urlProtocol(task, didFailWithError: URLError(timedOut ? .timedOut : .networkConnectionLost))
      do {
        while try await iterator.next() != nil {}
        XCTFail("The original response must end with a transport error")
      } catch {
        XCTAssertEqual((error as NSError).domain, NSURLErrorDomain)
      }
      let loss = try XCTUnwrap(proxy.lastVodLossTime)
      XCTAssertEqual(proxy.lastVideoLoss(for: origin), loss)
      XCTAssertFalse(proxy.canPaceHighVideo(at: loss))
      XCTAssertEqual(proxy.lossForPeak, index >= 2 ? loss : nil)
      XCTAssertEqual(proxy.recoveringHigh, index < 2)
      let (reopened, _) = try await client.data(from: url)
      XCTAssertEqual(proxy.recoveringHigh, index < 2)
      XCTAssertEqual(reopened, body)
      if index >= 2 {
        XCTAssertEqual(proxy.playbackRecoveryTime(for: origin), loss)
        _ = proxy.retireVodTimeline(pausedFor: index == 3 ? 14.99 : 15)
        XCTAssertEqual(proxy.lastVideoLoss(for: origin), loss)
        XCTAssertEqual(proxy.videoRecoveryTime(for: origin), loss)
        XCTAssertEqual(proxy.lossForPeak, index == 4 ? nil : loss)
        XCTAssertEqual(proxy.playbackRecoveryTime(for: origin), index == 4 ? nil : loss)
        XCTAssertFalse(proxy.canPaceHighVideo(at: loss))
      }
    }
    XCTAssertEqual(DashLoaderProtocol.captured.count, 12)
  }

  func testVodAudioRefillOnlyRelaxesTheRecoveryFloor() {
    let earlier = YlHlsMediaProxy.RebuildAudio(key: "https://example.test/a.m4s", end: 10)
    let next = "https://example.test/b.m4s"
    XCTAssertTrue(earlier.precedesRefill(next, videoStart: 9.9))
    XCTAssertTrue(earlier.precedesRefill(next, videoStart: 10.25))
    XCTAssertFalse(earlier.precedesRefill(next, videoStart: 10.251))
    XCTAssertFalse(earlier.precedesRefill(earlier.key, videoStart: 10))
    XCTAssertFalse(earlier.precedesRefill("https://other.test/b.m4s", videoStart: 10))
    XCTAssertFalse(earlier.precedesRefill("http://example.test/b.m4s", videoStart: 10))
    // During a replacement seek the video may still be waiting for
    // its first playable range while two audio segments have finished.
    func rebuilding(_ elapsed: Double, bytes: Int, remaining: Double = 10, base: Int = 500) -> Double {
      YlHlsMediaProxy.rebuildYield(configuration: .init(map: ["baseRetryDelayMs": base]),
        elapsed: elapsed, received: bytes, length: 8192, remaining: remaining)
    }
    XCTAssertEqual(rebuilding(1, bytes: 4096), 0.5)
    XCTAssertEqual(rebuilding(1, bytes: 4096, remaining: 0.125), 0.125)
    XCTAssertEqual(rebuilding(1, bytes: 4096, base: 100), 0.1)
    XCTAssertEqual(rebuilding(0.75, bytes: 4096), 0.25)
    XCTAssertEqual(rebuilding(0.75, bytes: 4096, base: 100), 0.1)
    XCTAssertEqual(rebuilding(0.75, bytes: 4096, remaining: 0.125), 0.125)
    XCTAssertEqual(rebuilding(0.75, bytes: 4097), 0)
    XCTAssertEqual(rebuilding(0.875, bytes: 4096), 0.5)
    XCTAssertEqual(rebuilding(1.875, bytes: 8000), 0.125)
    XCTAssertEqual(rebuilding(0.49, bytes: 1024), 0)
    XCTAssertEqual(rebuilding(1, bytes: 6144), 0)
    XCTAssertEqual(rebuilding(1, bytes: 4096, remaining: 0), 0)
    XCTAssertEqual(rebuilding(1, bytes: 0), 0)
    XCTAssertEqual(rebuilding(2, bytes: 4096), 0)
    XCTAssertEqual(rebuilding(1.9, bytes: 8192), 0)

    func wait(_ reserve: Double, refilled: Bool = true, recovering: Bool = true) -> TimeInterval {
      YlHlsMediaProxy.audioYield(configuration: .init(map: [:]), reserve: reserve,
                                 age: 0, recovering: recovering, refilled: refilled)
    }
    XCTAssertEqual(wait(6, refilled: false), 1.25)
    XCTAssertEqual(wait(6), 0.25)
    XCTAssertEqual(YlHlsMediaProxy.audioYield(configuration: .init(map: [:]), reserve: 6,
      age: 0, recovering: true, refilled: true, slowRefill: true), 0.75)
    XCTAssertEqual(YlHlsMediaProxy.audioYield(configuration: .init(map: ["baseRetryDelayMs": 100]),
      reserve: 6, age: 0, recovering: true, refilled: true, slowRefill: true), 0.25)
    XCTAssertEqual(wait(2, refilled: false), 0)
    XCTAssertEqual(wait(2), 1)
    XCTAssertEqual(wait(1.5), 0.5)
    XCTAssertEqual(wait(1.49), 0)
    XCTAssertEqual(wait(2, recovering: false), 0)
    XCTAssertEqual(wait(6, recovering: false), 1)
  }

  func testVodHighBodyAfterHeaderlessLossOnlyPacesAudioWhileProgressing() async throws {
    let origin = URL(string: "https://example.test/")!
    let lock = NSLock()
    var held: DashLoaderProtocol?
    let config = DashLoaderProtocol.configuration { task in
      if DashLoaderProtocol.captured.count == 1 {
        task.client?.urlProtocol(task, didFailWithError: URLError(.networkConnectionLost))
      } else if task.request.url?.lastPathComponent == "video.m4s" {
        lock.withLock { held = task }
        task.respond(Data([1]), headers: ["Content-Length": "3", "Content-Type": "video/mp4",
          "Accept-Ranges": "bytes", "Cache-Control": "no-store"], finish: false)
      } else {
        task.respond(Data([4]), headers: ["Content-Length": "1", "Content-Type": "video/mp4"])
      }
    }
    let proxy = try YlHlsMediaProxy(originURL: origin, headers: [:],
      configuration: .init(map: ["baseRetryDelayMs": 100]), resumeVod: true,
      immutableVideoOrigins: [origin.absoluteString],
      sessionFactory: { _, delegate, queue in URLSession(configuration: config, delegate: delegate, delegateQueue: queue) })
    defer { proxy.cancelAll() }
    let client = URLSession(configuration: .ephemeral)
    defer { client.invalidateAndCancel() }
    let video = try proxy.proxyURL(for: origin.appendingPathComponent("video.m4s"), highVideo: true)
    let audio = try proxy.proxyURL(for: origin.appendingPathComponent("audio.m4s"), alternateAudio: true)
    let (stream, _) = try await client.bytes(from: video)
    var iterator = stream.makeAsyncIterator()
    let first = try await iterator.next()
    XCTAssertEqual(first, 1)
    XCTAssertNotNil(proxy.videoRecoveryTime(for: origin))
    XCTAssertNil(proxy.lossForPeak)
    let task = try XCTUnwrap(lock.withLock { held })
    try await Task.sleep(nanoseconds: 550_000_000)
    task.client?.urlProtocol(task, didLoad: Data([2]))
    let next = try await iterator.next()
    XCTAssertEqual(next, 2)
    proxy.noteAudioReserve(seconds: 5)
    // The video stays open and stops making progress. Audio must
    // get through without waiting for the video to finish.
    let (sound, _) = try await client.data(from: audio)
    XCTAssertEqual(sound, Data([4]))
    XCTAssertEqual(proxy.diagnosticSnapshot["audioYields"], 1)
    task.client?.urlProtocol(task, didLoad: Data([3]))
    task.client?.urlProtocolDidFinishLoading(task)
    let last = try await iterator.next()
    XCTAssertEqual(last, 3)
    XCTAssertEqual(DashLoaderProtocol.captured.count, 3)
  }

  private func checkAbandonedVideoRead(switchRendition: Bool, afterRetry: Bool = false,
                                       startingLow: Bool = false) async throws {
    let origin = URL(string: "https://example.test/")!
    let scope = try YlManagedBufferLedger(maxBytes: 1024 * 1024).makeScope(maxBytes: nil)
    let data = Data((0..<65536).map { UInt8(truncatingIfNeeded: $0 / 239) })
    let headers = ["Content-Type": "video/mp4", "Content-Length": "65536",
                   "Accept-Ranges": "bytes", "Cache-Control": "no-store"]
    let lock = NSLock()
    var held: DashLoaderProtocol?
    let config = DashLoaderProtocol.configuration { task in
      let count = DashLoaderProtocol.captured.count
      if startingLow && count == 1 {
        task.respond(data.prefix(4096), headers: headers, finish: false)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
          task.client?.urlProtocol(task, didFailWithError: URLError(.networkConnectionLost))
        }
      } else if startingLow && count == 2 {
        XCTAssertEqual(task.request.value(forHTTPHeaderField: "Range"), "bytes=4096-65535")
        lock.withLock { held = task }
        task.respond(data.subdata(in: 4096..<8192), status: 206, headers: [
          "Content-Length": "61440", "Content-Type": "video/mp4",
          "Content-Range": "bytes 4096-65535/65536"], finish: false)
      } else if afterRetry && count == 1 {
        task.client?.urlProtocol(task, didFailWithError: URLError(.networkConnectionLost))
      } else if count == (afterRetry ? 2 : 1) {
        lock.withLock { held = task }
        task.respond(data.prefix(4096), headers: headers, finish: false)
      } else if afterRetry && count == 3 {
        task.respond(data.prefix(4096), headers: headers, finish: false)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
          task.client?.urlProtocol(task, didFailWithError: URLError(.networkConnectionLost))
        }
      } else if let range = task.request.value(forHTTPHeaderField: "Range"),
                let start = Int(range.dropFirst(6).prefix(while: { $0.isNumber })), (4096..<65536).contains(start) {
        task.respond(Data(data.dropFirst(start)), status: 206, headers: [
          "Content-Length": String(data.count - start), "Content-Type": "video/mp4",
          "Content-Range": "bytes \(start)-65535/65536"])
      } else {
        task.respond(data, headers: headers)
      }
    }
    let proxy = try YlHlsMediaProxy(originURL: origin, headers: [:], configuration: .init(map: ["baseRetryDelayMs": 20]),
      trafficScope: scope, resumeVod: true, immutableVideoOrigins: [origin.absoluteString],
      sessionFactory: { _, delegate, queue in URLSession(configuration: config, delegate: delegate, delegateQueue: queue) })
    defer { proxy.cancelAll() }
    let high = try proxy.proxyURL(for: origin.appendingPathComponent("high.m4s"), highVideo: true)
    let low = try proxy.proxyURL(for: origin.appendingPathComponent("low.m4s"), lowVideo: true)
    let client = URLSession(configuration: .ephemeral)
    let (stream, _) = try await client.bytes(from: startingLow ? low : high)
    var iterator = stream.makeAsyncIterator()
    let byte = try await iterator.next()
    XCTAssertEqual(byte, data.first)
    if startingLow {
      // Cancel only after the validated suffix reached the original reader.
      for _ in 1...4096 { _ = try await iterator.next() }
    }
    client.invalidateAndCancel()
    let pending = try XCTUnwrap(lock.withLock { held })
    // The proxy notices a closed socket on the next downstream send.
    // Advance the origin in small steps without completing the body.
    for i in (startingLow ? 2 : 1)...6 {
      try await Task.sleep(nanoseconds: 50_000_000)
      if proxy.diagnosticSnapshot["activeTasks"] == 0 { break }
      pending.client?.urlProtocol(pending, didLoad: data.subdata(in: (4096 * i)..<(4096 * (i + 1))))
    }
    let deadline = Date().addingTimeInterval(3)
    while proxy.diagnosticSnapshot["activeTasks"] != 0 && Date() < deadline {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertEqual(proxy.diagnosticSnapshot["activeTasks"], 0)
    XCTAssertEqual(scope.ledger.snapshot.currentBytes, 65536)
    let offset = try XCTUnwrap(scope.networkBytesReceived)
    XCTAssertTrue((4096..<65536).contains(offset))
    if afterRetry {
      // A headerless high retry or a partially delivered low suffix lost
      // its last reader. The opposite rendition now needs the same slot.
      let next = startingLow ? high : low
      do {
        _ = try await URLSession.shared.data(from: next)
        XCTFail("The interrupted response should close during video recovery")
      } catch {}
      XCTAssertEqual(scope.networkBytesReceived, offset + 4096)
      XCTAssertEqual(DashLoaderProtocol.captured.count, 3)
      let (body, _) = try await URLSession.shared.data(from: next)
      XCTAssertEqual(body, data)
      XCTAssertEqual(DashLoaderProtocol.captured.last?.value(forHTTPHeaderField: "Range"), "bytes=4096-65535")
      XCTAssertEqual(scope.networkBytesReceived, offset + 65536)
      return
    }
    if switchRendition {
      _ = try await URLSession.shared.data(from: low)
      XCTAssertNil(DashLoaderProtocol.captured.last?.value(forHTTPHeaderField: "Range"))
    }
    let (body, _) = try await URLSession.shared.data(from: high)
    XCTAssertEqual(body, data)
    XCTAssertEqual(DashLoaderProtocol.captured.last?.value(forHTTPHeaderField: "Range"),
                   switchRendition ? nil : "bytes=\(offset)-65535")
    XCTAssertEqual(DashLoaderProtocol.captured.count, switchRendition ? 3 : 2)
    if !switchRendition { XCTAssertEqual(scope.networkBytesReceived, 65536) }
  }

  func testVodAudioOnlyYieldsToAnActiveSlowHighRead() {
    func eligible(_ elapsed: TimeInterval, _ last: TimeInterval?) -> Bool {
      YlHlsMediaProxy.canYieldToHigh(elapsed: elapsed, lastByte: last, now: 10)
    }
    XCTAssertFalse(eligible(0.49, 10))
    XCTAssertTrue(eligible(0.5, 10))
    XCTAssertTrue(eligible(1.74, 9.76))
    XCTAssertFalse(eligible(1.75, 10))
    XCTAssertFalse(eligible(1, nil))
    XCTAssertFalse(eligible(1, 9.75))
    XCTAssertFalse(eligible(1, 10.1))
  }

  func testVodHighContinuationAccountsForTransferAndTransportBackoff() {
    func allowed(_ elapsed: TimeInterval, _ delivered: Int64, retries: Int = 3) -> Bool {
      YlHlsMediaProxy.canContinueHigh(elapsed: elapsed, delivered: delivered, length: 8192,
                                     configuration: .init(map: ["maxRetries": retries]))
    }
    XCTAssertTrue(allowed(0.24, 4096))
    XCTAssertFalse(allowed(0.25, 4096))
    XCTAssertFalse(allowed(0.1, 1024))
    XCTAssertTrue(allowed(0.25, 4096, retries: 1))
    XCTAssertFalse(allowed(0.1, 4096, retries: 0))
    XCTAssertFalse(allowed(0.1, 0))
    XCTAssertFalse(allowed(0.1, 8192))
  }

  func testVodRecoveryYieldPreservesTwoPlayableSeconds() {
    func delay(_ reserve: Double, _ age: Double, base: Int = 500, recovering: Bool = true) -> Double {
      YlHlsMediaProxy.audioYield(configuration: .init(map: ["baseRetryDelayMs": base]),
                                 reserve: reserve, age: age, recovering: recovering)
    }
    XCTAssertEqual(delay(2.75, 0.25), 0.5)
    XCTAssertEqual(delay(2.74, 0.25), 0)
    XCTAssertEqual(delay(10, 0.6), 0)
    XCTAssertEqual(delay(10, -0.01), 0)
    XCTAssertEqual(delay(.infinity, 0), 0)
    XCTAssertEqual(delay(10, 0, base: 100), 0.25)
    XCTAssertEqual(delay(3, 0), 1)
    XCTAssertEqual(delay(4, 0), 1.25)
    XCTAssertEqual(delay(5.9, 0, recovering: false), 0)
    XCTAssertEqual(delay(6, 0, recovering: false), 1)
    // A progressing suffix can borrow only the part of the extra
    // position interval that still leaves five seconds of playback.
    XCTAssertEqual(delay(6.25, 0.125, recovering: false), 1.125)
    XCTAssertEqual(delay(6.25, 0.251, recovering: false), 0)
    XCTAssertEqual(delay(7, 0, recovering: false), 1.25)
    XCTAssertEqual(delay(7, 0.6, recovering: false), 0)
    XCTAssertEqual(YlHlsMediaProxy.audioYield(configuration: .init(map: ["maxRetryDelayMs": 600]),
      reserve: 7, age: 0, recovering: false), 0.6)
  }

  func testVodHighPacingResumesAfterUnansweredVideoRetryAndRenewsOnNextLoss() async throws {
    let origin = URL(string: "https://example.test/")!
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    let config = DashLoaderProtocol.configuration { task in
      let count = DashLoaderProtocol.captured.count
      if count == 1 || count == 3 {
        task.client?.urlProtocol(task, didFailWithError: URLError(.networkConnectionLost))
        return
      }
      DispatchQueue.global().async {
        if count == 2 { _ = gate.wait(timeout: .now() + 5) }
        task.respond(Data([7]), headers: ["Content-Length": "1"])
      }
    }
    let proxy = try YlHlsMediaProxy(originURL: origin, headers: [:],
      configuration: .init(map: ["baseRetryDelayMs": 10]), resumeVod: true,
      sessionFactory: { _, delegate, queue in URLSession(configuration: config, delegate: delegate, delegateQueue: queue) })
    defer { proxy.cancelAll() }
    let client = URLSession(configuration: .ephemeral)
    defer { client.invalidateAndCancel() }
    XCTAssertTrue(proxy.canPaceHighVideo(at: ProcessInfo.processInfo.systemUptime))
    let url = try proxy.proxyURL(for: origin.appendingPathComponent("first.m4s"), highVideo: true)
    async let pending = client.data(from: url)
    let deadline = Date().addingTimeInterval(2)
    while DashLoaderProtocol.captured.count < 2 && Date() < deadline {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertEqual(DashLoaderProtocol.captured.count, 2)
    let first = try XCTUnwrap(proxy.videoRecoveryTime(for: origin))
    // Even a long backoff or stalled retry must finish before pacing resumes.
    XCTAssertFalse(proxy.canPaceHighVideo(at: first + 13))
    gate.signal()
    let (body, _) = try await pending
    XCTAssertEqual(body, Data([7]))
    XCTAssertFalse(proxy.canPaceHighVideo(at: first + 11.999))
    XCTAssertTrue(proxy.canPaceHighVideo(at: first + 12))
    let next = try proxy.proxyURL(for: origin.appendingPathComponent("next.m4s"), highVideo: true)
    _ = try await client.data(from: next)
    let second = try XCTUnwrap(proxy.videoRecoveryTime(for: origin))
    XCTAssertGreaterThan(second, first)
    XCTAssertFalse(proxy.canPaceHighVideo(at: first + 12))
    XCTAssertTrue(proxy.canPaceHighVideo(at: second + 12))
    XCTAssertNil(proxy.lastVodLossTime)
    XCTAssertEqual(DashLoaderProtocol.captured.count, 4)
    proxy.cancelAll()
    XCTAssertFalse(proxy.canPaceHighVideo(at: second + 12))
  }

  func testVodDepartureCancelsQueuedHighOnRetirementAndReleasesOnReturn() async throws {
    let origin = URL(string: "https://example.test/")!
    let config = DashLoaderProtocol.configuration { task in
      if DashLoaderProtocol.captured.count == 1 {
        task.client?.urlProtocol(task, didFailWithError: URLError(.networkConnectionLost))
      } else {
        task.respond(Data([7]), headers: ["Content-Type": "video/mp4", "Content-Length": "1"])
      }
    }
    let proxy = try YlHlsMediaProxy(originURL: origin, headers: [:],
      configuration: .init(map: [:]), resumeVod: true, immutableVideoOrigins: [origin.absoluteString],
      sessionFactory: { _, delegate, queue in URLSession(configuration: config, delegate: delegate, delegateQueue: queue) })
    defer { proxy.cancelAll() }
    let client = URLSession(configuration: .ephemeral)
    defer { client.invalidateAndCancel() }
    func high(_ name: String) throws -> URL {
      try proxy.proxyURL(for: origin.appendingPathComponent(name), highVideo: true)
    }
    _ = try await client.data(from: high("retry.m4s"))
    XCTAssertEqual(DashLoaderProtocol.captured.count, 2)
    XCTAssertNotNil(proxy.videoRecoveryTime(for: origin))

    func waitForQueue() async throws {
      let deadline = Date().addingTimeInterval(2)
      while proxy.diagnosticSnapshot["suspendedTasks"] != 1 && Date() < deadline {
        try await Task.sleep(nanoseconds: 10_000_000)
      }
      XCTAssertEqual(proxy.diagnosticSnapshot["suspendedTasks"], 1)
    }
    let first = try high("leaving.m4s")
    proxy.noteHighReserve(seconds: 9, leaving: true)
    async let leaving = client.data(from: first)
    try await waitForQueue()
    proxy.setHighPrefetchPaused(true)
    try await Task.sleep(nanoseconds: 1_100_000_000)
    XCTAssertEqual(DashLoaderProtocol.captured.count, 2, "The departure deadline must not open a paused GET")
    proxy.setHighPrefetchPaused(false)
    proxy.noteHighReserve(seconds: 9)
    let (body, _) = try await leaving
    XCTAssertEqual(body, Data([7]))
    XCTAssertEqual(DashLoaderProtocol.captured.count, 3)

    let next = try high("retiring.m4s")
    proxy.setHighPrefetchPaused(true)
    async let retiring = client.data(from: next)
    try await waitForQueue()
    _ = proxy.retireVodTimeline(pausedFor: 12)
    _ = try? await retiring
    XCTAssertEqual(DashLoaderProtocol.captured.count, 3, "No speculative GET on the retired timeline")
    XCTAssertEqual(proxy.diagnosticSnapshot["activeTasks"], 0)
    _ = try await client.data(from: high("retiring.m4s"))
    XCTAssertEqual(DashLoaderProtocol.captured.count, 4)

    let low = try proxy.proxyURL(for: origin.appendingPathComponent("low.m4s"), lowVideo: true)
    _ = try await client.data(from: low)
    let now = ProcessInfo.processInfo.systemUptime
    XCTAssertFalse(proxy.fallbackNearPause(pausedFor: 5, now: now + 5))
    XCTAssertTrue(proxy.fallbackNearPause(pausedFor: 12, now: now + 12))
    XCTAssertFalse(proxy.fallbackNearPause(pausedFor: 12, now: now + 13))
    _ = try await client.data(from: high("return.m4s"))
    XCTAssertFalse(proxy.fallbackNearPause(pausedFor: 12, now: now + 12))
    _ = try await client.data(from: low)
    _ = proxy.retireVodTimeline(pausedFor: 12)
    XCTAssertFalse(proxy.fallbackNearPause(pausedFor: 12, now: now + 12))

    // No earlier transport failure is needed to retire a queued GET.
    let clean = try YlHlsMediaProxy(originURL: origin, headers: [:],
      configuration: .init(map: [:]), resumeVod: true, immutableVideoOrigins: [origin.absoluteString],
      immutableAudioOrigins: [origin.absoluteString],
      sessionFactory: { _, delegate, queue in URLSession(configuration: config, delegate: delegate, delegateQueue: queue) })
    defer { clean.cancelAll() }
    XCTAssertNil(clean.videoRecoveryTime(for: origin))
    let url = try clean.proxyURL(for: origin.appendingPathComponent("fresh.m4s"), highVideo: true)
    let audio = try clean.proxyURL(for: origin.appendingPathComponent("future.m4s"), alternateAudio: true)
    let map = try clean.proxyURL(for: origin.appendingPathComponent("init.m4s"),
                                 alternateAudio: true, audioInitialization: true)
    // A transient interruption releases the audio reader immediately
    // on the next active sample. An initialization never waits.
    clean.noteHighReserve(seconds: 8, leaving: true)
    async let pendingAudio = client.data(from: audio)
    let queued = Date().addingTimeInterval(2)
    while clean.diagnosticSnapshot["suspendedTasks"] != 1 && Date() < queued {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertEqual(clean.diagnosticSnapshot["suspendedTasks"], 1)
    let (initial, _) = try await client.data(from: map)
    XCTAssertEqual(initial, Data([7]))
    XCTAssertEqual(clean.diagnosticSnapshot["suspendedTasks"], 1)
    clean.noteHighReserve(seconds: 8)
    let (received, _) = try await pendingAudio
    XCTAssertEqual(received, Data([7]))

    let count = DashLoaderProtocol.captured.count
    clean.setHighPrefetchPaused(true)
    async let paused = client.data(from: url)
    async let pausedAudio = client.data(from: audio)
    let deadline = Date().addingTimeInterval(2)
    while clean.diagnosticSnapshot["suspendedTasks"] != 2 && Date() < deadline {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertEqual(clean.diagnosticSnapshot["suspendedTasks"], 2)
    _ = clean.retireVodTimeline(pausedFor: 25)
    _ = try? await paused
    _ = try? await pausedAudio
    XCTAssertEqual(DashLoaderProtocol.captured.count, count)
    XCTAssertEqual(clean.diagnosticSnapshot["activeTasks"], 0)
  }

  func testVodHighPrefetchNeedsFreshPlaybackHeadroom() {
    func wait(_ reserve: Double, age: Double = 0, config: [String: Any?] = [:]) -> Double {
      YlHlsMediaProxy.videoYield(configuration: .init(map: config), reserve: reserve, age: age)
    }
    XCTAssertEqual(wait(8), 1)
    XCTAssertEqual(wait(6.5, age: 0.5), 1)
    XCTAssertEqual(wait(6.4, age: 0.5), 0)
    XCTAssertEqual(wait(9, age: 0.6), 0)
    XCTAssertEqual(wait(9, age: -1), 0)
    XCTAssertEqual(wait(.nan), 0)
    XCTAssertEqual(wait(.infinity), 0)
    XCTAssertEqual(wait(8, config: ["readTimeoutMs": 1000]), 0.1)
    XCTAssertEqual(wait(8, config: ["maxRetryDelayMs": 20]), 0.02)
    XCTAssertEqual(wait(8, config: ["baseRetryDelayMs": 0]), 0)
  }

  func testVodSlowHighPrefetchYieldsToAudioAndReleasesOnBufferLoss() async throws {
    let origin = URL(string: "https://example.test/")!
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    let data = Data([1, 2, 3])
    let config = DashLoaderProtocol.configuration { task in
      let headers = ["Content-Type": "video/mp4", "Content-Length": "3"]
      switch task.request.url?.lastPathComponent {
      case "audio.m4s":
        DispatchQueue.global().async {
          _ = gate.wait(timeout: .now() + 5)
          task.respond(data, headers: headers)
        }
      case "slow.m4s":
        DispatchQueue.global().asyncAfter(deadline: .now() + 1.05) {
          task.respond(data, headers: headers)
        }
      default: task.respond(data, headers: headers)
      }
    }
    let proxy = try YlHlsMediaProxy(originURL: origin, headers: [:],
      configuration: .init(map: [:]), resumeVod: true,
      sessionFactory: { _, delegate, queue in URLSession(configuration: config, delegate: delegate, delegateQueue: queue) })
    defer { proxy.cancelAll() }
    let client = URLSession(configuration: .ephemeral)
    defer { client.invalidateAndCancel() }
    let audio = try proxy.proxyURL(for: origin.appendingPathComponent("audio.m4s"), alternateAudio: true)
    let slow = try proxy.proxyURL(for: origin.appendingPathComponent("slow.m4s"), highVideo: true)
    let high = try proxy.proxyURL(for: origin.appendingPathComponent("high.m4s"), highVideo: true)
    let low = try proxy.proxyURL(for: origin.appendingPathComponent("low.m4s"))
    async let pending = client.data(from: audio)
    _ = try await client.data(from: slow)
    proxy.noteHighReserve(seconds: 9)
    async let queued = client.data(from: high)
    let deadline = Date().addingTimeInterval(1)
    while proxy.diagnosticSnapshot["videoYields"] == nil && Date() < deadline {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertEqual(proxy.diagnosticSnapshot["videoYields"], 1)
    XCTAssertFalse(DashLoaderProtocol.captured.contains { $0.url?.lastPathComponent == "high.m4s" })
    let (fallback, _) = try await client.data(from: low)
    XCTAssertEqual(fallback, data)
    proxy.noteHighReserve(seconds: 1)
    let (video, _) = try await queued
    XCTAssertEqual(video, data)
    gate.signal()
    let (sound, _) = try await pending
    XCTAssertEqual(sound, data)
    let upstream = DashLoaderProtocol.captured
    XCTAssertEqual(upstream.count, 4)
    XCTAssertTrue(upstream.allSatisfy { $0.url?.query == nil })
    XCTAssertEqual(upstream.suffix(2).compactMap { $0.url?.lastPathComponent }, ["low.m4s", "high.m4s"])
  }

  func testVodHighAdmissionChecksForAudioAcrossOnePositionUpdate() async throws {
    let origin = URL(string: "https://example.test/")!
    let data = Data([1, 2, 3])
    let config = DashLoaderProtocol.configuration { task in
      let delay = task.request.url?.lastPathComponent == "slow.m4s" ? 1.05 : 0
      DispatchQueue.global().asyncAfter(deadline: .now() + delay) {
        task.respond(data, headers: ["Content-Type": "video/mp4", "Content-Length": "3"])
      }
    }
    let proxy = try YlHlsMediaProxy(originURL: origin, headers: [:],
      configuration: .init(map: [:]), resumeVod: true,
      sessionFactory: { _, delegate, queue in URLSession(configuration: config, delegate: delegate, delegateQueue: queue) })
    defer { proxy.cancelAll() }
    let client = URLSession(configuration: .ephemeral)
    defer { client.invalidateAndCancel() }
    let slow = try proxy.proxyURL(for: origin.appendingPathComponent("slow.m4s"), highVideo: true)
    let audio = try proxy.proxyURL(for: origin.appendingPathComponent("audio.m4s"), alternateAudio: true)
    let high = try proxy.proxyURL(for: origin.appendingPathComponent("high.m4s"), highVideo: true)
    _ = try await client.data(from: slow)
    _ = try await client.data(from: audio)
    try await Task.sleep(nanoseconds: 130_000_000)
    proxy.noteHighReserve(seconds: 9)
    let start = ProcessInfo.processInfo.systemUptime
    let (picture, _) = try await client.data(from: high)
    XCTAssertEqual(picture, data)
    XCTAssertEqual(proxy.diagnosticSnapshot["videoYields"], 1)
    XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 0.5)
    XCTAssertEqual(DashLoaderProtocol.captured.count, 3)
  }

  func testVodSlowHighNeedsResponseAndAudioBeforePacingRefill() async throws {
    let origin = URL(string: "https://example.test/")!
    let open = DispatchSemaphore(value: 0)
    let finish = DispatchSemaphore(value: 0)
    let sound = DispatchSemaphore(value: 0)
    defer { open.signal(); finish.signal(); sound.signal() }
    let data = Data([1, 2, 3])
    let config = DashLoaderProtocol.configuration { task in
      let headers = ["Content-Type": "video/mp4", "Content-Length": "3"]
      DispatchQueue.global().async {
        if task.request.url?.lastPathComponent == "audio.m4s" {
          _ = sound.wait(timeout: .now() + 5)
          task.respond(data, headers: headers)
        } else {
          _ = open.wait(timeout: .now() + 5)
          task.respond(data.prefix(1), headers: headers, finish: false)
          _ = finish.wait(timeout: .now() + 5)
          task.client?.urlProtocol(task, didLoad: data.suffix(2))
          task.client?.urlProtocolDidFinishLoading(task)
        }
      }
    }
    let proxy = try YlHlsMediaProxy(originURL: origin, headers: [:],
      configuration: .init(map: [:]), resumeVod: true,
      sessionFactory: { _, delegate, queue in URLSession(configuration: config, delegate: delegate, delegateQueue: queue) })
    defer { proxy.cancelAll() }
    let client = URLSession(configuration: .ephemeral)
    defer { client.invalidateAndCancel() }
    let audio = try proxy.proxyURL(for: origin.appendingPathComponent("audio.m4s"), alternateAudio: true)
    let high = try proxy.proxyURL(for: origin.appendingPathComponent("high.m4s"), highVideo: true)
    async let video = client.data(from: high)
    async let pending = client.data(from: audio)
    let start = Date().addingTimeInterval(1)
    while DashLoaderProtocol.captured.count < 2 && Date() < start {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertEqual(DashLoaderProtocol.captured.count, 2)
    try await Task.sleep(nanoseconds: 1_300_000_000)
    XCTAssertFalse(proxy.noteHighReserve(seconds: 9))
    open.signal()
    let deadline = Date().addingTimeInterval(1)
    var paced = false
    while !paced && Date() < deadline {
      try await Task.sleep(nanoseconds: 10_000_000)
      XCTAssertFalse(proxy.noteHighReserve(seconds: 1))
      paced = proxy.noteHighReserve(seconds: 9)
    }
    XCTAssertTrue(paced)
    XCTAssertFalse(proxy.noteHighReserve(seconds: 9))
    finish.signal()
    let (picture, _) = try await video
    XCTAssertEqual(picture, data)
    XCTAssertFalse(proxy.noteHighReserve(seconds: 9))
    sound.signal()
    let (track, _) = try await pending
    XCTAssertEqual(track, data)
  }

  func testVodSlowHighRefillPreservesMinimumAndRecoveryTargets() {
    func refill(high: Bool = true, slow: Bool = true, minimum: Double = 10,
                recovering: Bool = false, limited: Bool = false) -> Double {
      YlAvPlayerStatePolicy.hlsRefillTarget(high: 18.75, minimum: minimum, current: 18.75,
        ahead: 11.75, recovering: recovering, limitAlternateAudio: limited,
        highWithAudio: high, slowHighRead: slow)
    }
    XCTAssertEqual(refill(), 10)
    XCTAssertEqual(refill(minimum: 0), 18.75)
    XCTAssertEqual(refill(minimum: 14), 14)
    XCTAssertEqual(refill(high: false), 18.75)
    XCTAssertEqual(refill(slow: false), 18.75)
    XCTAssertEqual(refill(recovering: true), 12.5)
    XCTAssertEqual(refill(limited: true), 10)

    func upgrade(_ high: Double = 18.75, recovering: Bool = false, limited: Bool = false) -> Double {
      YlAvPlayerStatePolicy.hlsRefillTarget(high: high, minimum: 10, current: 12.5, ahead: 18,
        recovering: recovering, limitAlternateAudio: limited, refillingUpgrade: true)
    }
    XCTAssertEqual(upgrade(), 19.75)
    XCTAssertEqual(upgrade(29.5), 30)
    XCTAssertEqual(upgrade(recovering: true), 12.5)
    XCTAssertEqual(upgrade(limited: true), 10)
  }

  func testVodHighRefillAllowsOneReadBeforeCoastingOnALateSegment() {
    func target(_ ahead: Double, current: Double = 18.75, active: Bool = true,
                minimum: Double = 10, recovering: Bool = false,
                limited: Bool = false, slow: Bool = false) -> Double {
      YlAvPlayerStatePolicy.hlsRefillTarget(high: 18.75, minimum: minimum, current: current,
        ahead: ahead, recovering: recovering, limitAlternateAudio: limited,
        highWithAudio: active, slowHighRead: slow)
    }

    // On device the high picture arrived before the pending segment
    // completed. Coasting immediately leaves the next read exposed
    // to an outage. The completion is visible one or two ticks later.
    let full = target(23 - 8.015)
    XCTAssertEqual(full, 18.75)
    XCTAssertEqual(target(23 - 8.25, current: full), full)
    for position in [8.5, 8.75] {
      let coast = target(24 - position, current: full)
      XCTAssertEqual(coast, 13.625)
      XCTAssertEqual(target(25 - 9.5, current: coast), coast)
      XCTAssertEqual(target(25 - 11.5, current: coast), 16.625)
    }
    XCTAssertEqual(target(15.125), 13.625)
    XCTAssertEqual(target(15.124), full)
    XCTAssertEqual(target(15.5, current: 16.625), 16.625)
    XCTAssertEqual(target(15.5, current: 10), full)
    XCTAssertEqual(target(15.5, active: false), full)
    XCTAssertEqual(target(15.5, minimum: 13), full)
    XCTAssertEqual(target(15.5, recovering: true), 12.5)
    XCTAssertEqual(target(15.5, limited: true), 10)
    XCTAssertEqual(target(15.5, slow: true), 10)
  }

  func testVodHighFrameKeepsCoastingAcrossAnInflightSegment() {
    func target(_ current: Double, _ ahead: Double, high: Bool = true, recovering: Bool = false) -> Double {
      YlAvPlayerStatePolicy.hlsRefillTarget(high: 18.75, minimum: 10, current: current, ahead: ahead,
        recovering: recovering, highWithAudio: high)
    }

    // First high frame at 8 s with 24 s loaded. The pending segment
    // finishes before the next position callback at 8.25 s.
    let coast = target(18.75, 24 - 8)
    XCTAssertEqual(coast, 13.625)
    XCTAssertEqual(target(coast, 25 - 8.25), coast)
    XCTAssertEqual(target(coast, 17.749), coast)
    XCTAssertEqual(target(coast, 17.75), 16.625)
    XCTAssertEqual(target(coast, 13.625), 16.625)
    XCTAssertEqual(target(18.75, 16.75), 16.625)
    XCTAssertEqual(target(coast, 16.75, high: false), 18.75)
    XCTAssertEqual(target(coast, 16.75, recovering: true), 12.5)
  }

  func testVodHighVideoWithAudioCoastsOnlyWithEnoughReserve() {
    func fill(_ current: Double, _ ahead: Double, high: Double = 18.75, minimum: Double = 10,
              active: Bool = true, recovering: Bool = false, limited: Bool = false) -> Double {
      YlAvPlayerStatePolicy.hlsRefillTarget(high: high, minimum: minimum, current: current, ahead: ahead,
        recovering: recovering, limitAlternateAudio: limited, highWithAudio: active)
    }
    // A separate audio track may be ahead of video. Only the contiguous
    // interval playable at this position qualifies for a smaller target.
    let ahead = YlDashAutoRecoveryPolicy.contiguousAhead(position: 8, ranges: [(8, 20), (21, 29)])
    XCTAssertEqual(fill(18.75, ahead), 18.75)
    XCTAssertEqual(fill(18.75, 15.615), 13.625)
    XCTAssertEqual(fill(18.75, 15.625), 13.625)
    XCTAssertEqual(fill(13.625, 14.625), 13.625)
    XCTAssertEqual(fill(13.625, 13.625), 16.625)
    XCTAssertEqual(fill(16.625, 13.125), 16.625)
    XCTAssertEqual(fill(16.625, 15.625), 16.625)
    XCTAssertEqual(fill(18.75, 16.5), 13.625)
    XCTAssertEqual(fill(18.75, 16.625), 16.625)
    XCTAssertEqual(fill(13.625, 17.75), 16.625)
    XCTAssertEqual(fill(16.625, 12.625), 18.75)
    XCTAssertEqual(fill(13.625, 12.5), 18.75)
    XCTAssertEqual(fill(13.625, 0), 18.75)
    XCTAssertEqual(fill(16.625, 14, active: false), 18.75)
    XCTAssertEqual(fill(16.625, 14, recovering: true), 12.5)
    XCTAssertEqual(fill(16.625, 14, limited: true), 10)
    // A larger configured minimum leaves less room for coasting.
    XCTAssertEqual(fill(18.75, 15.625, minimum: 13), 14.625)
    XCTAssertEqual(fill(14.625, 14.625, minimum: 13), 15.625)
    XCTAssertEqual(fill(14.625, 14, minimum: 14), 18.75)
    XCTAssertEqual(fill(11.5, 11, high: 15), 12.5)
    XCTAssertEqual(fill(18.75, 16, active: false), 18.75)
    XCTAssertEqual(fill(18.75, 16, recovering: true), 12.5)
    XCTAssertEqual(fill(18.75, 16, limited: true), 10)
    XCTAssertEqual(fill(15, 13, high: 15), 11.5)
    XCTAssertEqual(fill(15, 14, high: 15), 12.5)
    XCTAssertEqual(fill(12, 10, high: 12), 12)
    XCTAssertEqual(fill(18.75, 16, minimum: 16), 18.75)
  }

  func testVodSecondAudioReaderGetsStreamingPrefixAndRemainingBodyOnce() async throws {
    try await checkJoinedStreamingPrefix(audio: true)
  }

  func testVodSecondVideoReaderSharesOnlyTheLiveImmutablePrefix() async throws {
    try await checkJoinedStreamingPrefix(audio: false)
  }

  private func checkJoinedStreamingPrefix(audio: Bool) async throws {
    let origin = URL(string: "https://example.test/")!
    let prefix = Data(repeating: 0x15, count: 4096)
    let suffix = Data(repeating: 0x31, count: 4096)
    let fresh = Data(repeating: 0x42, count: 8192)
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    let configuration = DashLoaderProtocol.configuration { task in
      let headers = ["Content-Type": audio ? "audio/mp4" : "video/mp4", "Accept-Ranges": "bytes",
                     "Content-Length": "8192", "Cache-Control": "no-store"]
      if DashLoaderProtocol.captured.count > 1 {
        task.respond(fresh, headers: headers)
        return
      }
      task.respond(prefix, headers: headers, finish: false)
      DispatchQueue.global().async {
        _ = gate.wait(timeout: .now() + 5)
        task.client?.urlProtocol(task, didLoad: suffix)
        task.client?.urlProtocolDidFinishLoading(task)
      }
    }
    let proxy = try YlHlsMediaProxy(originURL: origin, headers: [:],
      configuration: .init(map: [:]), resumeVod: true,
      immutableVideoOrigins: audio ? [] : [origin.absoluteString], immutableAudioOrigins: audio ? [origin.absoluteString] : [],
      sessionFactory: { _, delegate, queue in URLSession(configuration: configuration, delegate: delegate, delegateQueue: queue) })
    defer { proxy.cancelAll() }
    let url = try proxy.proxyURL(for: origin.appendingPathComponent("stream.m4s"), alternateAudio: audio)
    let first = URLSession(configuration: .ephemeral)
    defer { first.invalidateAndCancel() }
    let (stream, _) = try await first.bytes(from: url)
    var data = Data()
    for try await byte in stream {
      data.append(byte)
      if data.count == prefix.count {
        let (second, _) = try await URLSession.shared.bytes(from: url)
        var copy = Data()
        for try await next in second {
          copy.append(next)
          if copy.count == prefix.count { gate.signal() }
        }
        XCTAssertEqual(copy, prefix + suffix)
      }
    }
    XCTAssertEqual(data, prefix + suffix)
    XCTAssertEqual(DashLoaderProtocol.captured.count, 1)
    let (next, _) = try await first.data(from: url)
    XCTAssertEqual(next, fresh)
    XCTAssertEqual(DashLoaderProtocol.captured.count, 2)
  }

  func testVodAlternateAudioOpensReserveAfterVariantSelection() {
    let low = CGSize(width: 320, height: 180)
    func step(_ position: Double, _ rate: Float = 1.25, tick: Int64 = 250,
              displayed: CGSize? = nil) -> YlAvPlayerStatePolicy.OpeningStep {
      YlAvPlayerStatePolicy.openingStep(position: position, rate: rate, intervalMs: tick,
        displayed: displayed ?? low, low: low, alternateAudio: true)
    }
    XCTAssertEqual(step(3.374), .normal)
    XCTAssertEqual(step(3.5), .finishLowRead)
    XCTAssertEqual(step(3.625), .selectVariant)
    XCTAssertEqual(step(3.5, 1.5), .finishLowRead)
    XCTAssertEqual(step(4), .normal)
    XCTAssertEqual(step(3.5, 1), .normal)
    XCTAssertEqual(step(3.5, 2), .normal)
    XCTAssertEqual(step(3.5, tick: 500), .normal)
    XCTAssertEqual(step(3.5, displayed: CGSize(width: 640, height: 360)), .normal)
  }

  func testVodAudioJoinNeedsRecentContiguousPlaybackReserve() {
    func waitMs(_ reserve: Double, age: Double = 0, cap: Int = 8000) -> Int64 {
      YlHlsMediaProxy.audioJoinMs(configuration: .init(map: ["maxRetryDelayMs": cap]),
        scheduledMs: 1500, reserve: reserve, age: age)
    }
    XCTAssertEqual(waitMs(3.5, age: 0.5), 1000)
    XCTAssertEqual(waitMs(7.5, age: 0.5), 5000)
    XCTAssertEqual(waitMs(6.5, age: 0.25), 4250)
    XCTAssertEqual(waitMs(3.49, age: 0.5), 0)
    XCTAssertEqual(waitMs(12, age: 0.6), 0)
    XCTAssertEqual(waitMs(10, age: -1), 0)
    XCTAssertEqual(waitMs(.nan), 0)
    XCTAssertEqual(waitMs(.infinity), 0)
    XCTAssertEqual(waitMs(5, cap: 1600), 100)
    XCTAssertEqual(waitMs(5, cap: 1500), 0)
  }

  func testVodLateAudioReaderJoinsRetryWithoutReplayingCompletedBody() async throws {
    try await checkAudioRetry(join: true)
  }

  func testVodLateAudioReaderSharesPendingImmutableSuffix() async throws {
    let origin = URL(string: "https://example.test/")!
    let prefix = Data(repeating: 0x21, count: 3072)
    let suffix = Data(repeating: 0x42, count: 5120)
    let fresh = Data(repeating: 0x77, count: 8192)
    let headers = ["Content-Length": "8192", "Accept-Ranges": "bytes", "Content-Type": "audio/mp4",
                   "Cache-Control": "no-store"]
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    let configuration = DashLoaderProtocol.configuration { task in
      switch DashLoaderProtocol.captured.count {
      case 1, 4, 5: // Video loss, then two unanswered attempts to resume audio.
        task.client?.urlProtocol(task, didFailWithError: URLError(.networkConnectionLost))
      case 2: task.respond(Data([1]), headers: ["Content-Length": "1"])
      case 3:
        task.respond(prefix, headers: headers, finish: false)
        DispatchQueue.global().async {
          _ = gate.wait(timeout: .now() + 4)
          task.client?.urlProtocol(task, didFailWithError: URLError(.networkConnectionLost))
        }
      case 6:
        task.respond(suffix, status: 206, headers: ["Content-Range": "bytes 3072-8191/8192",
          "Content-Type": "audio/mp4", "Content-Length": "5120"])
      default: task.respond(fresh, headers: headers)
      }
    }
    let proxy = try YlHlsMediaProxy(originURL: origin, headers: [:],
      configuration: .init(map: ["maxRetries": 2, "baseRetryDelayMs": 150]),
      resumeVod: true, immutableAudioOrigins: [origin.absoluteString],
      sessionFactory: { _, delegate, queue in URLSession(configuration: configuration, delegate: delegate, delegateQueue: queue) })
    defer { proxy.cancelAll() }
    let audio = try proxy.proxyURL(for: origin.appendingPathComponent("audio.m4s"), alternateAudio: true)
    let peer = URLSession(configuration: .ephemeral)
    defer { peer.invalidateAndCancel() }
    _ = try await peer.data(from: proxy.proxyURL(for: origin.appendingPathComponent("video.m4s")))
    var bytes = Data()
    do {
      let (stream, _) = try await peer.bytes(from: audio)
      for try await byte in stream {
        bytes.append(byte)
        if bytes.count == prefix.count { gate.signal() }
      }
    } catch {
      XCTAssertEqual((error as NSError).domain, NSURLErrorDomain)
    }
    XCTAssertEqual(bytes, prefix)
    async let first = peer.data(from: audio)
    let deadline = Date().addingTimeInterval(3)
    while proxy.diagnosticSnapshot["audioJoinWaits"] == nil && Date() < deadline {
      proxy.noteAudioReserve(seconds: 7)
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertEqual(proxy.diagnosticSnapshot["audioJoinWaits"], 1)
    XCTAssertEqual(DashLoaderProtocol.captured.count, 5)
    let (second, _) = try await URLSession.shared.data(from: audio)
    let (one, _) = try await first
    XCTAssertEqual(one, prefix + suffix)
    XCTAssertEqual(second, one)
    XCTAssertEqual(proxy.diagnosticSnapshot["joinedRequests"], 1)
    XCTAssertEqual(DashLoaderProtocol.captured.count, 6)
    XCTAssertTrue(DashLoaderProtocol.captured.dropFirst(3).allSatisfy {
      $0.value(forHTTPHeaderField: "Range") == "bytes=3072-8191"
    })
    let (next, _) = try await peer.data(from: audio)
    XCTAssertEqual(next, fresh)
    XCTAssertNil(DashLoaderProtocol.captured.last?.value(forHTTPHeaderField: "Range"))
  }

  func testVodAudioRetryDoesNotWaitOutDepletedReserve() async throws {
    try await checkAudioRetry(join: false)
  }

  private func checkAudioRetry(join: Bool, audioOnly: Bool = false) async throws {
    let origin = URL(string: "https://example.test/")!
    let payload = Data(repeating: 0x21, count: 371)
    let fresh = Data(repeating: 0x33, count: 371)
    let configuration = DashLoaderProtocol.configuration { task in
      let count = DashLoaderProtocol.captured.count + (audioOnly ? 2 : 0)
      if [1, 3, 4].contains(count) {
        task.client?.urlProtocol(task, didFailWithError: URLError(.networkConnectionLost))
      } else {
        task.respond(count == 6 ? fresh : payload, headers: ["Content-Length": "371", "Cache-Control": "no-store"])
      }
    }
    let proxy = try YlHlsMediaProxy(originURL: origin, headers: [:],
      configuration: .init(map: ["maxRetries": 2, "baseRetryDelayMs": 150]), resumeVod: true,
      immutableAudioOrigins: audioOnly ? [origin.absoluteString] : [],
      sessionFactory: { _, delegate, queue in URLSession(configuration: configuration, delegate: delegate, delegateQueue: queue) })
    defer { proxy.cancelAll() }
    let video = try proxy.proxyURL(for: origin.appendingPathComponent("video.m4s"))
    let audio = try proxy.proxyURL(for: origin.appendingPathComponent("audio.m4s"), alternateAudio: true)
    let client = URLSession(configuration: .ephemeral)
    defer { client.invalidateAndCancel() }
    if audioOnly {
      XCTAssertNil(proxy.videoRecoveryTime(for: origin))
    } else {
      _ = try await client.data(from: video)
      XCTAssertNotNil(proxy.videoRecoveryTime(for: origin))
    }
    let retries = audioOnly ? 2 : 4
    async let first = client.data(from: audio)
    let deadline = Date().addingTimeInterval(3)
    while proxy.diagnosticSnapshot["audioJoinWaits"] == nil && Date() < deadline {
      proxy.noteAudioReserve(seconds: 7)
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertEqual(proxy.diagnosticSnapshot["audioJoinWaits"], 1)
    XCTAssertEqual(DashLoaderProtocol.captured.count, retries)
    let start = ProcessInfo.processInfo.systemUptime
    if join {
      let (second, _) = try await URLSession.shared.data(from: audio)
      XCTAssertEqual(second, payload)
      XCTAssertEqual(proxy.diagnosticSnapshot["joinedRequests"], 1)
    } else {
      proxy.noteAudioReserve(seconds: 0.2)
    }
    let (one, _) = try await first
    // The full extra wait at this retry budget is 1.5 seconds.
    XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 1.25)
    XCTAssertEqual(one, payload)
    XCTAssertEqual(DashLoaderProtocol.captured.count, retries + 1)
    let (next, _) = try await client.data(from: audio)
    XCTAssertEqual(next, fresh)
    XCTAssertEqual(DashLoaderProtocol.captured.count, retries + 2)
  }

  func testVodUnansweredAudioRetryStreamsBeforeCompletion() async throws {
    let origin = URL(string: "https://example.test/track.m4s")!
    let scope = try YlManagedBufferLedger(maxBytes: 1024 * 1024).makeScope(maxBytes: nil)
    let payload = Data(repeating: 0x33, count: 8192)
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    let configuration = DashLoaderProtocol.configuration { task in
      if DashLoaderProtocol.captured.count == 1 {
        task.client?.urlProtocol(task, didFailWithError: URLError(.networkConnectionLost))
        return
      }
      let headers = ["Content-Type": "audio/mp4", "Cache-Control": "no-store", "Content-Length": "8192"]
      task.respond(payload.prefix(4096), headers: headers, finish: false)
      DispatchQueue.global().async {
        _ = gate.wait(timeout: .now() + 5)
        task.client?.urlProtocol(task, didLoad: Data(payload.suffix(4096)))
        task.client?.urlProtocolDidFinishLoading(task)
      }
    }
    let proxy = try YlHlsMediaProxy(originURL: origin, headers: [:],
      configuration: .init(map: ["maxRetries": 1, "baseRetryDelayMs": 10]), trafficScope: scope,
      resumeVod: true, sessionFactory: { _, delegate, queue in
        URLSession(configuration: configuration, delegate: delegate, delegateQueue: queue)
      })
    defer { proxy.cancelAll() }
    let audio = try proxy.proxyURL(for: origin, alternateAudio: true)
    let client = URLSession(configuration: .ephemeral)
    defer { client.invalidateAndCancel() }
    let (bytes, _) = try await client.bytes(from: audio)
    var received = Data()
    for try await byte in bytes {
      received.append(byte)
      if received.count == 4096 {
        XCTAssertEqual(scope.networkBytesReceived, 4096)
        XCTAssertEqual(scope.ledger.snapshot.currentBytes, 0)
        gate.signal()
      }
    }
    XCTAssertEqual(received, payload)
    XCTAssertEqual(DashLoaderProtocol.captured.count, 2)
    XCTAssertEqual(scope.networkBytesReceived, 8192)
    XCTAssertNil(proxy.lastVodLossTime)
  }
  #endif

  func testVodParallelAudioSharesOnlyIdenticalUnansweredReads() async throws {
    let gate = DispatchSemaphore(value: 0)
    let server = try DashHTTPServer()
    defer { gate.signal(); server.close() }
    let origin = server.url("/shared.m4s?v=1")
    let proxy = try YlHlsMediaProxy(originURL: origin, headers: [:],
      configuration: .init(map: [:]), resumeVod: true)
    defer { proxy.cancelAll() }
    let audio = try proxy.proxyURL(for: origin, alternateAudio: true)
    let payload = Data((0..<65536).map { UInt8(truncatingIfNeeded: $0 / 211) })
    server.handler = { _ in
      _ = gate.wait(timeout: .now() + 5)
      return (200, ["Cache-Control": "no-store"], payload)
    }
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    async let first = session.data(from: audio)
    async let second = URLSession.shared.data(from: audio)
    let deadline = Date().addingTimeInterval(3)
    while (proxy.diagnosticSnapshot["joinedRequests"] == nil || server.requests.isEmpty) && Date() < deadline {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertEqual(proxy.diagnosticSnapshot["joinedRequests"], 1)
    server.handler = { request in
      (200, ["Cache-Control": "no-store"], Data([request.headers["range"] == nil ? 1 : 2]))
    }
    let video = try proxy.proxyURL(for: origin)
    let (other, _) = try await session.data(from: video)
    XCTAssertEqual(other, Data([1]))
    var ranged = URLRequest(url: audio)
    ranged.setValue("bytes=8-", forHTTPHeaderField: "Range")
    let (suffix, _) = try await session.data(for: ranged)
    XCTAssertEqual(suffix, Data([2]))
    gate.signal()
    let (a, b) = try await (first, second)
    XCTAssertEqual(a.0, payload)
    XCTAssertEqual(b.0, payload)
    XCTAssertEqual(server.requests.count, 3)
    XCTAssertEqual(proxy.diagnosticSnapshot["receivedBodyBytes"], Double(payload.count + 2))
    let (fresh, _) = try await session.data(from: audio)
    XCTAssertEqual(fresh, Data([1]))
    XCTAssertEqual(server.requests.count, 4)
  }

  func testVodVideoReopenJoinsBackoffAndSurvivesOriginalCancellation() async throws {
    let origin = URL(string: "https://example.test/video.m4s")!
    let payload = Data(repeating: 0x23, count: 65536)
    let configuration = DashLoaderProtocol.configuration { task in
      if DashLoaderProtocol.captured.count == 1 {
        task.client?.urlProtocol(task, didFailWithError: URLError(.networkConnectionLost))
      } else {
        task.respond(payload, headers: ["Content-Length": String(payload.count)])
      }
    }
    let proxy = try YlHlsMediaProxy(originURL: origin, headers: [:],
      configuration: .init(map: ["baseRetryDelayMs": 500, "maxRetries": 1]), resumeVod: true,
      sessionFactory: { _, delegate, queue in URLSession(configuration: configuration, delegate: delegate, delegateQueue: queue) })
    defer { proxy.cancelAll() }
    let url = try proxy.proxyURL(for: origin)
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    let original = session.dataTask(with: url)
    original.resume()
    let deadline = Date().addingTimeInterval(3)
    while proxy.diagnosticSnapshot["failedCompletions"] != 1 && Date() < deadline {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertEqual(proxy.diagnosticSnapshot["failedCompletions"], 1)
    XCTAssertNotNil(proxy.videoRecoveryTime(for: origin))
    XCTAssertNil(proxy.videoRecoveryTime(for: URL(string: "https://other.test/video.m4s")!))
    XCTAssertNil(proxy.lastVodLossTime)
    async let next = URLSession.shared.data(from: url)
    while proxy.diagnosticSnapshot["joinedRequests"] == nil && Date() < deadline {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertEqual(proxy.diagnosticSnapshot["joinedRequests"], 1)
    original.cancel()
    let (body, _) = try await next
    XCTAssertEqual(body, payload)
    XCTAssertEqual(DashLoaderProtocol.captured.count, 2)
    // Content-Length can satisfy the client before Network delivers
    // the proxy's final send completion. Wait within the original deadline.
    while proxy.diagnosticSnapshot["activeTasks"] != 0 && Date() < deadline {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertEqual(proxy.diagnosticSnapshot["pendingSends"], 0)
    XCTAssertEqual(proxy.diagnosticSnapshot["activeTasks"], 0)
  }

  func testVodAudioInterruptionPacesReopenWithoutDowngradingVideo() async throws {
    let delivered = DispatchSemaphore(value: 0)
    let server = try DashHTTPServer(beforeTruncation: { _ = delivered.wait(timeout: .now() + 5) })
    defer { delivered.signal(); server.close() }
    let audio = server.url("/shared.m4s?track=1")
    let proxy = try YlHlsMediaProxy(originURL: audio, headers: [:],
      configuration: .init(map: ["baseRetryDelayMs": 300]), resumeVod: true)
    defer { proxy.cancelAll() }
    let url = try proxy.proxyURL(for: audio, alternateAudio: true)
    let first = Data(repeating: 0x11, count: 8192)
    server.handler = { _ in (200, ["Content-Length": "16384", "Cache-Control": "no-store"], first) }
    var count = 0
    let start = ProcessInfo.processInfo.systemUptime
    do {
      let (bytes, _) = try await URLSession.shared.bytes(from: url)
      for try await _ in bytes {
        count += 1
        if count == first.count { delivered.signal() }
      }
    } catch {
      XCTAssertEqual((error as NSError).domain, NSURLErrorDomain)
    }
    XCTAssertEqual(count, first.count)
    XCTAssertNil(proxy.lastVodLossTime)
    let replacement = Data(repeating: 0x22, count: 16384)
    server.handler = { _ in (200, ["Cache-Control": "no-store"], replacement) }
    let (body, _) = try await URLSession.shared.data(from: url)
    XCTAssertGreaterThanOrEqual(ProcessInfo.processInfo.systemUptime - start, 0.29)
    XCTAssertEqual(body, replacement)
    XCTAssertEqual(server.requests.map(\.path), ["/shared.m4s?track=1", "/shared.m4s?track=1"])
    XCTAssertTrue(server.requests.allSatisfy { $0.headers["range"] == nil && $0.headers["if-range"] == nil })
  }

  func testVodRecoveryAdvisesOnlyDistinctVideoRenditions() {
    func minimum(_ variants: [String]) -> Double? {
      let body = variants.enumerated().map { i, attrs in
        "#EXT-X-STREAM-INF:\(attrs)\n\(i).m3u8"
      }.joined(separator: "\n")
      return YlHlsResourceLoader.lowestVideoBandwidth(Data(("#EXTM3U\n" + body).utf8))
    }
    let low = "CODECS=\"avc1.42c01e,mp4a.40.2\",RESOLUTION=320x180,BANDWIDTH=380000"
    let high = "BANDWIDTH=980000,AVERAGE-BANDWIDTH=710000,RESOLUTION=1280x720"
    XCTAssertEqual(minimum([high, low]), 380000)
    XCTAssertNil(minimum([high]))
    XCTAssertNil(minimum([high, high]))
    XCTAssertNil(minimum([high, "BANDWIDTH=64000,CODECS=\"mp4a.40.2\""]))
    XCTAssertNil(minimum([high, "AVERAGE-BANDWIDTH=98000,RESOLUTION=160x90"]))
    XCTAssertNil(minimum([high, "BANDWIDTH=0,RESOLUTION=160x90"]))
    XCTAssertNil(minimum([high, "BANDWIDTH=100000,RESOLUTION=0x90"]))
    XCTAssertNil(minimum([high, "BANDWIDTH=1,BANDWIDTH=100000,RESOLUTION=160x90"]))
  }

  func testFastVodLossAdviceExpiresAndRestoresOnNormalRate() {
    func peak(_ rate: Float, _ loss: Double?, _ now: Double) -> Double {
      YlAvPlayerStatePolicy.hlsRecoveryPeak(rate: rate, minimum: 380000, lastLoss: loss, now: now)
    }
    XCTAssertEqual(peak(1.25, nil, 5), 0)
    XCTAssertEqual(peak(1.25, 5, 5), 380000)
    XCTAssertEqual(peak(1, 5, 6), 0)
    XCTAssertEqual(peak(0.5, 5, 6), 0)
    XCTAssertEqual(peak(1.25, 5, 11), 0)
    XCTAssertEqual(peak(1.25, 9, 11), 380000)
    XCTAssertEqual(peak(1.25, 9, 15), 0)

    func grace(audio: Bool, cap: Int = 8000) -> Int64 {
      YlHlsMediaProxy.reopenGrace(configuration: .init(map: ["maxRetryDelayMs": cap]),
        delay: 1000, audio: audio)
    }
    XCTAssertEqual(grace(audio: false), 0)
    XCTAssertEqual(grace(audio: true), 500)
    XCTAssertEqual(grace(audio: true, cap: 1100), 100)
    XCTAssertEqual(grace(audio: true, cap: 1000), 0)
  }

  func testVodTwoInterruptionsRespectTheReadersNextRange() async throws {
    let release = DispatchSemaphore(value: 0)
    let server = try DashHTTPServer(beforeTruncation: { _ = release.wait(timeout: .now() + 5) })
    defer { release.signal(); server.close() }
    let proxy = try YlHlsMediaProxy(originURL: server.url("/master.m3u8"), headers: [:],
      configuration: .init(map: ["baseRetryDelayMs": 10]), resumeVod: true)
    defer { proxy.cancelAll() }
    let prefix = Data(repeating: 0x11, count: 8192)
    let response = Data(repeating: 0x22, count: 16384)
    let fields = ["Content-Type": "video/mp4", "Cache-Control": "no-store",
      "Content-Length": "16384", "Accept-Ranges": "bytes"]
    for index in 0...1 {
      let url = try proxy.proxyURL(for: server.url("/\(index).m4s"))
      server.handler = { _ in (200, fields, prefix) }
      var body = Data()
      do {
        let (bytes, _) = try await URLSession.shared.bytes(from: url)
        for try await byte in bytes {
          body.append(byte)
          if body.count == prefix.count { release.signal() }
        }
      } catch {
        XCTAssertEqual((error as NSError).domain, NSURLErrorDomain)
      }
      XCTAssertEqual(body, prefix)
      XCTAssertEqual(server.requests.count, 2 * index + 1)
      server.handler = { request in
        if request.headers["range"] == "bytes=8192-" {
          return (206, ["Content-Range": "bytes 8192-16383/16384", "Cache-Control": "no-store"],
            Data(response.suffix(8192)))
        }
        return (200, fields, response)
      }
      // Only the reader knows whether it retained its previous prefix.
      var request = URLRequest(url: url)
      if index == 0 { request.setValue("bytes=8192-", forHTTPHeaderField: "Range") }
      let (bytes, reply) = try await URLSession.shared.data(for: request)
      XCTAssertEqual((reply as? HTTPURLResponse)?.statusCode, index == 0 ? 206 : 200)
      XCTAssertEqual(bytes, index == 0 ? Data(response.suffix(8192)) : response)
    }
    XCTAssertEqual(server.requests.map { $0.headers["range"] }, [nil, "bytes=8192-", nil, nil])
    XCTAssertTrue(server.requests.allSatisfy { $0.headers["if-range"] == nil })
  }

  func testVodProxyNeverReusesUnvalidatedPrefixAcrossRenditionRequests() async throws {
    for tag in [nil, "W/\"v1\""] as [String?] {
      let delivered = DispatchSemaphore(value: 0)
      let server = try DashHTTPServer(beforeTruncation: {
        _ = delivered.wait(timeout: .now() + 5)
      })
      defer { delivered.signal(); server.close() }
      let origin = server.url("/video.m4s")
      let first = Data(repeating: 0x11, count: 8192)
      let replacement = Data(repeating: 0x22, count: 16384)
      server.handler = { _ in
        var headers = ["Content-Type": "video/mp4", "Cache-Control": "no-store",
          "Content-Length": "16384", "Accept-Ranges": "bytes"]
        headers["ETag"] = tag
        return (200, headers, first)
      }
      let proxy = try YlHlsMediaProxy(originURL: origin, headers: [:],
        configuration: .init(map: ["baseRetryDelayMs": 10]), resumeVod: true)
      defer { proxy.cancelAll() }
      let url = try proxy.proxyURL(for: origin)
      var received = Data()
      do {
        let (bytes, _) = try await URLSession.shared.bytes(from: url)
        for try await byte in bytes {
          received.append(byte)
          if received.count == first.count { delivered.signal() }
        }
      } catch {
        XCTAssertEqual((error as NSError).domain, NSURLErrorDomain)
      }
      XCTAssertEqual(received, first)
      XCTAssertNotNil(proxy.lastVodLossTime)
      #if os(iOS)
      let loss = try XCTUnwrap(proxy.lastVodLossTime)
      XCTAssertFalse(proxy.canPaceHighVideo(at: loss + 11.999))
      XCTAssertTrue(proxy.canPaceHighVideo(at: loss + 12))
      #endif
      XCTAssertEqual(proxy.lastVideoLoss(for: server.url("/low.m3u8")), proxy.lastVodLossTime)
      XCTAssertNil(proxy.lastVideoLoss(for: URL(string: "https://example.test/low.m3u8")!))
      XCTAssertEqual(server.requests.count, 1)
      server.handler = { _ in (200, ["Content-Type": "video/mp4", "Cache-Control": "no-store"], replacement) }
      let (data, _) = try await URLSession.shared.data(from: url)
      XCTAssertEqual(data, replacement)
      XCTAssertEqual(server.requests.count, 2)
      XCTAssertTrue(server.requests.allSatisfy { $0.headers["range"] == nil && $0.headers["if-range"] == nil })
    }
  }

  func testFastHlsRefillWaitsForLowWatermarkAndPreservesMinimum() {
    func target(_ current: Double, _ ahead: Double) -> Double {
      YlAvPlayerStatePolicy.hlsRefillTarget(high: 18.75, minimum: 10, current: current, ahead: ahead)
    }
    XCTAssertEqual(YlAvPlayerStatePolicy.hlsRefillTarget(high: 18.75, minimum: 10,
      current: 18.75, ahead: 8, recovering: true, limitAlternateAudio: true), 10)
    XCTAssertEqual(YlAvPlayerStatePolicy.hlsRefillTarget(high: 18.75, minimum: 10,
      current: 10, ahead: 8, recovering: false, limitAlternateAudio: true), 10)
    let limited = YlAvPlayerStatePolicy.limitAudioRefill
    XCTAssertFalse(limited(1.25, nil, 10))
    XCTAssertFalse(limited(1.25, 11, 10))
    XCTAssertTrue(limited(1.25, 10, 10))
    XCTAssertTrue(limited(1.5, 10, 16))
    XCTAssertFalse(limited(1.25, 10, 22))
    XCTAssertFalse(limited(1, 10, 11))
    XCTAssertFalse(limited(2, 10, 11))
    XCTAssertEqual(target(18.75, 16), 18.75)
    XCTAssertEqual(target(18.75, 18), 12.5)
    XCTAssertEqual(target(12.5, 16), 12.5)
    XCTAssertEqual(target(12.5, 12.5), 18.75)
    XCTAssertEqual(target(12.5, 0), 18.75)
    XCTAssertEqual(YlAvPlayerStatePolicy.hlsRefillTarget(high: 12, minimum: 10, current: 12, ahead: 12), 10)
    XCTAssertEqual(YlAvPlayerStatePolicy.hlsRefillTarget(high: 10.5, minimum: 10, current: 10.5, ahead: 12), 10.5)
  }

  func testVodProxyRetriesUnansweredRequestsWithinBudget() async throws {
    let origin = URL(string: "https://example.test/audio.m4s")!
    for retries in [0, 1, 2] {
      let configuration = DashLoaderProtocol.configuration { task in
        if DashLoaderProtocol.captured.count <= 2 {
          task.client?.urlProtocol(task, didFailWithError: URLError(.networkConnectionLost))
        } else {
          task.respond(Data([7, 8]), headers: ["Content-Length": "2"])
        }
      }
      let proxy = try YlHlsMediaProxy(originURL: origin, headers: [:],
        configuration: .init(map: ["maxRetries": retries, "baseRetryDelayMs": 10]), resumeVod: true,
        sessionFactory: { _, delegate, queue in URLSession(configuration: configuration, delegate: delegate, delegateQueue: queue) })
      defer { proxy.cancelAll() }
      let (data, response) = try await URLSession.shared.data(from: proxy.proxyURL(for: origin))
      XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, retries == 2 ? 200 : 502)
      if retries == 2 { XCTAssertEqual(data, Data([7, 8])) }
      XCTAssertNil(proxy.lastVodLossTime)
      XCTAssertEqual(DashLoaderProtocol.captured.count, retries + 1)
      XCTAssertTrue(DashLoaderProtocol.captured.allSatisfy {
        $0.url == origin && $0.value(forHTTPHeaderField: "Range") == nil && $0.value(forHTTPHeaderField: "If-Range") == nil
      })
    }
  }

  #if os(iOS)
  func testVodImmutableVideoRequiresExplicitExactOrigin() throws {
    let url = try XCTUnwrap(URL(string: "https://vod.example.test/master.m3u8"))
    let match = YlHlsMediaProxy.trustsImmutableOrigin
    XCTAssertTrue(match(url, ["https://VOD.example.test:443/"]))
    XCTAssertFalse(match(url, []))
    for value in ["http://vod.example.test", "https://example.test", "https://vod.example.test:8443",
                  "https://vod.example.test/media", "https://other@vod.example.test",
                  "https://vod.example.test?scope=1", "https://vod.example.test#name"] {
      XCTAssertFalse(match(url, [value]), value)
    }
    let http = try XCTUnwrap(URL(string: "http://vod.example.test"))
    XCTAssertFalse(match(http, [http.absoluteString]))
  }

  func testVodImmutableFirstVideoAndTwoAudioLossesUseSeparatePrefixes() async throws {
    try await checkTrackPrefixes(audioAllowed: true)
  }

  func testVodImmutableVideoPermissionDoesNotAuthorizeAudio() async throws {
    try await checkTrackPrefixes(audioAllowed: false)
  }

  private func checkTrackPrefixes(audioAllowed: Bool) async throws {
    let gate = DispatchSemaphore(value: 0)
    let server = try DashHTTPServer(beforeTruncation: { _ = gate.wait(timeout: .now() + 4) })
    defer { gate.signal(); server.close() }
    let scope = try YlManagedBufferLedger(maxBytes: 1024 * 1024).makeScope(maxBytes: nil)
    let origin = [server.url("/").absoluteString]
    let proxy = try YlHlsMediaProxy(originURL: server.url("/master.m3u8"), headers: [:],
      configuration: .init(map: ["baseRetryDelayMs": 10]), trafficScope: scope, resumeVod: true,
      immutableVideoOrigins: origin, immutableAudioOrigins: audioAllowed ? origin : [])
    defer { proxy.cancelAll() }
    let video = try proxy.proxyURL(for: server.url("/video.m4s"))
    let audio = try proxy.proxyURL(for: server.url("/audio.m4s"), alternateAudio: true)
    let other = try proxy.proxyURL(for: server.url("/next.m4s"), alternateAudio: true)
    let videoBody = Data(repeating: 0x51, count: 16384)
    let audioBody = Data(repeating: 0x22, count: 16384)
    let fresh = Data(repeating: 0x33, count: 16384)
    let headers = ["Accept-Ranges": "bytes", "Content-Length": "16384", "Cache-Control": "no-store"]
    func interrupt(_ url: URL, body: Data, type: String) async throws {
      server.handler = { _ in
        (200, headers.merging(["Content-Type": type]) { $1 }, body.prefix(8192))
      }
      var received = Data()
      do {
        let (stream, _) = try await URLSession.shared.bytes(from: url)
        for try await byte in stream {
          received.append(byte)
          if received.count == 8192 { gate.signal() }
        }
      } catch {
        XCTAssertEqual((error as NSError).domain, NSURLErrorDomain)
      }
      XCTAssertEqual(received, body.prefix(8192))
    }
    func reopen(_ url: URL, body: Data, allowed: Bool) async throws {
      server.handler = { request in
        if request.headers["range"] == nil { return (200, headers, fresh) }
        return (206, ["Content-Range": "bytes 8192-16383/16384"], Data(body.suffix(8192)))
      }
      let (data, response) = try await URLSession.shared.data(from: url)
      XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
      XCTAssertEqual(data, allowed ? body : fresh)
      XCTAssertEqual(server.requests.last?.headers["range"], allowed ? "bytes=8192-16383" : nil)
    }
    try await interrupt(audio, body: audioBody, type: "audio/mp4")
    XCTAssertNil(proxy.lastVodLossTime)
    try await interrupt(video, body: videoBody, type: "video/mp4")
    XCTAssertEqual(scope.ledger.snapshot.currentBytes, audioAllowed ? 32768 : 16384)
    try await reopen(video, body: videoBody, allowed: true)
    try await reopen(audio, body: audioBody, allowed: audioAllowed)
    // Some origins use video/mp4 even for a separate audio rendition.
    try await interrupt(other, body: audioBody, type: "video/mp4")
    try await reopen(other, body: audioBody, allowed: audioAllowed)
    XCTAssertEqual(server.requests.count, 6)
    XCTAssertEqual(scope.networkBytesReceived, audioAllowed ? 49152 : 65536)
    XCTAssertTrue(server.requests.allSatisfy { $0.headers["if-range"] == nil })
  }

  func testVodImmutableVideoResumesOnlyTheRepeatedLoss() async throws {
    try await checkVideoReopen(suffixStatus: 206)
  }

  func testVodImmutableVideoDropsOldPrefixIfServerIgnoresRange() async throws {
    try await checkVideoReopen(suffixStatus: 200)
  }

  private func checkVideoReopen(suffixStatus: Int) async throws {
    let gate = DispatchSemaphore(value: 0)
    let server = try DashHTTPServer(beforeTruncation: { _ = gate.wait(timeout: .now() + 4) })
    defer { gate.signal(); server.close() }
    let scope = try YlManagedBufferLedger(maxBytes: 1024 * 1024).makeScope(maxBytes: nil)
    let proxy = try YlHlsMediaProxy(originURL: server.url("/master.m3u8"), headers: [:],
      configuration: .init(map: ["baseRetryDelayMs": 100]), trafficScope: scope, resumeVod: true,
      immutableVideoOrigins: [server.url("/").absoluteString])
    defer { proxy.cancelAll() }
    let body = Data((0..<16384).map { UInt8(truncatingIfNeeded: $0 / 257) })
    let fresh = Data(repeating: 0x77, count: 16384)
    let headers = ["Accept-Ranges": "bytes", "Content-Type": "video/mp4", "Cache-Control": "no-store",
                   "Content-Length": "16384"]
    server.handler = { _ in (200, headers, body.prefix(8192)) }
    let second = try proxy.proxyURL(for: server.url("/part-1.m4s"))
    for i in 0...1 {
      let url = try proxy.proxyURL(for: server.url(i == 0 ? "/warmup.ts" : "/part-1.m4s"))
      var received = Data()
      do {
        let (bytes, _) = try await URLSession.shared.bytes(from: url)
        for try await byte in bytes {
          received.append(byte)
          if received.count == 8192 { gate.signal() }
        }
      } catch {
        XCTAssertEqual((error as NSError).domain, NSURLErrorDomain)
      }
      XCTAssertEqual(received, body.prefix(8192))
      XCTAssertEqual(server.requests.count, i + 1)
      XCTAssertEqual(scope.ledger.snapshot.currentBytes, i == 0 ? 0 : 16384)
    }
    // A full reopen should consume the interrupted prefix once, even when
    // the first suffix transfer fails before headers. A concurrent reader
    // joins the same retry. Only the fresh body is usable on a 200.
    server.handler = { [weak server] request in
      guard request.headers["range"] == "bytes=8192-16383" else { return (416, [:], Data()) }
      if let server, server.requests.count <= 5 { return (0, [:], Data()) }
      if suffixStatus == 200 { return (200, headers, fresh) }
      return (206, ["Content-Range": "bytes 8192-16383/16384", "Content-Type": "video/mp4"],
        Data(body.suffix(8192)))
    }
    let peer = URLSession(configuration: .ephemeral)
    defer { peer.invalidateAndCancel() }
    async let a = URLSession.shared.data(from: second)
    async let b = peer.data(from: second)
    let (one, two) = try await (a, b)
    for result in [one, two] {
      XCTAssertEqual((result.1 as? HTTPURLResponse)?.statusCode, 200)
      XCTAssertEqual(result.0, suffixStatus == 200 ? fresh : body)
    }
    XCTAssertEqual(proxy.diagnosticSnapshot["joinedRequests"], 1)
    XCTAssertEqual(scope.networkBytesReceived, suffixStatus == 200 ? 32768 : 24576)
    let ranges = server.requests.map { $0.headers["range"] }
    XCTAssertGreaterThanOrEqual(ranges.count, 6)
    XCTAssertEqual(Array(ranges.prefix(2)), [nil, nil])
    XCTAssertTrue(ranges.dropFirst(2).allSatisfy { $0 == "bytes=8192-16383" })
    XCTAssertTrue(server.requests.allSatisfy { $0.headers["if-range"] == nil })
    server.handler = { _ in (200, headers, fresh) }
    let (newBody, _) = try await peer.data(from: second)
    XCTAssertEqual(newBody, fresh)
    XCTAssertNil(server.requests.last?.headers["range"])
  }
  #endif

  func testVodImmutableVideoRejectsChangedOrAmbiguousResponse() throws {
    func reply(_ status: Int, _ fields: [String: String]) -> HTTPURLResponse {
      HTTPURLResponse(url: URL(string: "https://example.test/part.m4s")!, statusCode: status,
        httpVersion: "HTTP/1.1", headerFields: fields)!
    }
    let fields = ["Content-Length": "16384", "Accept-Ranges": "bytes", "Content-Type": "video/mp4"]
    XCTAssertNil(YlFragmentResume(initial: reply(200, fields)))
    let resume = try XCTUnwrap(YlFragmentResume(initial: reply(200, fields), immutableTrack: .video))
    XCTAssertNil(resume.ifRange)
    let audio = reply(200, fields.merging(["Content-Type": "audio/mp4"]) { $1 })
    XCTAssertNil(YlFragmentResume(initial: audio, immutableTrack: .video))
    XCTAssertNotNil(YlFragmentResume(initial: audio, immutableTrack: .audio))
    let suffix = ["Content-Length": "8192", "Content-Range": "bytes 8192-16383/16384", "Content-Type": "video/mp4"]
    XCTAssertTrue(resume.accepts(reply(206, suffix), offset: 8192))
    XCTAssertFalse(resume.accepts(reply(200, fields), offset: 8192))
    XCTAssertFalse(resume.accepts(reply(206, suffix), offset: 8191))
    for change in [["ETag": "W/\"v2\""], ["Last-Modified": "invalid"], ["Content-Encoding": "gzip"],
                   ["Content-Range": "bytes 8192-16383/16385"]] {
      XCTAssertNil(YlFragmentResume(initial: reply(200, fields.merging(change) { _, v in v }), immutableTrack: .video))
      XCTAssertFalse(resume.accepts(reply(206, suffix.merging(change) { _, v in v }), offset: 8192))
    }
    XCTAssertFalse(resume.accepts(reply(206, ["Content-Range": "bytes 8192-16383/16384"]), offset: 8192))
  }

  func testVodProxyResumesTwiceWithinOneResponse() async throws {
    let delivered = DispatchSemaphore(value: 0)
    let server = try DashHTTPServer(beforeTruncation: {
      _ = delivered.wait(timeout: .now() + 5)
    })
    defer { delivered.signal(); server.close() }
    let origin = server.url("/vod.m4s")
    // Supply enough data for URLSession to finish content sniffing and
    // actually deliver a prefix to the downstream connection before EOF.
    let payload = Data((0..<24576).map { UInt8(truncatingIfNeeded: $0 / 257) })
    server.handler = { request in
      var headers = ["ETag": "\"v1\"", "Accept-Ranges": "bytes", "Content-Type": "video/mp4"]
      let offset: Int
      switch request.headers["range"] {
      case nil: offset = 0
      case "bytes=8192-24575": offset = 8192
      case "bytes=16384-24575": offset = 16384
      default: return (416, [:], Data())
      }
      headers["Content-Length"] = String(payload.count - offset)
      if offset > 0 { headers["Content-Range"] = "bytes \(offset)-24575/24576" }
      return (offset == 0 ? 200 : 206, headers, payload.subdata(in: offset..<(offset + 8192)))
    }
    let proxy = try YlHlsMediaProxy(originURL: origin, headers: [:],
      configuration: .init(map: ["baseRetryDelayMs": 10]), resumeVod: true)
    defer { proxy.cancelAll() }
    let (bytes, response) = try await URLSession.shared.bytes(from: proxy.proxyURL(for: origin))
    XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
    var data = Data()
    for try await byte in bytes {
      data.append(byte)
      // Disconnect only after URLSession has forwarded this entire prefix.
      if data.count == 8192 || data.count == 16384 { delivered.signal() }
    }
    XCTAssertEqual(data, payload)
    XCTAssertNil(proxy.lastVodLossTime)
    XCTAssertEqual(server.requests.map { $0.headers["range"] }, [nil, "bytes=8192-24575", "bytes=16384-24575"])
    XCTAssertEqual(server.requests.map { $0.headers["if-range"] }, [nil, "\"v1\"", "\"v1\""])
  }

  func testVodDateResumeRejectsAmbiguousOrChangedRepresentation() throws {
    let modified = "Mon, 15 Jun 2026 12:00:00 GMT"
    let fields = ["Accept-Ranges": "bytes", "Content-Length": "6",
      "Date": "Mon, 15 Jun 2026 12:01:00 GMT", "Last-Modified": modified]
    func response(_ status: Int, _ headers: [String: String]) -> HTTPURLResponse {
      HTTPURLResponse(url: URL(string: "https://example.test/vod.m4s")!, statusCode: status,
        httpVersion: "HTTP/1.1", headerFields: headers)!
    }
    let valid = try XCTUnwrap(YlFragmentResume(initial: response(200, fields)))
    XCTAssertEqual(valid.ifRange, modified)
    let partial = fields.merging(["Content-Range": "bytes 0-5/6"]) { $1 }
    XCTAssertNotNil(YlFragmentResume(initial: response(206, partial)))
    let tagged = fields.merging(["ETag": "\"v2\""]) { $1 }
    XCTAssertEqual(YlFragmentResume(initial: response(200, tagged))?.ifRange, "\"v2\"")
    let suffix = fields.merging(["Content-Range": "bytes 2-5/6", "Content-Length": "4"]) { $1 }
    XCTAssertTrue(valid.accepts(response(206, suffix), offset: 2))
    XCTAssertFalse(valid.accepts(response(200, fields), offset: 2))
    XCTAssertFalse(valid.accepts(response(206, suffix), offset: 1))
    for key in ["Last-Modified", "Date", "Accept-Ranges", "Content-Length"] {
      XCTAssertNil(YlFragmentResume(initial: response(200, fields.filter { $0.key != key })))
    }
    for overrides in [["ETag": "W/\"v1\""], ["ETag": "invalid"], ["Content-Encoding": "gzip"],
                      ["Date": "Mon, 15 Jun 2026 12:00:59 GMT"], ["Date": "Mon, 15 Jun 2026 11:59:59 GMT"],
                      ["Last-Modified": "Tue, 15 Jun 2026 12:00:00 GMT"], ["Last-Modified": "not a date"]] {
      XCTAssertNil(YlFragmentResume(initial: response(200, fields.merging(overrides) { $1 })))
      XCTAssertFalse(valid.accepts(response(206, suffix.merging(overrides) { $1 }), offset: 2))
    }
    for overrides in [["Last-Modified": "Mon, 15 Jun 2026 11:59:58 GMT"], ["ETag": "\"v2\""],
                      ["Content-Range": "bytes 2-5/7"], ["Content-Length": "3"]] {
      XCTAssertFalse(valid.accepts(response(206, suffix.merging(overrides) { $1 }), offset: 2))
    }
  }

  func testVodProxyResumesWithoutETagUsingLastModified() async throws {
    let gate = DispatchSemaphore(value: 0)
    let server = try DashHTTPServer(beforeTruncation: { _ = gate.wait(timeout: .now() + 5) })
    defer { gate.signal(); server.close() }
    let origin = server.url("/video.m4s")
    let modified = "Mon, 15 Jun 2026 12:00:00 GMT"
    let payload = Data((0..<16384).map { UInt8(truncatingIfNeeded: $0 / 173) })
    server.handler = { request in
      let fields = ["Date": "Mon, 15 Jun 2026 12:10:00 GMT", "Last-Modified": modified,
        "Content-Type": "video/mp4", "Accept-Ranges": "bytes", "Cache-Control": "no-store"]
      if request.headers["range"] == nil {
        return (200, fields.merging(["Content-Length": "16384"]) { $1 }, payload.prefix(8192))
      }
      guard request.headers["if-range"] == modified,
            request.headers["range"] == "bytes=8192-16383" else { return (416, [:], Data()) }
      return (206, fields.merging(["Content-Range": "bytes 8192-16383/16384"]) { $1 }, payload.suffix(8192))
    }
    let proxy = try YlHlsMediaProxy(originURL: origin, headers: [:],
      configuration: .init(map: ["baseRetryDelayMs": 10]), resumeVod: true)
    defer { proxy.cancelAll() }
    let (bytes, response) = try await URLSession.shared.bytes(from: proxy.proxyURL(for: origin))
    XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
    var actual = Data()
    for try await byte in bytes {
      actual.append(byte)
      if actual.count == 8192 { gate.signal() }
    }
    XCTAssertEqual(actual, payload)
    XCTAssertNil(proxy.lastVodLossTime)
    XCTAssertEqual(server.requests.map { $0.headers["range"] }, [nil, "bytes=8192-16383"])
  }

  func testVodResumeRequiresExactIdentityAndSuffix() throws {
    func response(_ status: Int, _ fields: [String: String]) -> HTTPURLResponse {
      HTTPURLResponse(url: URL(string: "https://example.test/vod.m4s")!,
        statusCode: status, httpVersion: "HTTP/1.1", headerFields: fields)!
    }
    let initial = ["Accept-Ranges": "bytes", "ETag": "\"v1\"", "Content-Length": "6"]
    let resume = try XCTUnwrap(YlFragmentResume(initial: response(200, initial)))
    for field in initial.keys {
      var incomplete = initial
      incomplete.removeValue(forKey: field)
      XCTAssertNil(YlFragmentResume(initial: response(200, incomplete)))
    }
    for override in [["ETag": "W/\"v1\""], ["Content-Encoding": "gzip"], ["Content-Length": "0"]] {
      XCTAssertNil(YlFragmentResume(initial: response(200, initial.merging(override) { $1 })))
    }
    let suffix = ["ETag": "\"v1\"", "Content-Range": "bytes 2-5/6", "Content-Length": "4"]
    XCTAssertTrue(resume.accepts(response(206, suffix), offset: 2))
    XCTAssertFalse(resume.accepts(response(200, suffix), offset: 2))
    XCTAssertFalse(resume.accepts(response(206, suffix), offset: 3))
    for override in [["ETag": "\"v2\""], ["Content-Range": "bytes 2-5/7"],
                     ["Content-Encoding": "gzip"], ["Content-Length": "5"]] {
      XCTAssertFalse(resume.accepts(response(206, suffix.merging(override) { $1 }), offset: 2))
    }
  }

  @MainActor func testAdaptiveVodSpeedsDoNotInflatePrerollOrOverrideExplicitModes() throws {
    let player = AVPlayer()
    let backend = YlAvPlayerBackend(playerId: 996,
      services: .init(platform: .current, textureOutput: AppleTestTexture(),
        makeDisplayDriver: { _ in AppleTestDisplay() }),
      configuration: .init(map: ["audioPolicy": "appManaged"]), player: player,
      makePlayerItem: { _ in AVPlayerItem(asset: AVMutableComposition()) }, emit: { _ in })
    defer { backend.dispose() }
    var vod = YlAppleSourceDescriptor(uri: "https://example.test/vod.m3u8", kind: .network,
      formatHint: .hls, intent: .onDemand, loadOptions: .init())
    try backend.open(vod)
    let item = try XCTUnwrap(player.currentItem)
    let base = item.preferredForwardBufferDuration
    XCTAssertEqual(base, 2)
    try backend.setPlaybackSpeed(1.25)
    XCTAssertEqual(item.preferredForwardBufferDuration, 2)
    try backend.setPlaybackSpeed(4)
    XCTAssertEqual(item.preferredForwardBufferDuration, 2)
    try backend.setPlaybackSpeed(0.5)
    XCTAssertEqual(item.preferredForwardBufferDuration, base)
    XCTAssertTrue(player.currentItem === item)
    XCTAssertEqual(player.rate, 0)
    XCTAssertFalse(backend.playbackIntent)
    try backend.setPlaybackSpeed(1.25)
    try backend.open(vod)
    XCTAssertEqual(player.currentItem?.preferredForwardBufferDuration, 2)

    try backend.setPlaybackSpeed(1)
    XCTAssertEqual(player.currentItem?.preferredForwardBufferDuration, base)
    try backend.setPlaybackSpeed(2)
    XCTAssertEqual(player.currentItem?.preferredForwardBufferDuration, 2)

    for (mode, expected) in [(YlBufferGoal.lowLatency, 2.0), (.smoothPlayback, 30.0)] {
      vod.loadOptions = .init(bufferStrategy: mode)
      try backend.open(vod)
      try backend.setPlaybackSpeed(2)
      XCTAssertEqual(player.currentItem?.preferredForwardBufferDuration, expected)
    }
    vod.loadOptions = .init()
    vod.intent = .live
    try backend.open(vod)
    XCTAssertEqual(player.currentItem?.preferredForwardBufferDuration, 30)
    try backend.open(.init(uri: "file:///tmp/movie.mp4", kind: .file, formatHint: .mp4))
    XCTAssertEqual(player.currentItem?.preferredForwardBufferDuration, 10)
  }

  @MainActor func testDashVodDefersSpeedReserveDuringPreroll() throws {
    let data = changingCatalogMPD
    let prepared = try prepare(DashLoaderProtocol.configuration { $0.respond(data) })
    let player = DashCatalogClockPlayer()
    let backend = YlAvPlayerBackend(playerId: 997,
      services: .init(platform: .current, textureOutput: AppleTestTexture(),
        makeDisplayDriver: { _ in AppleTestDisplay() }),
      configuration: .init(map: ["audioPolicy": "appManaged"]), player: player, emit: { _ in })
    defer { backend.dispose() }
    try backend.setPlaybackSpeed(1.25)
    try backend.stagePreparedHls(source: .init(uri: origin.absoluteString, kind: .network,
      formatHint: .dash, loadOptions: .init()), prepared: prepared, resume: false)
    try backend.activate()
    let item = try XCTUnwrap(player.currentItem)
    XCTAssertEqual(item.preferredForwardBufferDuration, 2)
    try backend.setPlaybackSpeed(1)
    XCTAssertEqual(item.preferredForwardBufferDuration, 2)
    XCTAssertTrue(player.currentItem === item)
  }

  @MainActor func testDelayedItemReadinessPreservesAcknowledgedPause() async throws {
    let frameworks = try XCTUnwrap(Bundle.main.privateFrameworksURL)
    let app = try XCTUnwrap(Bundle(url: frameworks.appendingPathComponent("App.framework")))
    let media = try XCTUnwrap(app.resourceURL).appendingPathComponent(
      "flutter_assets/assets/test_media/format_matrix/mp4-avc-aac.mp4")
    let player = AVPlayer(), output = AppleTestTexture()
    var tick: (() -> Void)?, states = [YlNativeState]()
    let backend = YlAvPlayerBackend(playerId: 995,
      services: .init(platform: .current, textureOutput: output,
        makeDisplayDriver: { tick = $0; return AppleTestDisplay() }),
      configuration: .init(map: ["audioPolicy": "appManaged"]), player: player,
      emit: { if case .state(let state) = $0.event { states.append(state) } })
    defer { backend.dispose() }
    try backend.open(.init(uri: media.absoluteString, kind: .file, formatHint: .mp4))
    try await AppleHostCharacterizations.waitFor { states.last?.status == "ready" }
    XCTAssertFalse(backend.playbackIntent, "Initial readiness does not request playback")
    try backend.play()
    try await AppleHostCharacterizations.waitFor({ tick?(); return !output.frames.isEmpty }, timeout: 5)
    try backend.pause()
    try await AppleHostCharacterizations.waitFor { states.last?.status == "paused" }
    let item = try XCTUnwrap(player.currentItem)
    XCTAssertEqual(item.status, .readyToPlay)
    let paused = CMTimeGetSeconds(player.currentTime())
    // Deliver an unchanged ready status after the pause, as a queued KVO callback can.
    item.willChangeValue(forKey: "status")
    item.didChangeValue(forKey: "status")
    await withCheckedContinuation { continuation in
      DispatchQueue.main.async { continuation.resume() }
    }
    XCTAssertEqual(states.last?.status, "paused")
    XCTAssertFalse(backend.playbackIntent)
    XCTAssertEqual(player.rate, 0)
    XCTAssertEqual(CMTimeGetSeconds(player.currentTime()), paused, accuracy: 0.05)
    try backend.play()
    try await AppleHostCharacterizations.waitFor({ tick?(); return CMTimeGetSeconds(player.currentTime()) > paused + 0.1 }, timeout: 5)
    XCTAssertTrue(backend.playbackIntent)
  }

  #if os(iOS)
  @MainActor func testAudioRouteLossPausesIntentWithoutNetworkTimeoutAndRequiresExplicitResume() async throws {
    let frameworks = try XCTUnwrap(Bundle.main.privateFrameworksURL)
    let app = try XCTUnwrap(Bundle(url: frameworks.appendingPathComponent("App.framework")))
    let media = try XCTUnwrap(app.resourceURL).appendingPathComponent(
      "flutter_assets/assets/test_media/format_matrix/mp4-avc-aac.mp4")
    let center = NotificationCenter(), player = AVPlayer(), output = AppleTestTexture()
    var tick: (() -> Void)?, states = [YlNativeState](), failures = [String]()
    let backend = YlAvPlayerBackend(playerId: 994,
      services: .init(platform: .current, textureOutput: output,
        makeDisplayDriver: { tick = $0; return AppleTestDisplay() }),
      configuration: .init(map: ["audioPolicy": "appManaged"]), player: player,
      notificationCenter: center,
      emit: {
        if case .state(let state) = $0.event { states.append(state) }
        if case .failure(let error) = $0.event { failures.append(error.code) }
      })
    defer { backend.dispose() }
    try backend.open(.init(uri: media.absoluteString, kind: .file, formatHint: .mp4))
    try backend.play()
    try await AppleHostCharacterizations.waitFor({ tick?(); return !output.frames.isEmpty }, timeout: 5)
    func route(_ reason: AVAudioSession.RouteChangeReason) {
      center.post(name: AVAudioSession.routeChangeNotification, object: nil,
        userInfo: [AVAudioSessionRouteChangeReasonKey: reason.rawValue])
    }
    route(.newDeviceAvailable); route(.override)
    XCTAssertTrue(backend.playbackIntent, "A new route or override is not a disconnect pause")
    player.pause() // Reproduce AVPlayer's system pause; the private center isolates the notification.
    route(.oldDeviceUnavailable)
    XCTAssertFalse(backend.playbackIntent)
    XCTAssertEqual(states.last?.status, "paused")
    let paused = CMTimeGetSeconds(player.currentTime())
    try await Task.sleep(nanoseconds: 16_000_000_000) // Cross the unchanged default 15-second watchdog.
    tick?()
    XCTAssertTrue(failures.isEmpty)
    XCTAssertFalse(backend.playbackIntent)
    XCTAssertEqual(states.last?.status, "paused")
    XCTAssertEqual(CMTimeGetSeconds(player.currentTime()), paused, accuracy: 0.05)
    route(.newDeviceAvailable)
    XCTAssertFalse(backend.playbackIntent, "Reconnecting a route must not resume playback")
    try backend.play()
    try await AppleHostCharacterizations.waitFor({ tick?(); return CMTimeGetSeconds(player.currentTime()) > paused + 0.1 }, timeout: 5)
    XCTAssertTrue(backend.playbackIntent)
    var reboundStates = [YlNativeState]()
    backend.bindCallbacks { if case .state(let state) = $0.event { reboundStates.append(state) } }
    route(.oldDeviceUnavailable)
    XCTAssertFalse(backend.playbackIntent)
    XCTAssertEqual(reboundStates.last?.status, "paused")
    backend.deactivate()
    let count = reboundStates.count
    route(.oldDeviceUnavailable)
    XCTAssertEqual(reboundStates.count, count, "Inactive output must ignore shared route changes")
    backend.dispose()
    route(.oldDeviceUnavailable)
    XCTAssertEqual(reboundStates.count, count)
  }
  #endif

  @MainActor func testPrerollCandidateCreatesFreshItemAndCancelsAfterRealReadiness() async throws {
    let frameworks = try XCTUnwrap(Bundle.main.privateFrameworksURL)
    let app = try XCTUnwrap(Bundle(url: frameworks.appendingPathComponent("App.framework")))
    let media = try XCTUnwrap(app.resourceURL).appendingPathComponent(
      "flutter_assets/assets/test_media/format_matrix/mp4-avc-aac.mp4")
    var cleanups = 0
    let result = await AbrDiagnosticPreroll.prepare(AVURLAsset(url: media),
      position: CMTime(value: 1, timescale: 1), deadlineUptime: ProcessInfo.processInfo.systemUptime + 2,
      allowed: { true }, cancelPending: { cleanups += 1 })
    XCTAssertEqual(result.outcome, "ready"); XCTAssertEqual(result.stage, "ready")
    XCTAssertTrue(result.detached); XCTAssertFalse(result.reusesPrerolledItem); XCTAssertEqual(cleanups, 0)
    let item = try XCTUnwrap(result.item)
    let receiving = AVPlayer()
    defer { receiving.pause(); receiving.replaceCurrentItem(with: nil) }
    receiving.isMuted = true; receiving.replaceCurrentItem(with: item)
    let landed = await receiving.seek(to: CMTime(value: 1, timescale: 1), toleranceBefore: .zero, toleranceAfter: .zero)
    XCTAssertTrue(landed)
    receiving.play()
    try await AppleHostCharacterizations.waitFor({ CMTimeGetSeconds(receiving.currentTime()) >= 1.1 }, timeout: 5)
    var allowed = true, readyCalls = 0
    let cancelled = await AbrDiagnosticPreroll.prepare(AVURLAsset(url: media), position: .zero,
      deadlineUptime: ProcessInfo.processInfo.systemUptime + 2, allowed: { allowed },
      onReady: { readyCalls += 1; allowed = false }, cancelPending: { cleanups += 1 })
    XCTAssertEqual(readyCalls, 1); XCTAssertEqual(cancelled.outcome, "cancelled")
    XCTAssertTrue(cancelled.detached); XCTAssertNil(cancelled.item); XCTAssertEqual(cleanups, 1)
  }

  @MainActor func testPrerollRevalidatesIntentAndDeadlineAfterAsyncReadyCommand() async throws {
    let frameworks = try XCTUnwrap(Bundle.main.privateFrameworksURL)
    let app = try XCTUnwrap(Bundle(url: frameworks.appendingPathComponent("App.framework")))
    let media = try XCTUnwrap(app.resourceURL).appendingPathComponent(
      "flutter_assets/assets/test_media/format_matrix/mp4-avc-aac.mp4")
    for expire in [false, true] {
      var allowed = true, invoked = false, cleanups = 0
      var commandFinished = false, cleanedWhileCommandPending = false
      let release = Task { @MainActor in
        if expire {
          try? await Task.sleep(nanoseconds: 2_200_000_000)
          cleanedWhileCommandPending = cleanups == 1 && !commandFinished
          commandFinished = true
        }
      }
      defer { release.cancel() }
      let result = await AbrDiagnosticPreroll.prepare(AVURLAsset(url: media), position: .zero,
        deadlineUptime: ProcessInfo.processInfo.systemUptime + 2, allowed: { allowed },
        onReady: {
          invoked = true
          if expire {
            while !commandFinished { try? await Task.sleep(nanoseconds: 10_000_000) }
          } else { await Task.yield(); allowed = false; commandFinished = true }
        }, cancelPending: { cleanups += 1 })
      await release.value
      await result.readyCommand?.value
      if expire { XCTAssertTrue(cleanedWhileCommandPending, "Deadline must detach and cancel while the public command is still pending") }
      XCTAssertTrue(invoked, "Must exercise the callback after actual readiness")
      XCTAssertEqual(result.outcome, expire ? "timedOut" : "cancelled")
      XCTAssertEqual(result.stage, "waitingReady")
      XCTAssertTrue(result.detached); XCTAssertNil(result.item); XCTAssertEqual(cleanups, 1)
    }
  }

  func testProductionRecoveryControllerCommitsWithinPreparationDeadline() async throws {
    var now = 0.0
    let controller = YlDashAutoRecoveryController(clock: { now }, schedule: { _, _ in })
    let committed = expectation(description: "current candidate committed")
    let source = YlAppleSourceDescriptor(uri: "https://owned.example/movie.mpd", kind: .network, formatHint: .dash)
    for t in [0.0, 1, 9, 17, 17.5] {
      now = t
      controller.tick(productionSample(t, high: t == 0), prepare: { _ in .avPlayer(source: source) },
        currentSample: { self.productionSample(now) }, commit: { _ in committed.fulfill(); return [:] })
    }
    await fulfillment(of: [committed], timeout: 3)
    XCTAssertEqual(controller.events.count, 1)
    XCTAssertEqual(controller.events.first?["outcome"] as? String, "installed")
    XCTAssertEqual(controller.policy.attempts, 1)
  }

  func testProductionRecoveryControllerCancelsHeldCandidateAndPreservesBudget() async throws {
    for action in ["cancel", "deadline", "credential"] {
      var now = 0.0, credential: UInt64 = 0
      var deadline: (() -> Void)?
      let controller = YlDashAutoRecoveryController(clock: { now }, schedule: { _, callback in deadline = callback })
      let finalized = expectation(description: "candidate finalized " + action)
      controller.onEvent = { _ in finalized.fulfill() }
      let started = expectation(description: "held preparation " + action)
      let released = expectation(description: "cancelled preparation " + action)
      let barrier = DispatchSemaphore(value: 0)
      var installs = 0
      let source = YlAppleSourceDescriptor(uri: "https://owned.example/movie.mpd", kind: .network, formatHint: .dash)
      for t in [0.0, 1, 9, 17, 17.5] {
        now = t
        controller.tick(productionSample(t, high: t == 0), prepare: { token in
          token.onCancel { barrier.signal() }; started.fulfill()
          _ = barrier.wait(timeout: .now() + 3); released.fulfill()
          return .avPlayer(source: source)
        }, currentSample: { self.productionSample(now, credential: credential) }, commit: { _ in installs += 1; return [:] })
      }
      await fulfillment(of: [started], timeout: 2)
      if action == "cancel" { controller.invalidate() }
      else if action == "deadline" { now = 19.501; deadline?() }
      else { credential = 1; barrier.signal() }
      await fulfillment(of: [released], timeout: 2)
      await fulfillment(of: [finalized], timeout: 2)
      XCTAssertEqual(controller.events.count, 1)
      XCTAssertEqual(installs, 0, action)
      XCTAssertEqual(controller.policy.attempts, 1, action)
      XCTAssertNotEqual(controller.events.first?["outcome"] as? String, "installed", action)
      controller.resetForSource()
      XCTAssertEqual(controller.policy.attempts, 0)
    }
  }

  @MainActor func testProductionLoadCommitsRecoveryBudgetBeforeReturningAndFailureKeepsIt() async throws {
    let server = try DashHTTPServer(), data = mpd
    defer { server.close() }
    server.handler = { request in
      (200, [:], request.path == "/bad.mpd" ? Data("<MPD type=\"dynamic\"/>".utf8) : data)
    }
    let controller = YlDashAutoRecoveryController()
    let host = YlApplePlayerHost(playerId: 992, suffix: "production-budget",
      options: .init(decoderPolicy: .systemDefault, audioPolicy: .appManaged, positionUpdateIntervalMs: 100),
      services: .init(platform: .current, textureOutput: AppleTestTexture(), makeDisplayDriver: { AppleClockDisplay(onTick: $0) }),
      callbacks: AppleRecordingCallbacks(), automaticDashRecoveryEnabled: false, dashRecoveryController: controller)
    defer { host.close() }
    try host.attach()
    let first = try await host.load(request: AppleHostFixture.request("reused", url: server.url("/movie.mpd").absoluteString, format: .dash))
    for t in [0.0, 1, 9, 17] {
      controller.tick(productionSample(t, high: t == 0), prepare: { _ in XCTFail("No ticket before backoff"); throw YlOpenCancellationToken.cancellationError() },
        currentSample: { nil }, commit: { _ in XCTFail("No installation"); return [:] })
    }
    XCTAssertEqual(host.dashRecoveryAttempts, 1)
    do {
      _ = try await host.load(request: AppleHostFixture.request("failed", url: server.url("/bad.mpd").absoluteString, format: .dash))
      XCTFail("Malformed candidate must not commit")
    } catch {}
    XCTAssertEqual(host.dashRecoveryAttempts, 1, "Failed Load keeps the surviving source budget")
    let second = try await host.load(request: AppleHostFixture.request("reused", url: server.url("/movie.mpd").absoluteString, format: .dash))
    XCTAssertNotEqual(first.sessionId, second.sessionId)
    XCTAssertEqual(host.dashRecoveryAttempts, 0, "New committed session cannot expose the old budget before the next timer tick")
    XCTAssertTrue(host.dashRecoveryEvents.isEmpty)
  }

  func testProductionRecoveryBudgetUsesCommittedSessionNotReusedRequestLabel() {
    let controller = YlDashAutoRecoveryController()
    let first = YlAppleSessionIdentity(sessionId: "first", loadRequestId: "reused")
    controller.useSource(first)
    for t in [0.0, 1, 9, 17] {
      controller.tick(productionSample(t, high: t == 0), prepare: { _ in XCTFail("No ticket before backoff"); throw YlOpenCancellationToken.cancellationError() },
        currentSample: { nil }, commit: { _ in XCTFail("No installation"); return [:] })
    }
    XCTAssertEqual(controller.policy.attempts, 1)
    controller.invalidate(); controller.useSource(first)
    XCTAssertEqual(controller.policy.attempts, 1)
    controller.useSource(.init(sessionId: "second", loadRequestId: "reused"))
    XCTAssertEqual(controller.policy.attempts, 0, "A new committed Load owns a fresh budget even if its public label is reused")
  }

  func testProductionRecoveryRejectsCounterRegressionInWindowBackoffAndCommit() throws {
    for counter in ["bytes", "transfer", "requests"] {
      func regressed(_ time: Double, to value: Double) -> YlDashAutoRecoveryPolicy.Sample {
        productionSample(time, requests: counter == "requests" ? Int(value) : nil,
          bytes: counter == "bytes" ? Int64(value * 250_000) : nil, transfer: counter == "transfer" ? value : nil)
      }
      var pending = YlDashAutoRecoveryPolicy()
      for t in [0.0, 1, 9, 17] { _ = pending.observe(productionSample(t, high: t == 0)) }
      XCTAssertNil(pending.observe(regressed(17.5, to: 0)), counter)
      XCTAssertEqual(pending.attempts, 1)
      XCTAssertEqual(pending.decision["reason"] as? String, "countersReset")
      var inflight = YlDashAutoRecoveryPolicy()
      for t in [0.0, 1, 9, 17] { _ = inflight.observe(productionSample(t, high: t == 0)) }
      let ticket = try XCTUnwrap(inflight.observe(productionSample(17.5)))
      XCTAssertFalse(inflight.authorizes(ticket, regressed(18, to: 0)), counter)
      var window = YlDashAutoRecoveryPolicy()
      for t in [0.0, 1, 5] { _ = window.observe(productionSample(t, high: t == 0)) }
      _ = window.observe(regressed(6, to: 4)) // Above the window anchor, below the immediately preceding sample.
      XCTAssertEqual(window.decision["reason"] as? String, "countersReset")
      _ = window.observe(productionSample(9))
      XCTAssertEqual(window.decision["qualifiedWindows"] as? Int, 0)
    }
  }

  private func productionSample(_ time: Double, high: Bool = false, bandwidth: Double = 1_500_000,
    allowed: Bool = true, generation: UInt64 = 0, intent: UInt64 = 0, credential: UInt64 = 0,
    buffer: Double = 10, remaining: Double = 90, requests: Int? = nil,
    bytes: Int64? = nil, transfer: Double? = nil) -> YlDashAutoRecoveryPolicy.Sample {
    let low = YlDashAutoRecoveryPolicy.Variant(id: "low", width: 426, height: 240, bandwidth: 400_000)
    let upper = YlDashAutoRecoveryPolicy.Variant(id: "upper", width: 960, height: 540, bandwidth: bandwidth)
    return .init(time: time, generation: generation, allowed: allowed, catalog: [low, upper], current: high ? upper : low,
      position: time, remaining: remaining, bufferAhead: buffer, bytes: bytes ?? Int64(time * 250_000), transfer: transfer ?? time,
      requests: requests ?? Int(time), overdue: 1, intentRevision: intent, credentialRevision: credential)
  }

  func testProductionRecoveryKeepsBufferedItemWhenLastTransferPredatesPreparation() throws {
    var policy = YlDashAutoRecoveryPolicy()
    for time in [0.0, 1, 9] { _ = policy.observe(productionSample(time, high: time == 0)) }
    func stalled(_ time: Double) -> YlDashAutoRecoveryPolicy.Sample {
      productionSample(time, requests: 14, bytes: 3_500_000, transfer: 14)
    }
    _ = policy.observe(stalled(10))
    _ = policy.observe(stalled(17))
    let ticket = try XCTUnwrap(policy.observe(stalled(17.5)))
    XCTAssertFalse(policy.authorizes(ticket, stalled(17.6)))
    XCTAssertTrue(policy.authorizes(ticket, productionSample(17.6)))
  }

  func testProductionRecoveryUsesDynamicBandwidthAndTwoWindows() throws {
    var p = YlDashAutoRecoveryPolicy()
    XCTAssertNil(p.observe(productionSample(0, high: true)))
    XCTAssertNil(p.observe(productionSample(1)))
    XCTAssertNil(p.observe(productionSample(9)))
    XCTAssertEqual(p.attempts, 0)
    XCTAssertNil(p.observe(productionSample(17)))
    XCTAssertEqual(p.attempts, 1)
    XCTAssertNil(p.observe(productionSample(17.49)))
    let ticket = try XCTUnwrap(p.observe(productionSample(17.5)))
    XCTAssertEqual(ticket.due, 17.5)
    XCTAssertTrue(p.authorizes(ticket, productionSample(18)))
    // 2 Mbps cannot qualify a 2 Mbps target with the unchanged 1.25 headroom.
    var insufficient = YlDashAutoRecoveryPolicy()
    for t in [0.0, 1, 9, 17, 25, 33] {
      XCTAssertNil(insufficient.observe(productionSample(t, high: t == 0, bandwidth: 2_000_000)))
    }
    XCTAssertEqual(insufficient.attempts, 0)
  }

  func testProductionRecoveryCancellationKeepsBackoffAndSourceBudget() throws {
    var p = YlDashAutoRecoveryPolicy()
    for t in [0.0, 1, 9, 17] { _ = p.observe(productionSample(t, high: t == 0)) }
    let first = try XCTUnwrap(p.observe(productionSample(17.5)))
    p.invalidateIntent()
    XCTAssertFalse(p.authorizes(first, productionSample(18)))
    for t in [18.0, 26, 34] { XCTAssertNil(p.observe(productionSample(t, intent: 1))) }
    XCTAssertEqual(p.attempts, 1)
    XCTAssertEqual(p.decision["reason"] as? String, "cooldown")
    for t in [42.0, 46.99, 47] { XCTAssertNil(p.observe(productionSample(t, intent: 1))) }
    XCTAssertEqual(p.attempts, 2)
    XCTAssertNil(p.observe(productionSample(47.99, intent: 1)))
    let second = try XCTUnwrap(p.observe(productionSample(48, intent: 1)))
    XCTAssertEqual(second.due, 48)
    p.finish(second)
    for t in [49.0, 57, 65, 73] { XCTAssertNil(p.observe(productionSample(t, intent: 1))) }
    XCTAssertEqual(p.attempts, 2)
    p = YlDashAutoRecoveryPolicy()
    XCTAssertEqual(p.attempts, 0)
  }

  func testProductionRecoveryRenewsOnceAfterPublishedHighAndStopsAtFour() throws {
    var p = YlDashAutoRecoveryPolicy()
    func high(_ time: Double, start: Double) -> YlDashAutoRecoveryPolicy.Sample {
      var s = productionSample(time, high: true)
      s.highFrameCount = 60; s.highFrameSeconds = 2; s.highFrameStart = start
      return s
    }
    for t in [0.0, 1, 9, 17] { _ = p.observe(productionSample(t, high: t == 0)) }
    p.finish(try XCTUnwrap(p.observe(productionSample(17.5))), installedAt: 17.6)
    _ = p.observe(high(20, start: 18))
    XCTAssertEqual(p.roundLimit, 2)
    for t in [21.0, 29, 37, 45, 47] { _ = p.observe(productionSample(t)) }
    p.finish(try XCTUnwrap(p.observe(productionSample(48))), installedAt: 48.1)
    XCTAssertEqual(p.attempts, 2)
    _ = p.observe(high(51, start: 49))
    XCTAssertEqual(p.roundLimit, 4)
    XCTAssertEqual(p.attempts, 2, "Renewal never refunds source reservations")
    for t in [52.0, 60, 68, 76, 77] { _ = p.observe(productionSample(t)) }
    let third = try XCTUnwrap(p.observe(productionSample(78)))
    XCTAssertEqual(third.attempt, 3)
    p.finish(third, installedAt: 78.1)
    _ = p.observe(high(81, start: 79))
    for t in [82.0, 90, 98, 106, 107] { _ = p.observe(productionSample(t)) }
    p.finish(try XCTUnwrap(p.observe(productionSample(108))), installedAt: 108.1)
    _ = p.observe(high(111, start: 109))
    p.invalidateIntent()
    for t in [112.0, 120, 128, 136] { XCTAssertNil(p.observe(productionSample(t, intent: 1))) }
    XCTAssertEqual(p.attempts, 4)
    XCTAssertEqual(p.decision["reason"] as? String, "budgetExhausted")
  }

  func testProductionRecoveryRejectsShortOldOrUninstalledHighProof() throws {
    var p = YlDashAutoRecoveryPolicy()
    for t in [0.0, 1, 9, 17] { _ = p.observe(productionSample(t, high: t == 0)) }
    p.finish(try XCTUnwrap(p.observe(productionSample(17.5))))
    for t in [18.0, 26, 34, 42, 47] { _ = p.observe(productionSample(t)) }
    let second = try XCTUnwrap(p.observe(productionSample(48)))
    let pending = p
    for invalid in ["no-install", "short", "few", "old", "missing"] {
      var policy = pending
      policy.finish(second, installedAt: invalid == "no-install" ? nil : 48.1)
      var s = productionSample(51, high: true)
      s.highFrameCount = invalid == "few" ? 47 : 60
      s.highFrameSeconds = invalid == "short" ? 1.999 : 2
      s.highFrameStart = invalid == "missing" ? nil : (invalid == "old" ? 48 : 49)
      _ = policy.observe(s)
      XCTAssertEqual(policy.roundLimit, 2, invalid)
      XCTAssertEqual(policy.attempts, 2, invalid)
    }
  }

  func testProductionRecoveryHighProofRequiresConsecutivePublishedFrames() {
    var window = YlDashPublishedOutputWindow()
    for index in 0..<48 {
      window.observe(time: Double(index)/24, position: Double(index)/24,
        generation: 1, width: 640, height: 360, playing: true)
    }
    XCTAssertLessThan(window.evidence(now: 2, generation: 1, width: 640, height: 360).seconds, 2)
    window.observe(time: 2, position: 2, generation: 1, width: 640, height: 360, playing: true)
    let proof = window.evidence(now: 2, generation: 1, width: 640, height: 360)
    XCTAssertEqual(proof.count, 49); XCTAssertEqual(proof.seconds, 2)
    XCTAssertEqual(window.evidence(now: 2.501, generation: 1, width: 640, height: 360).count, 0)
    XCTAssertEqual(window.evidence(now: 2, generation: 2, width: 640, height: 360).count, 0)
    XCTAssertEqual(window.evidence(now: 2, generation: 1, width: 320, height: 180).count, 0)
    for invalid in ["pause", "gap", "position", "generation", "size"] {
      var broken = window
      broken.observe(time: invalid == "gap" ? 2.501 : 2.04,
        position: invalid == "position" ? 2 : 2.04,
        generation: invalid == "generation" ? 2 : 1,
        width: invalid == "size" ? 320 : 640, height: 360, playing: invalid != "pause")
      XCTAssertLessThanOrEqual(broken.count, 1, invalid)
    }
  }

  func testProductionRecoveryRejectsStaleUnsafeAndExpiredCommit() throws {
    var p = YlDashAutoRecoveryPolicy()
    for t in [0.0, 1, 9, 17] { _ = p.observe(productionSample(t, high: t == 0)) }
    let ticket = try XCTUnwrap(p.observe(productionSample(17.5)))
    for s in [productionSample(18, high: true), productionSample(18, allowed: false),
      productionSample(18, generation: 1), productionSample(18, intent: 1), productionSample(18, credential: 1),
      productionSample(18, buffer: 4.999), productionSample(18, remaining: 19.999),
      productionSample(22.501), productionSample(18, bandwidth: 1_600_000)] {
      XCTAssertFalse(p.authorizes(ticket, s))
    }
    XCTAssertTrue(p.authorizes(ticket, productionSample(22.5)))
  }

  func testProductionRecoveryNeedsHighHistoryProgressRequestsAndNaturalHighCancels() throws {
    var p = YlDashAutoRecoveryPolicy()
    for t in [0.0, 1, 9, 17, 25] { XCTAssertNil(p.observe(productionSample(t))) }
    XCTAssertEqual(p.attempts, 0)
    p = YlDashAutoRecoveryPolicy()
    for t in [0.0, 1, 9, 17, 25] { _ = p.observe(productionSample(t, high: t == 0, requests: 1)) }
    XCTAssertEqual(p.attempts, 0)
    p = YlDashAutoRecoveryPolicy()
    for t in [0.0, 1, 9, 17] { _ = p.observe(productionSample(t, high: t == 0)) }
    XCTAssertEqual(p.attempts, 1)
    XCTAssertNil(p.observe(productionSample(17.4, high: true)))
    XCTAssertNil(p.observe(productionSample(17.6)))
    XCTAssertEqual(p.attempts, 1)
  }

  func testFailedPreparationAndRevokedTicketNeverRefundSourceBudget() throws {
    var policy = AbrDiagnosticRecoveryPolicy()
    func sample(_ time: Double, width: Int = 320) -> AbrDiagnosticRecoveryPolicy.Sample {
      .init(time: time, generation: 0, allowed: true, width: width, position: time,
        remaining: 120 - time, bufferAhead: 10, bytes: Int64(time * 200_000),
        transfer: time, requests: Int(time * 4), overdue: 1)
    }
    _ = policy.observe(sample(0, width: 640))
    for time in [1.0, 9, 17] { XCTAssertNil(policy.observe(sample(time))) }
    let first = try XCTUnwrap(policy.observe(sample(17.5)))
    XCTAssertEqual(first.attempt, 1); XCTAssertEqual(first.due, 17.5)
    policy.invalidateIntent(); policy.finish(first)
    XCTAssertFalse(policy.authorizes(first, sample(18)))
    XCTAssertEqual(policy.attempts, 1)
    for time in [20.0, 28, 36] { XCTAssertNil(policy.observe(sample(time))) }
    XCTAssertNil(policy.observe(sample(36.99)))
    let second = try XCTUnwrap(policy.observe(sample(37)))
    XCTAssertEqual(second.attempt, 2); XCTAssertEqual(second.due, 37)
    policy.finish(second) // The second preparation failed; its budget stays spent.
    for time in 38...99 { XCTAssertNil(policy.observe(sample(Double(time)))) }
    XCTAssertEqual(policy.attempts, 2)
    XCTAssertEqual(policy.decision["reason"] as? String, "budgetExhausted")
  }

  @MainActor func testPrerollCandidateAbortsExpiredDeniedAndRevokedIntent() async {
    let absent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
    for (deadline, allowed, expected) in [(ProcessInfo.processInfo.systemUptime - 1, true, "timedOut"),
                                         (ProcessInfo.processInfo.systemUptime + 2, false, "cancelled")] {
      var cleanups = 0
      let result = await AbrDiagnosticPreroll.prepare(AVURLAsset(url: absent), position: .zero,
        deadlineUptime: deadline, allowed: { allowed }, cancelPending: { cleanups += 1 })
      XCTAssertEqual(result.outcome, expected); XCTAssertNil(result.item)
      XCTAssertTrue(result.detached); XCTAssertEqual(cleanups, 1)
    }
    for mode in ["intent", "task", "deadline"] {
      let started = expectation(description: "preroll enters loader: " + mode)
      let cancelled = expectation(description: "abort releases loader: " + mode)
      let held = AbrHeldMetadataLoader(started: started, cancelled: cancelled)
      let asset = AVURLAsset(url: URL(string: "yl-preroll-test://owned/\(UUID().uuidString)/master.m3u8")!)
      asset.resourceLoader.setDelegate(held, queue: DispatchQueue(label: "yl.preroll.cancel-test"))
      var intent = true
      let loading = Task { @MainActor in
        await AbrDiagnosticPreroll.prepare(asset, position: .zero,
          deadlineUptime: ProcessInfo.processInfo.systemUptime + 2,
          allowed: { intent }, cancelPending: { held.cancelAll() })
      }
      await fulfillment(of: [started], timeout: 1)
      if mode == "intent" { intent = false }
      if mode == "task" { loading.cancel() }
      let result = await loading.value
      XCTAssertEqual(result.outcome, mode == "deadline" ? "timedOut" : "cancelled")
      XCTAssertNil(result.item); XCTAssertTrue(result.detached)
      await fulfillment(of: [cancelled], timeout: 1)
      XCTAssertEqual(held.cancellationState.pending, 0)
      XCTAssertEqual(held.cancellationState.owner, 1)
      XCTAssertGreaterThan(held.cancellationState.terminated, 0)
      withExtendedLifetime(held) {}
    }
  }

  @MainActor func testMetadataPreparationReleasesRequestsWhenIntentIsRevoked() async {
    let started = expectation(description: "real metadata request entered")
    let cancelled = expectation(description: "revocation terminates metadata requests")
    let held = AbrHeldMetadataLoader(started: started, cancelled: cancelled)
    let asset = AVURLAsset(url: URL(string: "yl-intent-test://owned/\(UUID().uuidString)/master.m3u8")!)
    asset.resourceLoader.setDelegate(held, queue: DispatchQueue(label: "yl.metadata.intent"))
    var allowed = true
    let operation = Task { @MainActor in
      await AbrDiagnosticCandidatePreparation.loadMetadata(asset,
        deadlineUptime: ProcessInfo.processInfo.systemUptime + 2,
        allowed: { allowed }, cancelPending: { held.cancelAll() })
    }
    await fulfillment(of: [started], timeout: 1)
    allowed = false
    await fulfillment(of: [cancelled], timeout: 1)
    let result = await operation.value
    XCTAssertEqual(result, "cancelled", "Revoked intent must cancel, not wait for the deadline")
    XCTAssertEqual(held.cancellationState.pending, 0)
    XCTAssertEqual(held.cancellationState.owner, 1)
    XCTAssertGreaterThan(held.cancellationState.terminated, 0)
    withExtendedLifetime(held) {}
  }

  @MainActor func testMetadataPreparationRejectsDeniedIntentAndTaskCancellation() async {
    var cleanups = 0, starts = 0
    let absent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
    let denied = await AbrDiagnosticCandidatePreparation.loadMetadata(AVURLAsset(url: absent),
      deadlineUptime: ProcessInfo.processInfo.systemUptime + 2, allowed: { false },
      onStarted: { starts += 1 }, cancelPending: { cleanups += 1 })
    XCTAssertEqual(denied, "cancelled"); XCTAssertEqual(starts, 0); XCTAssertEqual(cleanups, 1)
    let started = expectation(description: "task-cancel metadata request entered")
    let cancelled = expectation(description: "task cancellation terminates requests")
    let held = AbrHeldMetadataLoader(started: started, cancelled: cancelled)
    let asset = AVURLAsset(url: URL(string: "yl-task-test://owned/\(UUID().uuidString)/master.m3u8")!)
    asset.resourceLoader.setDelegate(held, queue: DispatchQueue(label: "yl.metadata.task"))
    let operation = Task { @MainActor in
      await AbrDiagnosticCandidatePreparation.loadMetadata(asset,
        deadlineUptime: ProcessInfo.processInfo.systemUptime + 2, cancelPending: { held.cancelAll() })
    }
    await fulfillment(of: [started], timeout: 1)
    operation.cancel()
    await fulfillment(of: [cancelled], timeout: 1)
    let result = await operation.value
    XCTAssertEqual(result, "cancelled"); XCTAssertEqual(held.cancellationState.pending, 0)
    XCTAssertEqual(held.cancellationState.owner, 1); XCTAssertGreaterThan(held.cancellationState.terminated, 0)
    withExtendedLifetime(held) {}
  }

  @MainActor func testPrerollPreparationCancelsAfterSeekAndPrerollAreIssued() async throws {
    let frameworks = try XCTUnwrap(Bundle.main.privateFrameworksURL)
    let app = try XCTUnwrap(Bundle(url: frameworks.appendingPathComponent("App.framework")))
    let media = try XCTUnwrap(app.resourceURL).appendingPathComponent(
      "flutter_assets/assets/test_media/format_matrix/mp4-avc-aac.mp4")
    for target in ["seeking", "preroll"] {
      var allowed = true, injected = 0, cleanups = 0
      let result = await AbrDiagnosticPreroll.prepare(AVURLAsset(url: media),
        position: CMTime(value: 1, timescale: 1), deadlineUptime: ProcessInfo.processInfo.systemUptime + 2,
        allowed: { allowed }, onOperationStarted: { stage in
          if stage == target { injected += 1; allowed = false }
        }, cancelPending: { cleanups += 1 })
      XCTAssertEqual(injected, 1, target); XCTAssertEqual(result.stage, target)
      XCTAssertEqual(result.outcome, "cancelled"); XCTAssertTrue(result.detached)
      XCTAssertNil(result.item); XCTAssertFalse(result.reusesPrerolledItem); XCTAssertEqual(cleanups, 1)
    }
  }

  @MainActor func testCandidateMetadataPreparationRejectsExpiredAndFailedAssets() async {
    let absent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
    let expiredAsset = AVURLAsset(url: absent)
    var expiredCleanups = 0
    let expired = await AbrDiagnosticCandidatePreparation.loadMetadata(expiredAsset,
      deadlineUptime: ProcessInfo.processInfo.systemUptime - 1, cancelPending: { expiredCleanups += 1 })
    XCTAssertEqual(expiredCleanups, 1)
    XCTAssertEqual(expired, "timedOut")
    var error: NSError?
    XCTAssertEqual(expiredAsset.statusOfValue(forKey: "playable", error: &error), .cancelled,
      "An expired candidate must be cancelled, never reported as loaded")
    var failedCleanups = 0
    let failed = await AbrDiagnosticCandidatePreparation.loadMetadata(AVURLAsset(url: absent),
      deadlineUptime: ProcessInfo.processInfo.systemUptime + 2, cancelPending: { failedCleanups += 1 })
    XCTAssertEqual(failedCleanups, 1)
    XCTAssertEqual(failed, "failed")

    let started = expectation(description: "metadata loading entered real resource loader")
    let cancelled = expectation(description: "deadline cancels pending loading request")
    let held = AbrHeldMetadataLoader(started: started, cancelled: cancelled)
    let asset = AVURLAsset(url: URL(string: "yl-warmup-test://owned/master.m3u8")!)
    asset.resourceLoader.setDelegate(held, queue: DispatchQueue(label: "yl.warmup.deadline-test"))
    let loading = Task { @MainActor in
      await AbrDiagnosticCandidatePreparation.loadMetadata(asset,
        deadlineUptime: ProcessInfo.processInfo.systemUptime + 2, cancelPending: { held.cancelAll() })
    }
    await fulfillment(of: [started], timeout: 1)
    let timedOut = await loading.value
    XCTAssertEqual(timedOut, "timedOut")
    await fulfillment(of: [cancelled], timeout: 1)
    XCTAssertEqual(held.cancellationState.pending, 0)
    XCTAssertEqual(held.cancellationState.owner, 1)
    XCTAssertGreaterThan(held.cancellationState.terminated, 0)
    withExtendedLifetime(held) {}
  }

  func testTriggeredFaultRequiresPublishedHighBaselineAfterInstall() {
    var gate = AbrDiagnosticFaultGate()
    func sample(_ time: Double, _ width: Int = 640, _ generation: Int = 1,
      _ installed: Double? = 9) -> [String: Any]? {
      gate.observe(elapsed: time, generation: generation, frames: 1, width: width,
        position: time, rate: 1, itemStatus: 1, seekPending: false,
        installedElapsed: installed, attempts: 2)
    }
    XCTAssertNil(sample(8, 640, 1, nil))
    for i in 0..<48 { XCTAssertNil(sample(10 + Double(i)/24)) }
    let trigger = sample(12)
    XCTAssertEqual(trigger?["highFrames"] as? Int, 49)
    XCTAssertEqual(trigger?["installedElapsed"] as? Double, 9)
    XCTAssertNil(sample(13), "Only one fault may be requested")
    gate = AbrDiagnosticFaultGate()
    for i in 0..<48 { _ = sample(10 + Double(i)/24) }
    XCTAssertNil(sample(12, 320))
    XCTAssertNil(sample(13))
    XCTAssertNil(sample(14, 640, 2))
    XCTAssertNil(sample(71), "Leave time for the unchanged recovery windows")
  }

  func testDeviceCaptureRequiresExplicitOwnedPrivateURL() {
    func permits(_ text: String, _ host: String? = nil) -> Bool {
      AbrDiagnosticCaptureURL.permits(URL(string: text)!, ownedHost: host)
    }
    XCTAssertTrue(permits("http://127.0.0.1:1234/manifest.mpd"))
    XCTAssertTrue(permits("http://192.168.50.196:1234/manifest.mpd", "192.168.50.196"))
    XCTAssertFalse(permits("http://192.168.50.196:1234/manifest.mpd"))
    for host in ["8.8.8.8", "0.0.0.0", "169.254.1.1", "localhost", "172.32.1.1"] {
      XCTAssertFalse(permits("http://\(host):1234/manifest.mpd", host))
    }
    XCTAssertFalse(permits("http://192.168.50.196:1234/manifest.mpd", "192.168.50.197"))
    XCTAssertFalse(permits("http://user@127.0.0.1:1234/manifest.mpd"))
    XCTAssertFalse(permits("http://127.0.0.1:1234/manifest.mpd?other=1"))
    XCTAssertFalse(permits("http://127.0.0.1/manifest.mpd"))
  }

  @MainActor func testPublicTransportRevisionOnlyAdvancesForAcknowledgedCommands() async throws {
    let fixture = AppleHostFixture(); defer { fixture.host.close() }
    let loaded = try await fixture.host.load(request: AppleHostFixture.request("intent-revision"))
    let initial = fixture.host.acknowledgedTransportRevision
    XCTAssertThrowsError(try fixture.host.seekTo(command: .init(sessionId: loaded.sessionId, positionMs: -1)))
    XCTAssertThrowsError(try fixture.host.pause(command: .init(sessionId: "retired")))
    XCTAssertEqual(fixture.host.acknowledgedTransportRevision, initial)
    try fixture.host.seekTo(command: .init(sessionId: loaded.sessionId, positionMs: 1000))
    XCTAssertEqual(fixture.host.acknowledgedTransportRevision, initial + 1)
    try fixture.host.pause(command: .init(sessionId: loaded.sessionId))
    XCTAssertEqual(fixture.host.acknowledgedTransportRevision, initial + 2)
    try fixture.host.setVolume(volume: 0.5)
    XCTAssertEqual(fixture.host.acknowledgedTransportRevision, initial + 2)
    try fixture.host.seekTo(command: .init(sessionId: loaded.sessionId, positionMs: 0))
    XCTAssertEqual(fixture.host.acknowledgedTransportRevision, initial + 3, "Returning to the old position cannot revive old authority")
  }

  func testCredentialCommitFenceOrdersInstallationAndBackgroundStripping() throws {
    let context = YlHlsCredentialContext()
    let before = context.revision
    context.strip("first") // A redirect after the caller sampled, before commit.
    var installed = false
    XCTAssertFalse(context.withUnchangedRevision(before) { installed = true })
    XCTAssertFalse(installed)
    let attempted = DispatchSemaphore(value:0), finished = DispatchSemaphore(value:0)
    let done = expectation(description:"background stripping completes after commit")
    XCTAssertTrue(context.withUnchangedRevision(1) {
      DispatchQueue.global().async {
        attempted.signal(); context.strip("second"); finished.signal(); done.fulfill()
      }
      XCTAssertEqual(attempted.wait(timeout:.now()+1),.success)
      XCTAssertEqual(finished.wait(timeout:.now()+0.05),.timedOut,"Credential change cannot interleave inside accepted installation")
      installed = true
    })
    wait(for:[done],timeout:2)
    XCTAssertTrue(installed); XCTAssertEqual(context.revision,2)
    struct CommitFailure: Error {}
    XCTAssertThrowsError(try context.withUnchangedRevision(2) { throw CommitFailure() })
    context.strip("third"); XCTAssertEqual(context.revision,3,"Thrown commit must release the fence")
  }

  @MainActor func testCredentialFenceCoversActualDashBackendItemInstallation() throws {
    let context = YlHlsCredentialContext(), data = mpd
    let original = try prepare(DashLoaderProtocol.configuration { $0.respond(data) },context:context)
    let candidate = try prepare(DashLoaderProtocol.configuration { $0.respond(data) },context:context)
    defer { candidate.discard() }
    let player = AVPlayer()
    let attempted = DispatchSemaphore(value:0), finished = DispatchSemaphore(value:0)
    let done = expectation(description:"strip completes after backend item commit")
    var replacing = false
    let backend = YlAvPlayerBackend(playerId:995,
      services:.init(platform:.current,textureOutput:AppleTestTexture(),makeDisplayDriver:{ _ in AppleTestDisplay() }),
      configuration:.init(map:["audioPolicy":"appManaged"]),player:player,
      makePlayerItem:{ asset in
        if replacing {
          DispatchQueue.global().async {
            attempted.signal(); context.strip("changed-at-install"); finished.signal(); done.fulfill()
          }
          XCTAssertEqual(attempted.wait(timeout:.now()+1),.success)
          XCTAssertEqual(finished.wait(timeout:.now()+0.05),.timedOut)
        }
        return AVPlayerItem(asset:asset)
      },emit:{ _ in })
    defer { backend.dispose() }
    let source = YlAppleSourceDescriptor(uri:origin.absoluteString,kind:.network,formatHint:.dash)
    try backend.stagePreparedHls(source:source,prepared:original,resume:false)
    try backend.activate()
    let oldItem = try XCTUnwrap(player.currentItem)
    replacing = true
    XCTAssertTrue(try context.withUnchangedRevision(0) { try backend.replaceActiveDash(source:source,prepared:candidate) })
    XCTAssertTrue(player.currentItem !== oldItem)
    wait(for:[done],timeout:2)
    XCTAssertEqual(context.revision,1)
  }

  func testCredentialRevisionIsConcurrentIdempotentAndLoadScoped() {
    let context = YlHlsCredentialContext()
    DispatchQueue.concurrentPerform(iterations: 256) { context.strip("resource-\($0 % 16)") }
    XCTAssertEqual(context.revision,16)
    for index in 0..<16 { XCTAssertTrue(context.isStripped("resource-\(index)")) }
    XCTAssertEqual(YlHlsCredentialContext().revision,0)
  }

  func testRecoveryCredentialRevisionRevokesTicketAndPreservesBudget() throws {
    var policy = AbrDiagnosticRecoveryPolicy()
    func sample(_ time: Double, width: Int = 320, revision: UInt64 = 0) -> AbrDiagnosticRecoveryPolicy.Sample {
      .init(time: time, generation: 0, allowed: true, width: width, position: time,
        remaining: 120-time, bufferAhead: 10, bytes: Int64(time*200_000), transfer: time,
        requests: Int(time*4), overdue: 1, credentialRevision: revision)
    }
    for (time,width) in [(0.0,640),(1.0,320),(9.0,320),(17.0,320)] { _ = policy.observe(sample(time,width:width)) }
    let old = try XCTUnwrap(policy.observe(sample(17.5)))
    XCTAssertFalse(policy.authorizes(old,sample(17.6,revision:1)), "Credential stripping revokes authority without an item or transport change")
    _ = policy.observe(sample(18,revision:1))
    policy.finish(old)
    XCTAssertEqual(policy.attempts,1)
    _ = policy.observe(sample(26,revision:1)); _ = policy.observe(sample(34,revision:1))
    XCTAssertNil(policy.observe(sample(34.99,revision:1)))
    let next = try XCTUnwrap(policy.observe(sample(35,revision:1)))
    XCTAssertEqual(next.attempt,2); XCTAssertTrue(policy.authorizes(next,sample(35.1,revision:1)))
    XCTAssertFalse(policy.authorizes(old,sample(35.1,revision:1)))
  }

  @MainActor func testPreparedRecoveryCandidateSharesCredentialStrippingAcrossRedirect() async throws {
    let server = try DashHTTPServer(), other = try DashHTTPServer()
    defer { server.close(); other.close() }
    let data = mpd
    server.handler = { request in
      if request.path == "/movie.mpd" { return (200,[:],data) }
      if request.path == "/seg-1.m4s" { return (302,["Location":other.url("/hop").absoluteString],Data()) }
      return (200,[:],Data([1,2,3]))
    }
    other.handler = { _ in (302,["Location":server.url("/return").absoluteString],Data()) }
    let context = YlHlsCredentialContext()
    let current = try YlPreparedHlsAsset(originURL:server.url("/movie.mpd"),isDash:true,
      headers:["Authorization":"fixture","Cookie":"fixture","X-Client":"ordinary"],credentials:["X-Session":"fixture"],
      configuration:.init(map:[:]),cancellationToken:.init(),credentialContext:context)
    defer { current.discard() }
    let candidate = try AbrDiagnosticCandidatePreparation.prepareReplacement(originURL:server.url("/movie.mpd"),
      headers:["Authorization":"fixture","Cookie":"fixture","X-Client":"ordinary"],credentials:["X-Session":"fixture"],credentialContext:context)
    defer { candidate.discard() }
    let cancelledCandidate = try AbrDiagnosticCandidatePreparation.prepareReplacement(originURL:server.url("/movie.mpd"),
      headers:["X-Client":"ordinary"],credentials:["X-Session":"fixture"],credentialContext:context)
    defer { cancelledCandidate.discard() }
    func segment(_ prepared:YlPreparedHlsAsset) throws -> URL {
      let master = read(prepared.loader,prepared.asset.url)
      let video = read(prepared.loader,try child(master.received))
      return try XCTUnwrap(String(decoding:video.received,as:UTF8.self).split(separator:"\n").first { $0.hasPrefix("http:") }.flatMap { URL(string:String($0)) })
    }
    let oldURL = try segment(current), candidateURL = try segment(candidate)
    XCTAssertEqual(context.revision,0)
    var policy = AbrDiagnosticRecoveryPolicy()
    var epoch = ProcessInfo.processInfo.systemUptime
    func sample(_ time: Double, width: Int = 320) -> AbrDiagnosticRecoveryPolicy.Sample {
      .init(time:time,generation:0,allowed:true,width:width,position:time,remaining:120-time,
        bufferAhead:10,bytes:Int64(time*200_000),transfer:time,requests:Int(time*4),overdue:1,
        credentialRevision:context.revision)
    }
    for (time,width) in [(0.0,640),(1.0,320),(9.0,320),(17.0,320)] { _ = policy.observe(sample(time,width:width)) }
    let ticket = try XCTUnwrap(policy.observe(sample(17.5)))
    epoch = ProcessInfo.processInfo.systemUptime
    let frameworks = try XCTUnwrap(Bundle.main.privateFrameworksURL)
    let app = try XCTUnwrap(Bundle(url: frameworks.appendingPathComponent("App.framework")))
    let media = try XCTUnwrap(app.resourceURL).appendingPathComponent("flutter_assets/assets/test_media/format_matrix/mp4-avc-aac.mp4")
    var redirectsCompleted = false, cleanups = 0
    let prepared = await AbrDiagnosticPreroll.prepare(AVURLAsset(url:media),position:.zero,
      deadlineUptime:epoch+2,allowed:{ policy.authorizes(ticket,sample(17.5+ProcessInfo.processInfo.systemUptime-epoch)) },
      onReady:{
        do {
          let (_,response) = try await URLSession.shared.data(from:oldURL)
          XCTAssertEqual((response as? HTTPURLResponse)?.statusCode,200); redirectsCompleted = true
        } catch { XCTFail("Owned redirect request failed") }
      },cancelPending:{ cleanups += 1; cancelledCandidate.discard() })
    await prepared.readyCommand?.value
    XCTAssertTrue(redirectsCompleted); XCTAssertEqual(prepared.outcome,"cancelled")
    XCTAssertTrue(prepared.detached); XCTAssertNil(prepared.item); XCTAssertEqual(cleanups,1)
    XCTAssertFalse(policy.authorizes(ticket,sample(17.5+ProcessInfo.processInfo.systemUptime-epoch)))
    XCTAssertEqual(policy.attempts,1,"A credential change never refunds the source budget")
    XCTAssertThrowsError(try cancelledCandidate.takeLoader(),"Revocation must consume and cancel the candidate loader")
    XCTAssertEqual(cancelledCandidate.loader.diagnosticProxySnapshot["cancelled"],1)
    XCTAssertTrue(context.isStripped(server.url("/seg-1.m4s").absoluteString))
    XCTAssertEqual(context.revision,1)
    XCTAssertTrue(candidate.loader.credentialContext === context, "A prepared recovery must keep its user Load credential history")
    let (_,nextResponse) = try await URLSession.shared.data(from:candidateURL)
    XCTAssertEqual((nextResponse as? HTTPURLResponse)?.statusCode,200)
    let requests = server.requests.filter { $0.path == "/seg-1.m4s" }
    XCTAssertEqual(requests.count,2); XCTAssertEqual(requests.first?.headers["authorization"],"fixture")
    XCTAssertNil(requests.last?.headers["authorization"]); XCTAssertNil(requests.last?.headers["cookie"])
    XCTAssertNil(requests.last?.headers["x-session"]); XCTAssertEqual(requests.last?.headers["x-client"],"ordinary")
    for r in other.requests + server.requests.filter({ $0.path == "/return" }) {
      XCTAssertNil(r.headers["authorization"]); XCTAssertNil(r.headers["cookie"]); XCTAssertNil(r.headers["x-session"])
    }
    XCTAssertEqual(context.revision,1,"Repeated stripping of the same resource is idempotent")
    XCTAssertEqual(YlHlsCredentialContext().revision,0,"A different user Load has its own history")
  }

  func testRecoveryTicketRejectsAcknowledgedIntentRevisionWithoutItemChange() throws {
    var policy = AbrDiagnosticRecoveryPolicy()
    func sample(_ time: Double, width: Int = 320, revision: UInt64 = 0) -> AbrDiagnosticRecoveryPolicy.Sample {
      .init(time: time, generation: 0, allowed: true, width: width,
        position: time, remaining: 120 - time, bufferAhead: 10,
        bytes: Int64(time * 200_000), transfer: time, requests: Int(time * 4), overdue: 1,
        intentRevision: revision)
    }
    for (time, width) in [(0.0,640),(1.0,320),(9.0,320),(17.0,320)] { _ = policy.observe(sample(time,width:width)) }
    let ticket = try XCTUnwrap(policy.observe(sample(17.5)))
    XCTAssertTrue(policy.authorizes(ticket, sample(17.6)))
    XCTAssertFalse(policy.authorizes(ticket, sample(17.6, revision: 1)), "An acknowledged forward seek keeps the item but revokes its old ticket")
    _ = policy.observe(sample(18, revision: 1))
    XCTAssertFalse(policy.authorizes(ticket, sample(18.1, revision: 2)), "Pause/resume or a second seek cannot revive old authority")
    XCTAssertEqual(policy.attempts, 1, "Changing accepted intent never refunds source budget")
    _ = policy.observe(sample(26, revision: 1)); _ = policy.observe(sample(34, revision: 1))
    XCTAssertEqual(policy.attempts, 2)
    XCTAssertNil(policy.observe(sample(34.99, revision: 1)))
    let next = try XCTUnwrap(policy.observe(sample(35, revision: 1)))
    XCTAssertEqual(next.attempt, 2)
    XCTAssertTrue(policy.authorizes(next, sample(35.1, revision: 1)))
  }

  func testAutomaticRecoveryCandidateBudgetAndSafety() {
    XCTAssertEqual(AbrDiagnosticRecoveryPolicy.contiguousAhead(position: 10, ranges: [(20, 25)]), 0)
    XCTAssertEqual(AbrDiagnosticRecoveryPolicy.contiguousAhead(position: 10, ranges: [(0, 12), (20, 25)]), 2)
    XCTAssertEqual(AbrDiagnosticRecoveryPolicy.contiguousAhead(position: 10, ranges: [(12, 18), (0, 12)]), 8)
    XCTAssertEqual(AbrDiagnosticRecoveryPolicy.contiguousAhead(position: .nan, ranges: [(0, 20)]), 0)
    var policy = AbrDiagnosticRecoveryPolicy()
    func sample(_ time: Double, generation: Int = 0, allowed: Bool = true, width: Int = 320,
                bytes: Int64? = nil) -> AbrDiagnosticRecoveryPolicy.Sample {
      .init(time: time, generation: generation, allowed: allowed, width: width,
        position: time, remaining: 120 - time, bufferAhead: 10,
        bytes: bytes ?? Int64(time * 200_000), transfer: time, requests: Int(time * 4), overdue: 1)
    }
    XCTAssertNil(policy.observe(sample(0, width: 640)))
    XCTAssertNil(policy.observe(sample(1)))
    XCTAssertNil(policy.observe(sample(9)))
    XCTAssertNil(policy.observe(sample(17))) // reserve, not execute
    XCTAssertEqual(policy.attempts, 1)
    XCTAssertNil(policy.observe(sample(17.49)))
    let first = policy.observe(sample(17.5))!
    XCTAssertTrue(policy.authorizes(first, sample(17.6)))
    XCTAssertFalse(policy.authorizes(first, sample(17.6, allowed: false)))
    XCTAssertFalse(policy.authorizes(first, sample(17.6, generation: 1)))
    policy.invalidateIntent()
    XCTAssertFalse(policy.authorizes(first, sample(17.7)), "Resume cannot resurrect a cancelled ticket")
    policy.finish(first)
    XCTAssertNil(policy.observe(sample(18, generation: 1, width: 640)))
    XCTAssertNil(policy.observe(sample(19, generation: 1)))
    XCTAssertNil(policy.observe(sample(27, generation: 1)))
    XCTAssertNil(policy.observe(sample(35, generation: 1)))
    XCTAssertEqual(policy.attempts, 2)
    XCTAssertNil(policy.observe(sample(35.99, generation: 1)))
    let second = policy.observe(sample(36, generation: 1))!
    policy.finish(second)
    for time in 37...90 { XCTAssertNil(policy.observe(sample(Double(time), generation: 1))) }
    XCTAssertEqual(policy.attempts, 2, "Successful frames/new item never refund source budget")
    var cancelled = AbrDiagnosticRecoveryPolicy()
    _ = cancelled.observe(sample(0, width: 640)); _ = cancelled.observe(sample(1))
    _ = cancelled.observe(sample(9)); _ = cancelled.observe(sample(17))
    XCTAssertNil(cancelled.observe(sample(17.5, allowed: false)))
    XCTAssertEqual(cancelled.attempts, 1, "Paused/cancelled reservation remains charged")
    var weak = AbrDiagnosticRecoveryPolicy()
    _ = weak.observe(sample(0, width: 640))
    for time in 1...80 { XCTAssertNil(weak.observe(sample(Double(time), bytes: Int64(time * 20_000)))) }
    XCTAssertEqual(weak.attempts, 0)
  }

  func testAutomaticRecoveryCannotReserveUnderDimensionCapsOrFixedSelection() {
    let cases: [(String, Double, CGSize, String?, Int)] = [
      ("automatic", 0, .zero, nil, 1),
      ("bitrate", 500_000, .zero, nil, 0),
      ("width", 0, CGSize(width: 320, height: 100_000), nil, 0),
      ("height", 0, CGSize(width: 100_000, height: 180), nil, 0),
      ("fixed", 0, .zero, "low-track", 0),
    ]
    for (name, peak, resolution, fixed, expectedAttempts) in cases {
      var policy = AbrDiagnosticRecoveryPolicy()
      let allowed = AbrDiagnosticRecoveryEligibility.permitsPolicy(
        peakBitRate: peak, maximumResolution: resolution, fixedTrackId: fixed)
      for time in [0.0, 1, 9, 17, 17.5] {
        _ = policy.observe(.init(time: time, generation: 0, allowed: allowed,
          width: time == 0 ? 640 : 320, position: time + 10, remaining: 110 - time,
          bufferAhead: 10, bytes: Int64(time * 200_000), transfer: time,
          requests: Int(time * 4), overdue: 1))
      }
      XCTAssertEqual(policy.attempts, expectedAttempts, name)
    }
  }

  func testAutomaticRecoveryExplainsUntriggeredWindows() {
    var policy = AbrDiagnosticRecoveryPolicy()
    func sample(_ time: Double, width: Int = 320, allowed: Bool = true, buffer: Double = 10) -> AbrDiagnosticRecoveryPolicy.Sample {
      .init(time: time, generation: 0, allowed: allowed, width: width, position: time,
        remaining: 120 - time, bufferAhead: buffer, bytes: Int64(time * 90_000),
        transfer: time, requests: Int(time * 4), overdue: 1)
    }
    XCTAssertNil(policy.observe(sample(0, width: 640)))
    XCTAssertEqual(policy.decision["reason"] as? String, "highOutput")
    XCTAssertNil(policy.observe(sample(1)))
    XCTAssertNil(policy.observe(sample(9)))
    XCTAssertEqual(policy.decision["reason"] as? String, "insufficientBandwidth")
    XCTAssertEqual(policy.decision["windowBitrate"] as? Double, 720_000)
    XCTAssertEqual(policy.attempts, 0)
    XCTAssertNil(policy.observe(sample(10, buffer: 4)))
    XCTAssertEqual(policy.decision["reason"] as? String, "insufficientBuffer")
    XCTAssertNil(policy.observe(sample(11, allowed: false)))
    XCTAssertEqual(policy.decision["reason"] as? String, "playbackIneligible")
    XCTAssertEqual(policy.decision["attempts"] as? Int, 0)
  }

  @MainActor
  func testActualOwnedDashAdaptiveObservation() async throws {
    let env = ProcessInfo.processInfo.environment
    guard let rawURL = env["YL_ABR_PROBE_URL"], let rawDirectory = env["YL_ABR_PROBE_DIRECTORY"] else { return }
    let url = try XCTUnwrap(URL(string: rawURL))
    let token = try XCTUnwrap(env["YL_ABR_PROBE_TOKEN"])
    #if os(iOS) && !targetEnvironment(simulator)
    guard env["YL_ABR_PROBE_DEVICE"] == "1", let ownedHost = env["YL_ABR_PROBE_OWNED_HOST"],
      AbrDiagnosticCaptureURL.permits(url, ownedHost: ownedHost),
      token.range(of: "^[a-f0-9]{32}$", options: .regularExpression) != nil else {
      XCTFail("Physical capture requires explicit owned private source and token"); return
    }
    let captureDeviceKind = "physical"
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("yl-abr-\(token)", isDirectory: true)
    XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    #else
    guard env["YL_ABR_PROBE_DEVICE"] != "1", AbrDiagnosticCaptureURL.permits(url, ownedHost: nil) else {
      XCTFail("Local capture requires loopback source"); return
    }
    let captureDeviceKind = "local"
    let directory = URL(fileURLWithPath: rawDirectory)
    #endif
    let clientLogStart = Date()
    defer {
      if env["YL_ABR_PROBE_CLIENT_LOG"] == "1" {
        do { try AbrClientNetworkLog.write(since: clientLogStart,
          to: directory.appendingPathComponent("client-network.jsonl")) }
        catch { XCTFail("Current-process network log export failed: \(error)") }
      }
    }
    let proxyBoundaryFile = try AbrProxyBoundaryFile(directory.appendingPathComponent("proxy-requests.jsonl"))
    let connectionFile = try env["YL_ABR_PROBE_CONNECTION_KEY"].map { _ in
      try AbrProxyBoundaryFile(directory.appendingPathComponent("transaction-connections.jsonl"))
    }
    if let key = env["YL_ABR_PROBE_CONNECTION_KEY"], let connectionFile {
      YlHlsMediaProxy.beginDiagnosticConnectionCapture(key: Data(key.utf8),
        connections: { connectionFile.append($0) }, requests: { proxyBoundaryFile.append($0) })
    } else { YlHlsMediaProxy.diagnosticRequestObserver = { proxyBoundaryFile.append($0) } }
    let proxyBoundaryCapture = try XCTUnwrap(YlHlsMediaProxy.diagnosticRequestCapture)
    defer {
      YlHlsMediaProxy.diagnosticRequestObserver = nil
      proxyBoundaryCapture.stop()
      XCTAssertTrue(proxyBoundaryCapture.wait(timeout: 2), "Request boundary delivery did not drain")
      proxyBoundaryFile.close()
      connectionFile?.close()
      XCTAssertFalse(connectionFile?.failed ?? false)
      XCTAssertFalse(proxyBoundaryFile.failed)
    }
    let processProof: [String: Any] = ["pid": ProcessInfo.processInfo.processIdentifier,
      "executable": ProcessInfo.processInfo.arguments[0], "token": token, "deviceKind": captureDeviceKind]
    try JSONSerialization.data(withJSONObject: processProof, options: [.sortedKeys])
      .write(to: directory.appendingPathComponent("process.json"), options: .atomic)
    let direct = env["YL_ABR_PROBE_DIRECT_HLS"] == "1"
    let programmeSeconds = try XCTUnwrap(Int(env["YL_ABR_PROBE_SECONDS"] ?? "40"))
    XCTAssertTrue([40, 120].contains(programmeSeconds))
    let startupDelayMs = try XCTUnwrap(Int(env["YL_ABR_PROBE_STARTUP_DELAY_MS"] ?? "0"))
    XCTAssertTrue((0...2000).contains(startupDelayMs))
    let recoveryAction = env["YL_ABR_PROBE_RECOVERY_ACTION"] ?? "none"
    let autoScenario = env["YL_ABR_PROBE_AUTO_SCENARIO"] ?? "normal"
    guard ["normal", "pause-first", "pause-during-preparation", "pause-during-metadata", "seek-during-preparation", "caps-during-preparation", "fixed-during-preparation"].contains(autoScenario), autoScenario == "normal" || recoveryAction == "auto-reload" else {
      XCTFail("Invalid automatic recovery scenario"); return
    }
    guard ["none", "seek-current", "reload-source", "auto-reload"].contains(recoveryAction),
          recoveryAction == "none" || (!direct && programmeSeconds == 120) else {
      XCTFail("Invalid recovery diagnostic"); return
    }
    let candidatePreparation = env["YL_ABR_PROBE_CANDIDATE_PREPARATION"] ?? "manifest-only"
    guard ["manifest-only", "asset-metadata", "asset-preroll"].contains(candidatePreparation),
      candidatePreparation == "manifest-only" || (recoveryAction == "auto-reload" && !direct && programmeSeconds == 120) else {
      XCTFail("Invalid candidate preparation diagnostic"); return
    }
    guard autoScenario != "pause-during-metadata" || candidatePreparation == "asset-metadata" else {
      XCTFail("Metadata intent injection requires metadata preparation"); return
    }
    guard !["pause-during-preparation", "seek-during-preparation", "caps-during-preparation", "fixed-during-preparation"].contains(autoScenario) || candidatePreparation == "asset-preroll" else {
      XCTFail("Mid-preparation pause requires preroll"); return
    }
    let publicPolicyCycle = env["YL_ABR_PROBE_PUBLIC_POLICY_CYCLE"] == "1"
    guard !publicPolicyCycle || (!direct && programmeSeconds == 120 && recoveryAction == "none"
      && autoScenario == "normal" && candidatePreparation == "manifest-only" && startupDelayMs == 0) else {
      XCTFail("Public policy cycle requires managed 120s without diagnostic recovery"); return
    }
    let publicPolicyRace = env["YL_ABR_PROBE_PUBLIC_POLICY_RACE"] == "1"
    guard !publicPolicyRace || (!publicPolicyCycle && !direct && programmeSeconds == 120
      && recoveryAction == "auto-reload" && candidatePreparation == "asset-preroll" && startupDelayMs == 0
      && ["caps-during-preparation", "fixed-during-preparation", "pause-during-preparation", "seek-during-preparation"].contains(autoScenario)) else {
      XCTFail("Public policy race requires managed caps/fixed preroll diagnostic"); return
    }
    let productionRecovery = env["YL_ABR_PROBE_PRODUCTION_RECOVERY"] == "1"
    guard !productionRecovery || (captureDeviceKind == "physical" && !direct && !publicPolicyCycle && !publicPolicyRace
      && programmeSeconds == 120 && recoveryAction == "auto-reload" && candidatePreparation == "manifest-only"
      && autoScenario == "normal" && startupDelayMs == 0) else { XCTFail("Invalid production recovery capture"); return }
    let productionCommand = env["YL_ABR_PROBE_PRODUCTION_COMMAND"] ?? "none"
    guard ["none", "pause-resume", "pause-prepared", "seek-prepared", "load-prepared"].contains(productionCommand), productionCommand == "none" || productionRecovery else {
      XCTFail("Invalid production command scenario"); return
    }
    var faultURL: URL?
    if let rawFaultURL = env["YL_ABR_PROBE_FAULT_URL"], !rawFaultURL.isEmpty {
      let control = try XCTUnwrap(URL(string: rawFaultURL))
      var validation = try XCTUnwrap(URLComponents(url: control, resolvingAgainstBaseURL: false))
      validation.path = "/manifest.mpd"
      guard productionRecovery, control.host == url.host, control.path == "/fault/" + token,
        let validationURL = validation.url,
        AbrDiagnosticCaptureURL.permits(validationURL, ownedHost: env["YL_ABR_PROBE_OWNED_HOST"]) else {
        XCTFail("Fault control must use the owned capture host and token"); return
      }
      faultURL = control
    }
    var faultGate = AbrDiagnosticFaultGate()
    var faultReceipt: [String: Any]?
    var faultTask: Task<Void, Never>?
    let faultConfiguration = URLSessionConfiguration.ephemeral
    faultConfiguration.timeoutIntervalForRequest = 3
    faultConfiguration.timeoutIntervalForResource = 3
    let faultSession = URLSession(configuration: faultConfiguration)
    defer { faultTask?.cancel(); faultSession.invalidateAndCancel() }
    var productionCommandEvents: [String: Any] = [:]
    var productionObservedEvents: [[String: Any]] = []
    let productionBarrier = DispatchSemaphore(value: 0)
    defer { productionBarrier.signal() }
    // The serial preparation queue invokes this only after a real candidate exists.
    // The main queue issues public commands; the production deadline remains 2s.
    var productionPreparedCallback: ((YlOpenCancellationToken) -> Void)?
    var productionCommandTask: Task<Void, Never>?
    defer { productionCommandTask?.cancel() }
    let productionEpoch = ProcessInfo.processInfo.systemUptime
    var productionPolicyFile: FileHandle?
    var productionPolicyWriteFailed = false
    if productionRecovery {
      let path = directory.appendingPathComponent("policy-decisions.jsonl")
      _ = FileManager.default.createFile(atPath: path.path, contents: nil)
      productionPolicyFile = try FileHandle(forWritingTo: path)
    }
    defer { try? productionPolicyFile?.close() }
    func productionEvent(_ input: [String: Any]) -> [String: Any] {
      var result = input
      for key in ["elapsed", "elapsedAfter", "due", "preparationDeadline"] {
        if let value = result[key] as? Double { result[key] = value - productionEpoch }
      }
      return result
    }
    // Preserve the historical managed probe's preparation-before-player order.
    let prepared: YlPreparedHlsAsset?
    if direct || publicPolicyCycle || publicPolicyRace || productionRecovery {
      prepared = nil
      if startupDelayMs > 0 {
        // Explicitly arm the same first-GET clock before the diagnostic delay.
        let (_, response) = try await URLSession.shared.data(from: url)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
      }
    } else {
      do {
        prepared = try await Task.detached {
          try YlPreparedHlsAsset(originURL: url, isDash: true, headers: [:],
            configuration: .init(map: [:]), cancellationToken: .init())
        }.value
      } catch {
        let native = error as? NativePlayerError
        NSLog("[YL-ABR] preparationFailure category=%@ code=%@", native?.category ?? "unknown", native?.code ?? "unknown")
        throw error
      }
    }
    if startupDelayMs > 0 { try await Task.sleep(nanoseconds: UInt64(startupDelayMs) * 1_000_000) }
    let player = AVPlayer()
    var warmedItem: AVPlayerItem?
    let output = AppleTestTexture()
    let presentationTimes = AbrPublishedFrameTimes()
    var tick: (() -> Void)?
    var states: [YlNativeState] = []
    var backendFailure: String?
    var backend: YlAvPlayerBackend?
    var publicHost: YlApplePlayerHost?
    let publicCallbacks = AppleRecordingCallbacks()
    var publicSessionId: String?
    var policyPhase = "initial-auto"
    var publicPolicyEvents: [[String: Any]] = []
    let source = YlAppleSourceDescriptor(uri: url.absoluteString, kind: .network, formatHint: .dash)
    var directOutput: AVPlayerItemVideoOutput?
    var directCompleted = false
    var endTask: Task<Void, Never>?
    defer { endTask?.cancel(); publicHost?.close(); backend?.dispose(); player.pause(); player.replaceCurrentItem(with: nil) }
    if productionCommand.hasSuffix("-prepared") {
      productionPreparedCallback = { token in
        let preparedAt = ProcessInfo.processInfo.systemUptime - productionEpoch
        DispatchQueue.main.async {
          guard productionCommandTask == nil else { productionBarrier.signal(); return }
          productionCommandTask = Task { @MainActor in
            defer { productionBarrier.signal() }
            do {
              let host = try XCTUnwrap(publicHost), session = try XCTUnwrap(publicSessionId)
              let item = player.currentItem, position = CMTimeGetSeconds(player.currentTime())
              let target = Int64(position * 1000) + 1000
              productionCommandEvents = ["sessionId": session, "scenario": productionCommand,
                "candidatePrepared": preparedAt, "commandStarted": ProcessInfo.processInfo.systemUptime - productionEpoch,
                "attemptsAtCommand": host.dashRecoveryAttempts, "positionBefore": position, "targetMs": target]
              if productionCommand == "pause-prepared" {
                try host.pause(command: .init(sessionId: session))
                productionCommandEvents["pausePosition"] = CMTimeGetSeconds(player.currentTime())
                productionCommandEvents["pauseAcknowledged"] = !host.playbackIntent && player.rate == 0
              } else if productionCommand == "seek-prepared" {
                try host.seekTo(command: .init(sessionId: session, positionMs: target))
              } else {
                let loaded = try await host.load(request: AppleHostFixture.request("public-policy-cycle",
                  url: url.absoluteString, format: .dash, autoplay: true, start: target))
                publicSessionId = loaded.sessionId
                productionCommandEvents["newSessionId"] = loaded.sessionId
                productionCommandEvents["newAttempts"] = host.dashRecoveryAttempts
                XCTAssertEqual(host.dashRecoveryAttempts, 0, "Successful Load returns its own recovery budget")
              }
              productionCommandEvents["commandCompleted"] = ProcessInfo.processInfo.systemUptime - productionEpoch
              productionCommandEvents["tokenCancelled"] = token.isCancelled
              productionCommandEvents["itemUnchanged"] = player.currentItem === item
              productionCommandEvents["oldEvents"] = productionObservedEvents
              productionCommandEvents["released"] = ProcessInfo.processInfo.systemUptime - productionEpoch
              productionBarrier.signal()
              if productionCommand == "pause-prepared" {
                try await Task.sleep(nanoseconds: 2_000_000_000)
                productionCommandEvents["beforeResumePosition"] = CMTimeGetSeconds(player.currentTime())
                productionCommandEvents["beforeResumeAttempts"] = host.dashRecoveryAttempts
                productionCommandEvents["itemUnchangedBeforeResume"] = player.currentItem === item
                try await host.play(command: .init(sessionId: session))
                productionCommandEvents["resumeCompleted"] = ProcessInfo.processInfo.systemUptime - productionEpoch
                productionCommandEvents["resumed"] = host.playbackIntent
              }
            } catch { productionCommandEvents["failed"] = true }
            do { try JSONSerialization.data(withJSONObject: productionCommandEvents, options: [.sortedKeys])
              .write(to: directory.appendingPathComponent("production-command-events.json"), options: .atomic) }
            catch { productionPolicyWriteFailed = true }
          }
        }
        _ = productionBarrier.wait(timeout: .now() + 3)
      }
    }
    if publicPolicyCycle || publicPolicyRace || productionRecovery {
      let host = YlApplePlayerHost(playerId: 991, suffix: "abr-public-policy",
        options: .init(decoderPolicy: .systemDefault, audioPolicy: .appManaged, positionUpdateIntervalMs: 100),
        services: .init(platform: .current, textureOutput: output,
          makeDisplayDriver: { tick = $0; return AppleTestDisplay() }), callbacks: publicCallbacks, avPlayer: player, automaticDashRecoveryEnabled: productionRecovery,
        afterDashRecoveryPreparation: productionPreparedCallback,
        makeAvPlayerVideoOutput: { AbrTimestampVideoOutput(attributes: $0, times: presentationTimes) })
      publicHost = host
      if productionRecovery {
        host.onDashRecoveryEvent = { event in productionObservedEvents.append(productionEvent(event)) }
        host.onDashRecoveryDecision = { [weak host] decision in
          var row = decision
          row["sessionId"] = publicSessionId ?? ""
          for key in ["elapsed", "pendingDue", "lastReservation", "lastInstallation", "highFrameStart"] {
            if let value = row[key] as? Double { row[key] = value - productionEpoch }
          }
          do { try productionPolicyFile?.write(contentsOf: JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]) + Data([10])) }
          catch { productionPolicyWriteFailed = true }
          if productionCommand == "pause-resume", productionCommandTask == nil,
            decision["reason"] as? String == "reserved", decision["attempts"] as? Int == 1 {
            productionCommandTask = Task { @MainActor [weak host] in
              do {
                let host = try XCTUnwrap(host), sessionId = try XCTUnwrap(publicSessionId)
                let item = player.currentItem
                productionCommandEvents = ["sessionId": sessionId, "reservationAttempts": host.dashRecoveryAttempts,
                  "pauseStarted": ProcessInfo.processInfo.systemUptime - productionEpoch]
                try host.pause(command: .init(sessionId: sessionId))
                productionCommandEvents["pauseAcknowledged"] = !host.playbackIntent && player.rate == 0
                productionCommandEvents["pausePosition"] = CMTimeGetSeconds(player.currentTime())
                try await Task.sleep(nanoseconds: 2_000_000_000)
                productionCommandEvents["beforeResumePosition"] = CMTimeGetSeconds(player.currentTime())
                productionCommandEvents["beforeResumeAttempts"] = host.dashRecoveryAttempts
                productionCommandEvents["itemUnchangedBeforeResume"] = player.currentItem === item
                productionCommandEvents["installedBeforeResume"] = host.dashRecoveryEvents.contains { $0["outcome"] as? String == "installed" }
                try await host.play(command: .init(sessionId: sessionId))
                productionCommandEvents["resumed"] = host.playbackIntent
                productionCommandEvents["resumeCompleted"] = ProcessInfo.processInfo.systemUptime - productionEpoch
              } catch { productionCommandEvents["failed"] = true }
              do {
                try JSONSerialization.data(withJSONObject: productionCommandEvents, options: [.sortedKeys])
                  .write(to: directory.appendingPathComponent("production-command-events.json"), options: .atomic)
              } catch { productionPolicyWriteFailed = true }
            }
          }
        }
      }
      try host.attach()
      do {
        let loaded = try await host.load(request: AppleHostFixture.request("public-policy-cycle",
          url: url.absoluteString, format: .dash, autoplay: true))
        publicSessionId = loaded.sessionId
      } catch {
        let code = (error as? PigeonError)?.code ?? "unknown"
        NSLog("[YL-ABR] publicHostLoadFailure code=%@", code)
        try JSONSerialization.data(withJSONObject: ["stage": "load", "code": code], options: [.sortedKeys])
          .write(to: directory.appendingPathComponent("public-policy-failure.json"), options: .atomic)
        throw error
      }
    } else if direct {
      // System-only control: same owned media/timelines/constraints; bypass the
      // project's manifest loader, loopback media proxy and backend policies.
      let item = AVPlayerItem(url: url.deletingLastPathComponent().appendingPathComponent("direct-master.m3u8"))
      item.preferredForwardBufferDuration = 10
      item.preferredPeakBitRate = 0
      let pixels = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
      item.add(pixels); directOutput = pixels
      let ended = NotificationCenter.default.notifications(named: .AVPlayerItemDidPlayToEndTime, object: item)
      endTask = Task { @MainActor in
        for await _ in ended { directCompleted = true; break }
      }
      player.replaceCurrentItem(with: item); player.play()
    } else {
      let value = YlAvPlayerBackend(playerId: 991,
        services: .init(platform: .current, textureOutput: output,
          makeDisplayDriver: { tick = $0; return AppleTestDisplay() }),
        configuration: .init(map: ["audioPolicy": "appManaged"]), player: player,
        makePlayerItem: { asset in
          if let item = warmedItem, item.asset === asset {
            warmedItem = nil
            return item
          }
          return AVPlayerItem(asset: asset)
        },
        emit: {
          if case .state(let state) = $0.event { states = [state] }
          if case .failure(let error) = $0.event {
            backendFailure = error.code
            NSLog("[YL-ABR] backendFailure category=%@ code=%@", error.category, error.code)
          }
        })
      backend = value
      try value.stagePreparedHls(source: source, prepared: XCTUnwrap(prepared), resume: false)
      try value.activate(); try value.play()
    }
    _ = FileManager.default.createFile(atPath: directory.appendingPathComponent("rows.jsonl").path, contents: nil)
    let file = try FileHandle(forWritingTo: directory.appendingPathComponent("rows.jsonl"))
    defer { try? file.close() }
    let started = productionRecovery ? productionEpoch : ProcessInfo.processInfo.systemUptime
    #if os(iOS)
    let previousIdleTimer = UIApplication.shared.isIdleTimerDisabled
    UIApplication.shared.isIdleTimerDisabled = true
    defer { UIApplication.shared.isIdleTimerDisabled = previousIdleTimer }
    let notificationCenter = NotificationCenter.default
    let signalsURL = directory.appendingPathComponent("signals.jsonl")
    _ = FileManager.default.createFile(atPath: signalsURL.path, contents: nil)
    let signalsFile = try FileHandle(forWritingTo: signalsURL)
    defer { try? signalsFile.close() }
    var signalWriteFailed = false
    var signalTokens: [NSObjectProtocol] = []
    for (name, kind) in [(AVAudioSession.routeChangeNotification, "audioRoute"),
                         (AVAudioSession.interruptionNotification, "audioInterruption"),
                         (UIApplication.willResignActiveNotification, "willResignActive"),
                         (UIApplication.didBecomeActiveNotification, "didBecomeActive"),
                         (UIApplication.didEnterBackgroundNotification, "didEnterBackground"),
                         (UIApplication.willEnterForegroundNotification, "willEnterForeground")] {
      signalTokens.append(notificationCenter.addObserver(forName: name, object: nil, queue: .main) { notification in
        let reason = (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber)?.intValue ?? -1
        let interruption = (notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.intValue ?? -1
        let options = (notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? NSNumber)?.intValue ?? -1
        NSLog("[YL-ABR] elapsed=%.6f signal=%@ reason=%ld interruption=%ld options=%ld",
          ProcessInfo.processInfo.systemUptime - started, kind, reason, interruption, options)
        let row: [String: Any] = ["elapsed": ProcessInfo.processInfo.systemUptime - started,
          "signal": kind, "reason": reason, "interruption": interruption, "options": options,
          "applicationState": UIApplication.shared.applicationState.rawValue]
        do { try signalsFile.write(contentsOf: JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]) + Data([10])) }
        catch { signalWriteFailed = true }
      })
    }
    defer { signalTokens.forEach(notificationCenter.removeObserver) }
    #endif
    let policyURL = directory.appendingPathComponent("policy-decisions.jsonl")
    var policyFile: FileHandle?
    if recoveryAction == "auto-reload" && !productionRecovery {
      _ = FileManager.default.createFile(atPath: policyURL.path, contents: nil)
      policyFile = try FileHandle(forWritingTo: policyURL)
    }
    defer { try? policyFile?.close() }
    var completed = false
    var frameCount = 0
    var frameGeneration = 0
    var frameItem = player.currentItem
    let frameURL = directory.appendingPathComponent("frame-samples.jsonl")
    _ = FileManager.default.createFile(atPath: frameURL.path, contents: nil)
    let frameFile = try FileHandle(forWritingTo: frameURL)
    defer { try? frameFile.close() }
    var frameWriteFailed = false
    let framePump = Task { @MainActor in
      while !Task.isCancelled {
        if player.currentItem !== frameItem { frameGeneration += 1; frameItem = player.currentItem }
        tick?() // displayLinkTick owns and consumes its retained raster buffer.
        var width = output.frames.last.map { CVPixelBufferGetWidth($0) } ?? 0
        var count = output.frames.count
        let framePresentationTimes: [Any] = output.frames.map {
          presentationTimes.take($0).map { $0 as Any } ?? NSNull()
        }
        output.frames.removeAll(keepingCapacity: true)
        if let pixels = directOutput, pixels.hasNewPixelBuffer(forItemTime: player.currentTime()),
           let buffer = pixels.copyPixelBuffer(forItemTime: player.currentTime(), itemTimeForDisplay: nil) {
          width = CVPixelBufferGetWidth(buffer); count += 1
        }
        frameCount += count
        let position = CMTimeGetSeconds(player.currentTime())
        let sample: [String: Any] = ["elapsed": ProcessInfo.processInfo.systemUptime - started,
          "generation": frameGeneration, "frames": count, "width": width, "textureClears": output.clears,
          "framePresentationTimes": framePresentationTimes,
          "position": position.isFinite ? position : 0, "rate": player.rate,
          "timeControlStatus": player.timeControlStatus.rawValue,
          "itemStatus": player.currentItem?.status.rawValue ?? -1,
          "resumeSeekPending": backend?.diagnosticResumeSeekPending ?? publicHost?.diagnosticResumeSeekPending ?? false]
        do { try frameFile.write(contentsOf: JSONSerialization.data(withJSONObject: sample, options: [.sortedKeys]) + Data([10])) }
        catch { frameWriteFailed = true; return }
        if let faultURL, let event = productionObservedEvents.last(where: { $0["outcome"] as? String == "installed" }),
          let evidence = faultGate.observe(elapsed: sample["elapsed"] as! Double, generation: frameGeneration,
            frames: count, width: width, position: position, rate: player.rate,
            itemStatus: player.currentItem?.status.rawValue ?? -1,
            seekPending: publicHost?.diagnosticResumeSeekPending ?? false,
            installedElapsed: event["elapsedAfter"] as? Double, attempts: publicHost?.dashRecoveryAttempts ?? 0) {
          faultTask = Task { @MainActor in
            faultReceipt = ["evidence": evidence, "status": 0]
            func persist() {
              do { try JSONSerialization.data(withJSONObject: faultReceipt!, options: [.sortedKeys])
                .write(to: directory.appendingPathComponent("fault-trigger.json"), options: .atomic) }
              catch { frameWriteFailed = true }
            }
            persist()
            do {
              var request = URLRequest(url: faultURL); request.httpMethod = "POST"
              request.setValue("application/json", forHTTPHeaderField: "Content-Type")
              request.httpBody = try JSONSerialization.data(withJSONObject: evidence, options: [.sortedKeys])
              let (data, response) = try await faultSession.data(for: request)
              faultReceipt?["status"] = (response as? HTTPURLResponse)?.statusCode ?? 0
              faultReceipt?["response"] = try JSONSerialization.jsonObject(with: data)
            } catch { faultReceipt?["errorCode"] = (error as NSError).code }
            persist()
          }
        }
        try? await Task.sleep(nanoseconds: 16_000_000)
      }
    }
    defer { framePump.cancel() }
    var clockAlignment: [String: Double]?
    var sawHigh = false
    var sawDownshift = false
    var recoveryAttempt: [String: Any]?
    var automaticPolicy = AbrDiagnosticRecoveryPolicy()
    var automaticEvents: [[String: Any]] = []
    var resumeTask: Task<Void, Never>?
    var publicResume: [String: Any]?
    defer { resumeTask?.cancel() }
    func currentCredentialContext() -> YlHlsCredentialContext? {
      ((player.currentItem?.asset as? AVURLAsset)?.resourceLoader.delegate as? YlHlsResourceLoader)?.credentialContext
    }
    func automaticSample() -> AbrDiagnosticRecoveryPolicy.Sample {
      let item = player.currentItem
      let position = CMTimeGetSeconds(player.currentTime())
      let logs = item?.accessLog()?.events ?? []
      let buffered = AbrDiagnosticRecoveryPolicy.contiguousAhead(position: position,
        ranges: (item?.loadedTimeRanges ?? []).map {
          (CMTimeGetSeconds($0.timeRangeValue.start), CMTimeGetSeconds(CMTimeRangeGetEnd($0.timeRangeValue)))
        })
      return .init(time: ProcessInfo.processInfo.systemUptime - started, generation: frameGeneration,
        allowed: (backend != nil || publicHost?.playbackIntent == true) && item?.status == .readyToPlay && player.rate > 0 &&
          AbrDiagnosticRecoveryEligibility.permitsPolicy(peakBitRate: item?.preferredPeakBitRate ?? -1,
            maximumResolution: item?.preferredMaximumResolution ?? CGSize(width: -1, height: -1),
            fixedTrackId: publicHost?.initialState.videoSelection?.fixedTrackId ?? backend?.videoSelection.fixedTrackId) && item?.isPlaybackLikelyToKeepUp == true,
        width: Int(item?.presentationSize.width ?? 0), position: position,
        remaining: Double(programmeSeconds) - position, bufferAhead: buffered,
        bytes: logs.reduce(0) { $0 + $1.numberOfBytesTransferred },
        transfer: logs.reduce(0) { $0 + $1.transferDuration },
        requests: logs.reduce(0) { $0 + $1.numberOfMediaRequests },
        overdue: logs.reduce(0) { $0 + $1.downloadOverdue },
        intentRevision: publicHost?.acknowledgedTransportRevision ?? 0,
        credentialRevision: currentCredentialContext()?.revision ?? 0)
    }
    // Keep collecting through the injected outage for the separate EOF observation.
    let observationSeconds: TimeInterval = env["YL_ABR_PROBE_STALL_EOF"] == "1" ? 165 : 140
    while ProcessInfo.processInfo.systemUptime - started < observationSeconds {
      let item = try XCTUnwrap(player.currentItem)
      if item.presentationSize.width == 640 { sawHigh = true }
      if sawHigh && item.presentationSize.width == 320 { sawDownshift = true }
      func finite(_ value: Double) -> Any { value.isFinite ? value as Any : NSNull() }
      if clockAlignment == nil, item.presentationSize.width > 0 {
        var request = URLRequest(url: url); request.httpMethod = "HEAD"
        let before = (ProcessInfo.processInfo.systemUptime - started) * 1_000_000
        let (_, response) = try await URLSession.shared.data(for: request)
        let after = (ProcessInfo.processInfo.systemUptime - started) * 1_000_000
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        XCTAssertEqual(http.value(forHTTPHeaderField: "X-Yl-Run-Id"), "abr-accesslog")
        XCTAssertEqual(http.value(forHTTPHeaderField: "X-Yl-Profile-Sha256"), env["YL_ABR_PROBE_PROFILE_SHA256"])
        let server = try XCTUnwrap(Double(http.value(forHTTPHeaderField: "X-Yl-Elapsed-Us") ?? ""))
        clockAlignment = ["beforeUs": before, "afterUs": after, "serverUs": server]
      }
      let errors: [[String: Any]] = (item.errorLog()?.events ?? []).suffix(32).map {
        let comment = String(($0.errorComment ?? "").prefix(512)).replacingOccurrences(
          of: #"[A-Za-z][A-Za-z0-9+.-]*://[^\s]+"#, with: "<url>", options: .regularExpression)
        return ["domain": $0.errorDomain, "code": $0.errorStatusCode, "comment": comment]
      }
      let logs: [[String: Any]] = (item.accessLog()?.events ?? []).map {
        ["observedBitrate": finite($0.observedBitrate), "indicatedBitrate": finite($0.indicatedBitrate),
         "switchBitrate": finite($0.switchBitrate), "transferDuration": finite($0.transferDuration),
         "bytes": $0.numberOfBytesTransferred, "requests": $0.numberOfMediaRequests,
         "segmentsDuration": finite($0.segmentsDownloadedDuration), "stalls": $0.numberOfStalls, "downloadOverdue": $0.downloadOverdue]
      }
      let publicState = publicHost?.initialState
      let fixedTrackId = publicState?.videoSelection?.fixedTrackId ?? backend?.videoSelection.fixedTrackId
      let reachedEnd = publicState.map { $0.status == .completed } ?? (direct ? directCompleted : states.last?.status == "completed")
      let row: [String: Any] = ["elapsed": ProcessInfo.processInfo.systemUptime - started,
        "position": finite(CMTimeGetSeconds(player.currentTime())), "rate": player.rate,
        "status": item.status.rawValue, "width": item.presentationSize.width,
        "height": item.presentationSize.height, "peak": item.preferredPeakBitRate,
        "maximumWidth": item.preferredMaximumResolution.width,
        "maximumHeight": item.preferredMaximumResolution.height,
        "fixedTrackId": fixedTrackId as Any? ?? NSNull(),
        "unconstrainedPolicy": AbrDiagnosticRecoveryEligibility.permitsPolicy(
          peakBitRate: item.preferredPeakBitRate, maximumResolution: item.preferredMaximumResolution,
          fixedTrackId: fixedTrackId),
        "forwardBuffer": item.preferredForwardBufferDuration, "logs": logs,
        "errors": errors, "errorLogEventCount": item.errorLog()?.events.count ?? 0,
        "bufferEmpty": item.isPlaybackBufferEmpty, "bufferFull": item.isPlaybackBufferFull,
        "likelyToKeepUp": item.isPlaybackLikelyToKeepUp, "timeControlStatus": player.timeControlStatus.rawValue,
        "loadedRanges": item.loadedTimeRanges.map { ["start": finite(CMTimeGetSeconds($0.timeRangeValue.start)), "duration": finite(CMTimeGetSeconds($0.timeRangeValue.duration))] },
        "clockAlignment": clockAlignment as Any? ?? NSNull(), "startupDelayMs": startupDelayMs,
        "publicPolicyCycle": publicPolicyCycle, "publicPolicyRace": publicPolicyRace, "policyPhase": policyPhase,
        "publicIntentRevision": publicHost?.acknowledgedTransportRevision as Any? ?? NSNull(),
        "publicPlaybackIntent": publicHost?.playbackIntent as Any? ?? NSNull(),
        "publicResume": publicResume as Any? ?? NSNull(),
        "sessionId": publicHost?.sessionId as Any? ?? NSNull(),
        "acceptedMaximumWidth": publicHost?.acceptedVideoConstraints.maxWidth as Any? ?? NSNull(),
        "acceptedMaximumHeight": publicHost?.acceptedVideoConstraints.maxHeight as Any? ?? NSNull(),
        "acceptedMaximumBitrate": publicHost?.acceptedVideoConstraints.maxBitrate as Any? ?? NSNull(),
        "hostStatus": publicState.map { String(describing: $0.status) } as Any? ?? NSNull(),
        "hostFailureCount": publicCallbacks.failures.count,
        "candidatePreparation": candidatePreparation,
        "recoveryAction": recoveryAction, "recoveryAttempt": recoveryAttempt as Any? ?? NSNull(),
        "frameSamplingVersion": 2, "automaticAttempts": productionRecovery ? (publicHost?.dashRecoveryAttempts ?? 0) : automaticPolicy.attempts,
        "automaticEvents": productionRecovery ? (publicHost?.dashRecoveryEvents.map(productionEvent) ?? []) : automaticEvents,
        "productionRecovery": productionRecovery, "productionCommand": productionCommand,
        "productionCommandEvents": productionCommandEvents,
        "autoScenario": autoScenario, "textureClears": output.clears, "captureDeviceKind": captureDeviceKind,
        "proxyRequestSamplingVersion": 7, "proxySamplingVersion": 1, "proxy": backend?.diagnosticProxySnapshot ?? publicHost?.diagnosticProxySnapshot ?? [:],
        "sampleUptime": ProcessInfo.processInfo.systemUptime,
        "policySamplingVersion": productionRecovery ? 3 : 2, "backendStatus": states.last?.status as Any? ?? NSNull(),
        "backendFailureCode": backendFailure as Any? ?? NSNull(),
        "completed": reachedEnd, "framesPublished": frameCount,
        "transport": direct ? "direct-hls-control" : "managed-dash", "programmeDurationSeconds": programmeSeconds]
      try file.write(contentsOf: JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]) + Data([10]))
      if reachedEnd { completed = true; break }
      if publicPolicyCycle, let host = publicHost, let sessionId = publicSessionId {
        let schedule: [(String, Double)] = [("caps", 8), ("clear-caps", 24), ("fixed", 50), ("restore-auto", 70)]
        let index = publicPolicyEvents.count
        if index < schedule.count, ProcessInfo.processInfo.systemUptime - started >= schedule[index].1 {
          let phase = schedule[index].0
          var event: [String: Any] = ["phase": phase, "elapsed": ProcessInfo.processInfo.systemUptime - started,
            "applied": false, "sessionId": sessionId]
          let beforeItem = player.currentItem
          publicPolicyEvents.append(event)
          let eventsURL = directory.appendingPathComponent("public-policy-events.json")
          func writeEvents() throws {
            try JSONSerialization.data(withJSONObject: publicPolicyEvents, options: [.sortedKeys]).write(to: eventsURL, options: .atomic)
          }
          try writeEvents()
          do {
            if phase == "caps" || phase == "clear-caps" {
              try await host.setVideoConstraints(command: .init(sessionId: sessionId,
                constraints: .init(maxWidth: phase == "caps" ? 320 : nil)))
            } else {
              let id = phase == "fixed" ? "dash-video-w320-h180-b350000" : nil
              try await host.selectVideoTrack(command: .init(sessionId: sessionId, trackId: id))
            }
            event["applied"] = true
            event["itemChanged"] = player.currentItem !== beforeItem
            event["sessionId"] = host.sessionId
            event["elapsedAfter"] = ProcessInfo.processInfo.systemUptime - started
            policyPhase = phase
          } catch {
            event["elapsedAfter"] = ProcessInfo.processInfo.systemUptime - started
            publicPolicyEvents[index] = event; try writeEvents(); throw error
          }
          publicPolicyEvents[index] = event; try writeEvents()
        }
      }
      XCTAssertNotEqual(item.status, .failed)
      if item.status == .failed { break }
      // Explicit experiment only: never install a wall-clock/error-code retry
      // in production. Preserve pre-operation rows even if preparation fails.
      if ["seek-current", "reload-source"].contains(recoveryAction), recoveryAttempt == nil, sawDownshift,
         item.presentationSize.width == 320,
         ProcessInfo.processInfo.systemUptime - started >= 35,
         item.errorLog()?.events.contains(where: { $0.errorDomain == "CoreMediaErrorDomain" && $0.errorStatusCode == -12889 }) == true {
        let before = CMTimeGetSeconds(player.currentTime())
        var attempt: [String: Any] = ["action": recoveryAction,
          "elapsed": ProcessInfo.processInfo.systemUptime - started,
          "positionBefore": before, "completed": false, "itemChanged": false]
        // Write before awaiting so failures cannot erase the attempted action.
        try JSONSerialization.data(withJSONObject: attempt, options: [.sortedKeys])
          .write(to: directory.appendingPathComponent("recovery-attempt.json"), options: .atomic)
        if recoveryAction == "seek-current" {
          let finished = await player.seek(to: player.currentTime(), toleranceBefore: .zero, toleranceAfter: .zero)
          attempt["completed"] = finished
          attempt["itemChanged"] = player.currentItem !== item
        } else {
          let credentials = try XCTUnwrap(currentCredentialContext())
          let replacement = try await Task.detached {
            try AbrDiagnosticCandidatePreparation.prepareReplacement(originURL: url,
              headers: source.headers, credentials: source.credentials, credentialContext: credentials)
          }.value
          try XCTUnwrap(backend).replaceActiveDash(source: source, prepared: replacement)
          attempt["completed"] = true // installation only; landing/output checked in later rows
          attempt["itemChanged"] = player.currentItem !== item
        }
        attempt["elapsedAfter"] = ProcessInfo.processInfo.systemUptime - started
        attempt["positionAfterCall"] = finite(CMTimeGetSeconds(player.currentTime()))
        recoveryAttempt = attempt
        try JSONSerialization.data(withJSONObject: attempt, options: [.sortedKeys])
          .write(to: directory.appendingPathComponent("recovery-attempt.json"), options: .atomic)
      }
      var recoveryTicket: AbrDiagnosticRecoveryPolicy.Ticket?
      if let policyFile {
        recoveryTicket = automaticPolicy.observe(automaticSample())
        try policyFile.write(contentsOf: JSONSerialization.data(withJSONObject: automaticPolicy.decision, options: [.sortedKeys]) + Data([10]))
      }
      if let ticket = recoveryTicket {
        let before = automaticSample()
        var event: [String: Any] = ["attempt": ticket.attempt, "elapsed": before.time,
          "due": ticket.due, "generation": ticket.generation, "ticketIntentRevision": ticket.intentRevision, "ticketCredentialRevision": ticket.credentialRevision, "positionBefore": before.position,
          "outcome": "preparing", "textureClearsBefore": output.clears]
        automaticEvents.append(event)
        let eventsURL = directory.appendingPathComponent("automatic-events.json")
        try JSONSerialization.data(withJSONObject: automaticEvents, options: [.sortedKeys]).write(to: eventsURL, options: .atomic)
        if autoScenario == "pause-first", ticket.attempt == 1 {
          try backend?.pause()
          automaticPolicy.invalidateIntent() // Resume cannot revive this ticket.
          resumeTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: 2_000_000_000); try backend?.play() }
            catch { /* Cancellation never restarts disposed output. */ }
          }
        }
        do {
          let credentials = try XCTUnwrap(currentCredentialContext())
          let replacement = try await Task.detached {
            try AbrDiagnosticCandidatePreparation.prepareReplacement(originURL: url,
              headers: source.headers, credentials: source.credentials, credentialContext: credentials)
          }.value
          event["manifestPreparedElapsed"] = ProcessInfo.processInfo.systemUptime - started
          var policyCandidate: YlPreparedHlsAsset?
          var policyFixedId: String?
          defer { policyCandidate?.discard() } // Transferred loader ownership is not cancelled.
          if !publicPolicyRace, ["caps-during-preparation", "fixed-during-preparation"].contains(autoScenario), ticket.attempt == 1 {
            let snapshot = try XCTUnwrap(replacement.loader.dashSnapshot)
            if autoScenario == "fixed-during-preparation" {
              policyFixedId = try XCTUnwrap(replacement.loader.videoCatalog?.tracks(
                at: Int64(CMTimeGetSeconds(player.currentTime()) * 1_000_000)).first { $0.width == 320 }?.id)
            }
            let fixedId = policyFixedId
            let constraints: YlAppleVideoConstraints = autoScenario == "caps-during-preparation"
              ? .init(maxWidth: 320, maxHeight: nil, maxBitrate: nil) : .unconstrained
            let context = replacement.loader.credentialContext
            policyCandidate = try await Task.detached {
              try YlPreparedHlsAsset(originURL: url, isDash: true, videoConstraints: constraints,
                fixedTrackId: fixedId, headers: [:], configuration: .init(map: [:]),
                cancellationToken: .init(), dashSnapshot: snapshot, credentialContext: context)
            }.value
            event["policyCandidatePreparedElapsed"] = ProcessInfo.processInfo.systemUptime - started
          }
          var preparationSucceeded = true
          var freshPreparedItem: AVPlayerItem?
          defer { warmedItem = nil }
          if candidatePreparation == "asset-metadata" {
            // An already invalidated ticket must not start speculative loading.
            if automaticPolicy.authorizes(ticket, automaticSample()) && player.currentItem === item {
              let warmupStarted = ProcessInfo.processInfo.systemUptime
              event["warmupStartedElapsed"] = warmupStarted - started
              event["warmupProxyBefore"] = replacement.loader.diagnosticProxySnapshot
              event["warmupFramesBefore"] = frameCount
              event["warmupPositionBefore"] = finite(CMTimeGetSeconds(player.currentTime()))
              let outcome = await AbrDiagnosticCandidatePreparation.loadMetadata(replacement.asset,
                deadlineUptime: min(warmupStarted + 2, started + ticket.due + 5),
                allowed: { automaticPolicy.authorizes(ticket, automaticSample()) && player.currentItem === item },
                onStarted: {
                  if autoScenario == "pause-during-metadata", ticket.attempt == 1 {
                    automaticPolicy.invalidateIntent()
                    do {
                      try XCTUnwrap(backend).pause()
                      event["metadataPauseApplied"] = true
                      event["metadataPauseElapsed"] = ProcessInfo.processInfo.systemUptime - started
                      resumeTask = Task { @MainActor in
                        do { try await Task.sleep(nanoseconds: 2_000_000_000); try backend?.play() }
                        catch { /* Cancellation cannot resume disposed output. */ }
                      }
                    } catch { event["metadataPauseApplied"] = false }
                  }
                }, cancelPending: { replacement.discard() })
              event["warmupOutcome"] = outcome
              event["warmupCompletedElapsed"] = ProcessInfo.processInfo.systemUptime - started
              event["warmupProxyAfter"] = replacement.loader.diagnosticProxySnapshot
              event["warmupFramesAfter"] = frameCount
              event["warmupPositionAfter"] = finite(CMTimeGetSeconds(player.currentTime()))
              event["warmupOldItemRetained"] = player.currentItem === item
              preparationSucceeded = outcome == "loaded"
            } else { event["warmupOutcome"] = "skippedIneligible" }
          }
          if candidatePreparation == "asset-preroll" {
            let warmupStarted = ProcessInfo.processInfo.systemUptime
            event["warmupStartedElapsed"] = warmupStarted - started
            event["warmupProxyBefore"] = replacement.loader.diagnosticProxySnapshot
            event["warmupFramesBefore"] = frameCount
            event["warmupPositionBefore"] = finite(CMTimeGetSeconds(player.currentTime()))
            event["preparationPauseApplied"] = false
            let warmupDeadline = min(warmupStarted + 2, started + ticket.due + 5)
            event["warmupDeadlineElapsed"] = warmupDeadline - started
            let prepared = await AbrDiagnosticPreroll.prepare(replacement.asset, position: player.currentTime(),
              deadlineUptime: warmupDeadline,
              allowed: { automaticPolicy.authorizes(ticket, automaticSample()) && player.currentItem === item },
              onReady: {
                if publicPolicyRace, ticket.attempt == 1 {
                  event["publicCommandReady"] = true
                  event["publicCommandManuallyInvalidated"] = false
                  event["publicCommandStartedElapsed"] = ProcessInfo.processInfo.systemUptime - started
                  event["publicCommandApplied"] = false
                  do {
                    let host = try XCTUnwrap(publicHost), sessionId = try XCTUnwrap(publicSessionId)
                    event["publicCommandIntentBefore"] = host.acknowledgedTransportRevision
                    let commandPosition = CMTimeGetSeconds(player.currentTime())
                    event["publicCommandPositionBefore"] = finite(commandPosition)
                    if autoScenario == "pause-during-preparation" {
                      try host.pause(command: .init(sessionId: sessionId))
                      event["publicPausePosition"] = finite(CMTimeGetSeconds(player.currentTime()))
                      let pausedElapsed = ProcessInfo.processInfo.systemUptime - started
                      resumeTask = Task { @MainActor in
                        do {
                          try await Task.sleep(nanoseconds: 2_000_000_000)
                          let begin = ProcessInfo.processInfo.systemUptime - started
                          try await host.play(command: .init(sessionId: sessionId))
                          publicResume = ["applied": true, "startedElapsed": begin,
                            "completedElapsed": ProcessInfo.processInfo.systemUptime - started,
                            "pausedElapsed": pausedElapsed, "sessionId": host.sessionId as Any? ?? NSNull(),
                            "itemUnchanged": player.currentItem === item,
                            "oldTicketAuthorized": automaticPolicy.authorizes(ticket, automaticSample())]
                        } catch { publicResume = ["applied": false] }
                      }
                    } else if autoScenario == "seek-during-preparation" {
                      let target = Int64(commandPosition * 1000) + 1000
                      event["publicSeekTargetMs"] = target
                      try host.seekTo(command: .init(sessionId: sessionId, positionMs: target))
                    } else if autoScenario == "caps-during-preparation" {
                      try await host.setVideoConstraints(command: .init(sessionId: sessionId,
                        constraints: .init(maxWidth: 320)))
                    } else {
                      try await host.selectVideoTrack(command: .init(sessionId: sessionId,
                        trackId: "dash-video-w320-h180-b350000"))
                    }
                    event["publicCommandIntentAfter"] = host.acknowledgedTransportRevision
                    event["publicCommandApplied"] = true
                    event["publicCommandSessionId"] = host.sessionId
                    event["publicCommandItemChanged"] = player.currentItem !== item
                  } catch { event["publicCommandApplied"] = false }
                  event["publicCommandCompletedElapsed"] = ProcessInfo.processInfo.systemUptime - started
                  // No invalidateIntent(): actual host policy/item identity must revoke eligibility.
                }
                if !publicPolicyRace, ["caps-during-preparation", "fixed-during-preparation"].contains(autoScenario), ticket.attempt == 1 {
                  automaticPolicy.invalidateIntent()
                  do {
                    let target = try XCTUnwrap(backend)
                    try target.replaceActiveDash(source: source, prepared: XCTUnwrap(policyCandidate),
                      selection: .init(fixedTrackId: policyFixedId, reason: "user"))
                    event["policyChangeApplied"] = true
                    event["policyChangeElapsed"] = ProcessInfo.processInfo.systemUptime - started
                    event["policyChangedItem"] = player.currentItem !== item
                    event["policyFixedTrackId"] = target.videoSelection.fixedTrackId as Any? ?? NSNull()
                    event["policyMaximumWidth"] = player.currentItem?.preferredMaximumResolution.width ?? -1
                    event["policyMaximumHeight"] = player.currentItem?.preferredMaximumResolution.height ?? -1
                  } catch { event["policyChangeApplied"] = false }
                }
                if !publicPolicyRace, autoScenario == "seek-during-preparation", ticket.attempt == 1 {
                  automaticPolicy.invalidateIntent()
                  let target = Int64(CMTimeGetSeconds(player.currentTime()) * 1_000) + 1_000
                  event["preparationSeekTargetMs"] = target
                  do {
                    try XCTUnwrap(backend).seek(toMs: target)
                    event["preparationSeekApplied"] = true
                    event["preparationSeekElapsed"] = ProcessInfo.processInfo.systemUptime - started
                  } catch { event["preparationSeekApplied"] = false }
                }
                if !publicPolicyRace, autoScenario == "pause-during-preparation", ticket.attempt == 1 {
                  try? backend?.pause(); automaticPolicy.invalidateIntent()
                  event["preparationPauseApplied"] = true
                  event["preparationPauseElapsed"] = ProcessInfo.processInfo.systemUptime - started
                  resumeTask = Task { @MainActor in
                    do { try await Task.sleep(nanoseconds: 2_000_000_000); try backend?.play() }
                    catch { /* Cancellation cannot resume disposed output. */ }
                  }
                }
              }, cancelPending: { replacement.discard() })
            event["warmupOutcome"] = prepared.outcome
            event["warmupStage"] = prepared.stage
            event["warmupDetached"] = prepared.detached
            event["warmupReusesPrerolledItem"] = prepared.reusesPrerolledItem
            event["warmupCompletedElapsed"] = ProcessInfo.processInfo.systemUptime - started
            event["warmupProxyAfter"] = replacement.loader.diagnosticProxySnapshot
            event["warmupFramesAfter"] = frameCount
            event["warmupPositionAfter"] = finite(CMTimeGetSeconds(player.currentTime()))
            event["warmupOldItemRetained"] = player.currentItem === item
            // Candidate cleanup is already recorded, even if a public command
            // is still finishing. Its late completion cannot change the outcome.
            await prepared.readyCommand?.value
            preparationSucceeded = prepared.outcome == "ready" && prepared.detached && !prepared.reusesPrerolledItem && prepared.item != nil
            freshPreparedItem = prepared.item
          }
          event["preparationCompletedElapsed"] = ProcessInfo.processInfo.systemUptime - started
          if !preparationSucceeded {
            replacement.discard(); event["outcome"] = "preparationFailed"
          } else if publicPolicyRace {
            replacement.asset.cancelLoading(); replacement.discard()
            event["outcome"] = "cancelled"
            event["publicUnexpectedInstallEligibility"] = automaticPolicy.authorizes(ticket, automaticSample()) && player.currentItem === item
          } else if automaticPolicy.authorizes(ticket, automaticSample()) && player.currentItem === item && currentCredentialContext() === credentials {
            // This owned backend has no reentrant credential callbacks. Both
            // DASH loaders have completed preflight; no network wait is allowed
            // in the synchronous replacement. Background strip linearizes
            // either before this fence (reject) or after installation.
            let committed = try credentials.withUnchangedRevision(ticket.credentialRevision) {
              warmedItem = freshPreparedItem
              try XCTUnwrap(backend).replaceActiveDash(source: source, prepared: replacement)
            }
            event["credentialCommitAccepted"] = committed
            if committed {
              if let freshPreparedItem { event["freshPreparedItemInstalled"] = player.currentItem === freshPreparedItem }
              event["outcome"] = "installed"; event["itemChanged"] = player.currentItem !== item
            } else {
              replacement.asset.cancelLoading(); replacement.discard(); event["outcome"] = "cancelled"
            }
          } else {
            replacement.asset.cancelLoading(); replacement.discard(); event["outcome"] = "cancelled"
          }
        } catch { event["outcome"] = "preparationFailed" } // bounded retry, original error rows retained
        event["elapsedAfter"] = ProcessInfo.processInfo.systemUptime - started
        event["textureClearsAfter"] = output.clears
        automaticEvents[automaticEvents.count - 1] = event
        automaticPolicy.finish(ticket)
        try JSONSerialization.data(withJSONObject: automaticEvents, options: [.sortedKeys]).write(to: eventsURL, options: .atomic)
      }
      try await Task.sleep(nanoseconds: 250_000_000)
    }
    XCTAssertTrue(completed)
    framePump.cancel(); await framePump.value
    XCTAssertFalse(frameWriteFailed)
    XCTAssertFalse(productionPolicyWriteFailed)
    if productionCommand.hasSuffix("-prepared") {
      XCTAssertEqual(productionCommandEvents["tokenCancelled"] as? Bool, true)
      XCTAssertNil(productionCommandEvents["failed"])
      XCTAssertEqual((productionCommandEvents["oldEvents"] as? [[String: Any]])?.first?["outcome"] as? String, "cancelled")
    }
    if productionCommand == "pause-resume" {
      XCTAssertEqual(productionCommandEvents["pauseAcknowledged"] as? Bool, true)
      XCTAssertEqual(productionCommandEvents["resumed"] as? Bool, true)
      XCTAssertEqual(publicHost?.dashRecoveryAttempts, 2)
    }
    #if os(iOS)
    XCTAssertFalse(signalWriteFailed)
    #endif
    XCTAssertGreaterThanOrEqual(CMTimeGetSeconds(player.currentTime()), Double(programmeSeconds) - 0.5)
    publicHost?.close(); backend?.dispose(); player.pause(); player.replaceCurrentItem(with: nil)
    XCTAssertNil(player.currentItem)
  }

  private let origin = URL(string: "https://origin.test/root/movie.mpd?token=private")!
  private var mpd: Data { Data("""
    <MPD type="static" mediaPresentationDuration="PT4S"><Period><AdaptationSet mimeType="video/mp4"><Representation id="v" bandwidth="1000" codecs="avc1.64001f" width="320" height="180"><SegmentTemplate initialization="init.mp4" media="seg-$Number$.m4s" duration="2"/></Representation></AdaptationSet></Period></MPD>
    """.utf8) }
  private func prepare(_ config: URLSessionConfiguration, token: YlOpenCancellationToken = .init(), context: YlHlsCredentialContext = .init(), headers: [String: String] = [:], readTimeoutMs: Int = 500, retention: YlManagedBufferLedger.OpaqueHlsRetention? = nil) throws -> YlPreparedHlsAsset {
    try YlPreparedHlsAsset(originURL: origin, isDash: true, headers: headers, configuration: .init(map: ["connectTimeoutMs": 500, "readTimeoutMs": readTimeoutMs]), cancellationToken: token, credentialContext: context, sessionConfiguration: config, opaqueRetention: retention)
  }
  private func read(_ loader: YlHlsResourceLoader, _ url: URL) -> DashLoadingRequest {
    let request = DashLoadingRequest(url)
    XCTAssertTrue(loader.startLoading(request)); XCTAssertEqual(request.finishCount, 1)
    return request
  }
  private func child(_ master: Data) throws -> URL {
    try XCTUnwrap(String(data: master, encoding: .utf8)?.split(separator: "\n").last.flatMap { URL(string: String($0)) })
  }

  private var indexedMPD: Data { Data("""
    <MPD type="static" mediaPresentationDuration="PT4S"><Period><AdaptationSet mimeType="video/mp4"><SegmentBase indexRange="826-905"><Initialization range="0-825"/></SegmentBase><Representation id="v" bandwidth="1000" codecs="avc1.42c01e" width="320" height="180"><BaseURL>indexed.mp4</BaseURL></Representation></AdaptationSet></Period></MPD>
    """.utf8) }
  private func indexBytes() throws -> Data {
    let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "dash-sidx-v0", withExtension: "mp4"))
    return try Data(contentsOf: url).subdata(in: 826..<906)
  }
  func testIndexedPreflightRequestsExactRangeAndSnapshotReprojectsWithoutNetwork() throws {
    let manifest = indexedMPD, bytes = try indexBytes()
    let config = DashLoaderProtocol.configuration { request in
      if request.request.url!.path.hasSuffix(".mpd") { request.respond(manifest) }
      else { request.respond(bytes, status: 206, headers: ["Content-Range": "bytes 826-905/103362", "Content-Length": "80"]) }
    }
    let prepared = try prepare(config)
    let loader = try prepared.takeLoader(); defer { loader.cancelAll() }
    XCTAssertEqual(DashLoaderProtocol.captured.count, 2)
    XCTAssertEqual(DashLoaderProtocol.captured.last?.value(forHTTPHeaderField: "Range"), "bytes=826-905")
    let master = read(loader, try loader.encodedAssetURL())
    let playlist = String(decoding: read(loader, try child(master.received)).received, as: UTF8.self)
    XCTAssertTrue(playlist.contains("13625@906"))
    XCTAssertTrue(playlist.contains("826@0"))
    let snapshot = try XCTUnwrap(loader.dashSnapshot)
    let replacement = try YlPreparedHlsAsset(originURL: origin, isDash: true,
      videoConstraints: .init(maxWidth: 320, maxHeight: 180, maxBitrate: 1000),
      headers: [:], configuration: .init(map: [:]), cancellationToken: .init(),
      dashSnapshot: snapshot, sessionConfiguration: config)
    let replacementLoader = try replacement.takeLoader(); defer { replacementLoader.cancelAll() }
    XCTAssertEqual(DashLoaderProtocol.captured.count, 2)
    XCTAssertEqual(replacementLoader.videoCatalog?.tracks(at: 0).count, 1)
  }
  func testIndexedPreflightRejectsWrongRangesWholeFilesAndTruncatedBodies() throws {
    let manifest = indexedMPD, bytes = try indexBytes()
    for (status, range, body) in [(200, "", bytes), (416, "", Data()),
      (206, "bytes 827-906/103362", bytes), (206, "bytes 826-904/103362", bytes),
      (206, "bytes 826-905/905", bytes), (206, "bytes 826-905/*", bytes),
      (206, "bytes 826-905/103362", Data(bytes.dropLast())),
      (206, "bytes 826-905/103362", bytes + Data([0]))] {
      let config = DashLoaderProtocol.configuration { request in
        if request.request.url!.path.hasSuffix(".mpd") { request.respond(manifest) }
        else { request.respond(body, status: status, headers: ["Content-Range": range]) }
      }
      XCTAssertThrowsError(try prepare(config)) { error in
        XCTAssertEqual((error as? NativePlayerError)?.code, status == 416 ? "network.http_status.416" : "network.range_invalid")
      }
    }
  }
  func testIndexedPreflightRejectsIndexOutsideResourceAndNonRandomAccess() throws {
    let manifest = indexedMPD, original = try indexBytes()
    for invalidSAP in [false, true] {
      var bytes = original
      if invalidSAP { bytes[40] = 0 } // first reference starts_with_SAP flag
      let config = DashLoaderProtocol.configuration { request in
        if request.request.url!.path.hasSuffix(".mpd") { request.respond(manifest) }
        else { request.respond(bytes, status: 206, headers: ["Content-Range": "bytes 826-905/\(invalidSAP ? 103362 : 1000)"]) }
      }
      XCTAssertThrowsError(try prepare(config)) { XCTAssertEqual(($0 as? NativePlayerError)?.code, "container.unsupported") }
    }
  }
  func testIndexedPreflightBudgetRejectsBeforeFetchingIndex() {
    let manifest = Data(String(decoding: indexedMPD, as: UTF8.self).replacingOccurrences(of: "826-905", with: "0-1048576").utf8)
    XCTAssertThrowsError(try prepare(DashLoaderProtocol.configuration { $0.respond(manifest) })) {
      XCTAssertEqual(($0 as? NativePlayerError)?.code, "resource.exhausted")
    }
    XCTAssertEqual(DashLoaderProtocol.captured.count, 1)
  }
  func testIndexedPreflightCancellationStopsPendingIndexAndCannotPublish() throws {
    let manifest = indexedMPD, token = YlOpenCancellationToken()
    let requested = expectation(description: "index requested")
    let finished = expectation(description: "preflight cancelled")
    let config = DashLoaderProtocol.configuration { request in
      if request.request.url!.path.hasSuffix(".mpd") { request.respond(manifest) }
      else { requested.fulfill() }
    }
    DispatchQueue.global().async {
      do { _ = try self.prepare(config, token: token); XCTFail("cancelled preflight published") }
      catch { XCTAssertEqual((error as? NativePlayerError)?.code, "network.cancelled") }
      finished.fulfill()
    }
    wait(for: [requested], timeout: 3)
    token.cancel()
    wait(for: [finished], timeout: 3)
  }

  func testIndexedRangeAtInt64EndRejectsWithoutArithmeticTrap() {
    let manifest = Data(String(decoding: indexedMPD, as: UTF8.self)
      .replacingOccurrences(of: "826-905", with: "9223372036854775807-9223372036854775807").utf8)
    let config = DashLoaderProtocol.configuration { request in
      if request.request.url!.path.hasSuffix(".mpd") { request.respond(manifest) }
      else { request.respond(Data([0]), status: 206,
        headers: ["Content-Range": "bytes 9223372036854775807-9223372036854775807/9223372036854775807"]) }
    }
    XCTAssertThrowsError(try prepare(config)) { XCTAssertEqual(($0 as? NativePlayerError)?.code, "network.range_invalid") }
  }

  func testIndexedRedirectCrossOriginReturnKeepsRangeAndStripsCredentials() throws {
    let bytes = try indexBytes(), manifest = indexedMPD
    let other = try DashHTTPServer(), server = try DashHTTPServer()
    defer { server.close(); other.close() }
    other.handler = { _ in (302, ["Location": server.url("/returned.mp4").absoluteString], Data()) }
    server.handler = { request in
      if request.path == "/movie.mpd" { return (200, [:], manifest) }
      if request.path == "/indexed.mp4" { return (302, ["Location": other.url("/hop").absoluteString], Data()) }
      return (206, ["Content-Range": "bytes 826-905/103362"], bytes)
    }
    let prepared = try YlPreparedHlsAsset(originURL: server.url("/movie.mpd"), isDash: true,
      headers: ["Authorization": "private", "Cookie": "private", "X-Client": "ordinary"],
      configuration: .init(map: [:]), cancellationToken: .init())
    defer { prepared.discard() }
    let returned = try XCTUnwrap(server.requests.first { $0.path == "/returned.mp4" })
    for request in [returned] + other.requests {
      XCTAssertNil(request.headers["authorization"]); XCTAssertNil(request.headers["cookie"])
      XCTAssertEqual(request.headers["range"], "bytes=826-905")
      XCTAssertEqual(request.headers["x-client"], "ordinary")
    }
    let master = read(prepared.loader, prepared.asset.url)
    let video = String(decoding: read(prepared.loader, try child(master.received)).received, as: UTF8.self)
    XCTAssertTrue(video.contains("credentialsStripped=1"))
  }
  func testIndexedRedirectLoopIsBounded() throws {
    let manifest = indexedMPD, server = try DashHTTPServer()
    defer { server.close() }
    server.handler = { request in
      request.path == "/movie.mpd" ? (200, [:], manifest)
        : (302, ["Location": server.url("/loop.mp4").absoluteString], Data())
    }
    XCTAssertThrowsError(try YlPreparedHlsAsset(originURL: server.url("/movie.mpd"), isDash: true,
      headers: [:], configuration: .init(map: ["maxRedirects": 2]), cancellationToken: .init())) {
      XCTAssertEqual(($0 as? NativePlayerError)?.code, "network.redirect_limit")
    }
    XCTAssertLessThanOrEqual(server.requests.count, 4)
  }

  private var twoQualityMPD: Data {
    let high = "<Representation id=\"high\" bandwidth=\"2000\" codecs=\"avc1.64001f\" width=\"640\" height=\"360\"><SegmentTemplate initialization=\"high-init.mp4\" media=\"high-$Number$.m4s\" duration=\"2\"/></Representation>"
    return Data(String(decoding: mpd, as: UTF8.self).replacingOccurrences(of: "</AdaptationSet>", with: high + "</AdaptationSet>").utf8)
  }

  private var changingCatalogMPD: Data {
    let one = String(data: mpd, encoding: .utf8)!
      .replacingOccurrences(of: "mediaPresentationDuration=\"PT4S\"", with: "mediaPresentationDuration=\"PT8S\"")
      .replacingOccurrences(of: "<Period>", with: "<Period duration=\"PT4S\">")
    let low = one.components(separatedBy: "<Period")[1].components(separatedBy: "</Period>")[0]
    return Data(one.replacingOccurrences(of: "width=\"320\" height=\"180\"", with: "width=\"640\" height=\"360\"")
      .replacingOccurrences(of: "</MPD>", with: "<Period" + low + "</Period></MPD>").utf8)
  }

  @MainActor
  func testCatalogFollowsMeasuredProgramTimeAndPeriodicPublication() throws {
    let data = changingCatalogMPD
    let prepared = try prepare(DashLoaderProtocol.configuration { $0.respond(data) })
    let player = DashCatalogClockPlayer()
    player.measuredTime = CMTime(value: 1_000_000, timescale: 1_000_000)
    var states: [YlNativeState] = [], trackEvents = 0
    let backend = YlAvPlayerBackend(playerId: 99,
      services: .init(platform: .current, textureOutput: AppleTestTexture(), makeDisplayDriver: { _ in AppleTestDisplay() }),
      configuration: .init(map: ["audioPolicy": "appManaged"]), player: player, emit: {
        if case .state(let state) = $0.event { states.append(state) }
        if case .tracksChanged = $0.event { trackEvents += 1 }
      })
    defer { backend.dispose() }
    try backend.stagePreparedHls(source: .init(uri: origin.absoluteString, kind: .network, formatHint: .dash), prepared: prepared, resume: false)
    try backend.activate()
    XCTAssertEqual(states.last?.videoTracks.map(\.id), ["dash-video-w640-h360-b1000"])
    XCTAssertEqual(states.last?.videoTracks.map(\.isSelected), [false])
    let loader = try XCTUnwrap((player.currentItem?.asset as? AVURLAsset)?.resourceLoader.delegate as? YlHlsResourceLoader)
    let master = read(loader, try loader.encodedAssetURL())
    _ = read(loader, try child(master.received)) // Reading all later segments cannot advance the catalog.
    backend.emitState()
    XCTAssertEqual(states.last?.videoTracks.first?.width, 640)
    let count = trackEvents
    player.tick?(.zero); player.tick?(.zero)
    XCTAssertEqual(trackEvents, count)
    player.measuredTime = CMTime(value: 5_000_000, timescale: 1_000_000)
    player.tick?(.zero)
    XCTAssertEqual(states.last?.positionMs, 5000)
    XCTAssertEqual(states.last?.videoTracks.map(\.id), ["dash-video-w320-h180-b1000"])
    XCTAssertEqual(trackEvents, count + 1)
  }

  func testCatalogLoaderSnapshotSurvivesCancellationWhilePrivateSnapshotClears() throws {
    let data = changingCatalogMPD
    let prepared = try prepare(DashLoaderProtocol.configuration { $0.respond(data) })
    let loader = try prepared.takeLoader()
    let snapshot = try XCTUnwrap(loader.videoCatalog)
    XCTAssertEqual(snapshot.tracks(at: 0).first?.width, 640)
    XCTAssertEqual(snapshot.tracks(at: 4_000_000).first?.width, 320)
    loader.cancelAll()
    XCTAssertNil(loader.videoCatalog)
    XCTAssertEqual(snapshot.tracks(at: 4_000_000).first?.width, 320)
  }

  @MainActor
  func testCatalogSeekUsesActualLandingAndRetiredCompletionCannotPublish() async throws {
    let data = changingCatalogMPD
    let prepared = try prepare(DashLoaderProtocol.configuration { $0.respond(data) })
    let player = DashCatalogClockPlayer()
    player.measuredTime = CMTime(value: 1, timescale: 1)
    var states: [YlNativeState] = []
    let backend = YlAvPlayerBackend(playerId: 99,
      services: .init(platform: .current, textureOutput: AppleTestTexture(), makeDisplayDriver: { _ in AppleTestDisplay() }),
      configuration: .init(map: ["audioPolicy": "appManaged"]), player: player,
      emit: { if case .state(let state) = $0.event { states.append(state) } })
    defer { backend.dispose() }
    try backend.stagePreparedHls(source: .init(uri: origin.absoluteString, kind: .network, formatHint: .dash), prepared: prepared, resume: false)
    try backend.activate(); try backend.pause()
    try backend.seek(toMs: 5000)
    backend.emitState()
    XCTAssertEqual(states.last?.positionMs, 1000)
    XCTAssertEqual(states.last?.videoTracks.first?.width, 640)
    player.measuredTime = CMTime(value: 5, timescale: 1)
    player.seekCompletion?(true)
    for _ in 0..<12 { await Task.yield() }
    XCTAssertEqual(states.last?.positionMs, 5000)
    XCTAssertEqual(states.last?.videoTracks.first?.width, 320)
    try backend.seek(toMs: 1000)
    let retired = player.seekCompletion
    backend.stop()
    XCTAssertEqual(states.last?.videoTracks.count, 0)
    retired?(true)
    for _ in 0..<12 { await Task.yield() }
    XCTAssertEqual(states.last?.videoTracks.count, 0)
    XCTAssertEqual(states.last?.status, "idle")
  }

  @MainActor
  func testCatalogMetadataIsolationOrdinarySourceAndSavedPositionRestoration() throws {
    let data = changingCatalogMPD
    let prepared = try prepare(DashLoaderProtocol.configuration { $0.respond(data) })
    let player = DashCatalogClockPlayer()
    player.measuredTime = CMTime(value: 5, timescale: 1)
    var states: [YlNativeState] = []
    let backend = YlAvPlayerBackend(playerId: 99,
      services: .init(platform: .current, textureOutput: AppleTestTexture(), makeDisplayDriver: { _ in AppleTestDisplay() }),
      configuration: .init(map: ["audioPolicy": "appManaged"]), player: player,
      emit: { if case .state(let state) = $0.event { states.append(state) } })
    defer { backend.dispose() }
    let source = YlAppleSourceDescriptor(uri: origin.absoluteString, kind: .network, formatHint: .dash)
    try backend.stagePreparedHls(source: source, prepared: prepared, resume: false)
    try backend.activate()
    let retiredItem = try XCTUnwrap(player.currentItem)
    let metadata = [YlNativeTrack(id: "video-0", kind: .video, width: 999, isSelected: true)]
    backend.applyMetadataVideoTracks(metadata, for: retiredItem); backend.emitState()
    XCTAssertEqual(states.last?.videoTracks.first?.id, "dash-video-w320-h180-b1000")
    backend.deactivate()
    player.measuredTime = .invalid
    backend.emitState()
    XCTAssertEqual(states.last?.positionMs, 5000)
    XCTAssertEqual(states.last?.videoTracks.first?.width, 320)
    let restored = try prepare(DashLoaderProtocol.configuration { $0.respond(data) })
    try backend.stagePreparedHls(source: source, prepared: restored, resume: true)
    try backend.activate()
    XCTAssertEqual(states.last?.videoTracks.first?.width, 320)
    XCTAssertEqual(states.last?.positionMs, 5000)
    try backend.open(.init(uri: "https://origin.test/new.mp4", kind: .network, formatHint: .mp4))
    backend.applyMetadataVideoTracks(metadata, for: retiredItem); backend.emitState()
    XCTAssertEqual(states.last?.videoTracks.count, 0)
    backend.applyMetadataVideoTracks(metadata, for: try XCTUnwrap(player.currentItem)); backend.emitState()
    XCTAssertEqual(states.last?.videoTracks.first?.id, "video-0")
    XCTAssertEqual(states.last?.videoTracks.first?.isSelected, true)
  }

  @MainActor
  func testCatalogBackendSubMillisecondBoundaryAndInvalidClockAreSafe() throws {
    let data = Data(String(data: changingCatalogMPD, encoding: .utf8)!
      .replacingOccurrences(of: "PT8S", with: "PT8.001S")
      .replacingOccurrences(of: "PT4S", with: "PT4.000500S")
      .replacingOccurrences(of: "duration=\"2\"", with: "timescale=\"1000000\" duration=\"4000500\"").utf8)
    let prepared = try prepare(DashLoaderProtocol.configuration { $0.respond(data) })
    let player = DashCatalogClockPlayer()
    player.measuredTime = CMTime(value: 4_000_499, timescale: 1_000_000)
    var states: [YlNativeState] = []
    let backend = YlAvPlayerBackend(playerId: 99,
      services: .init(platform: .current, textureOutput: AppleTestTexture(), makeDisplayDriver: { _ in AppleTestDisplay() }),
      configuration: .init(map: ["audioPolicy": "appManaged"]), player: player,
      emit: { if case .state(let state) = $0.event { states.append(state) } })
    defer { backend.dispose() }
    try backend.stagePreparedHls(source: .init(uri: origin.absoluteString, kind: .network, formatHint: .dash), prepared: prepared, resume: false)
    try backend.activate()
    XCTAssertEqual(states.last?.positionMs, 4000)
    XCTAssertEqual(states.last?.videoTracks.first?.width, 640)
    player.measuredTime = CMTime(value: 4_000_500, timescale: 1_000_000)
    player.tick?(.zero)
    XCTAssertEqual(states.last?.positionMs, 4000)
    XCTAssertEqual(states.last?.videoTracks.first?.width, 320)
    for time in [CMTime.invalid, .indefinite, .positiveInfinity, CMTime(value: -1, timescale: 1)] {
      player.measuredTime = time; backend.emitState()
      XCTAssertEqual(states.last?.positionMs, 0)
      XCTAssertEqual(states.last?.videoTracks.first?.width, 640)
    }
    player.measuredTime = CMTime(value: Int64.max, timescale: 1)
    backend.emitState() // Conversion overflow must never trap.
    XCTAssertGreaterThanOrEqual(states.last?.positionMs ?? -1, 0)
    player.measuredTime = CMTime(value: 4_000_500, timescale: 1_000_000)
    backend.deactivate(); backend.emitState()
    XCTAssertEqual(states.last?.positionMs, 4000)
    XCTAssertEqual(states.last?.videoTracks.first?.width, 320, "Saving time must retain the fractional-ms boundary")
  }

  @MainActor
  func testCatalogRetainedReplacementRestoreSeeksExactFractionalBoundary() throws {
    try assertCatalogRestoreLanding(retained: true)
  }

  @MainActor
  func testCatalogStagedLoaderRestoreSeeksExactFractionalBoundary() throws {
    try assertCatalogRestoreLanding(retained: false)
  }

  @MainActor
  private func assertCatalogRestoreLanding(retained: Bool) throws {
    let xml = String(data: mpd, encoding: .utf8)!
    let high = xml.replacingOccurrences(of: "mediaPresentationDuration=\"PT4S\"", with: "mediaPresentationDuration=\"PT8.001S\"")
      .replacingOccurrences(of: "<Period>", with: "<Period duration=\"PT6.500500S\">")
      .replacingOccurrences(of: "width=\"320\" height=\"180\"", with: "width=\"640\" height=\"360\"")
      .replacingOccurrences(of: "duration=\"2\"", with: "timescale=\"1000000\" duration=\"6500500\"")
    let low = xml.components(separatedBy: "<Period>")[1].components(separatedBy: "</Period>")[0]
      .replacingOccurrences(of: "duration=\"2\"", with: "timescale=\"1000000\" duration=\"1500500\"")
    let data = Data(high.replacingOccurrences(of: "</MPD>", with: "<Period duration=\"PT1.500500S\">" + low + "</Period></MPD>").utf8)
    let prepared = try prepare(DashLoaderProtocol.configuration { $0.respond(data) })
    let player = DashCatalogClockPlayer()
    let boundary = CMTime(value: 6_500_500, timescale: 1_000_000)
    player.measuredTime = boundary
    player.timelineDuration = CMTime(value: 8_001_000, timescale: 1_000_000)
    player.timelineRanges = [NSValue(timeRange: CMTimeRange(start: .zero, duration: player.timelineDuration!))]
    var states: [YlNativeState] = []
    let backend = YlAvPlayerBackend(playerId: 99,
      // The iOS compatibility route retains the installed asset for rollback.
      services: .init(platform: retained ? .ios : .current, textureOutput: AppleTestTexture(), makeDisplayDriver: { _ in AppleTestDisplay() }),
      configuration: .init(map: ["audioPolicy": "appManaged"]), player: player,
      emit: { if case .state(let state) = $0.event { states.append(state) } })
    defer { backend.dispose() }
    let source = YlAppleSourceDescriptor(uri: origin.absoluteString, kind: .network, formatHint: .dash)
    try backend.stagePreparedHls(source: source, prepared: prepared, resume: false)
    try backend.activate()
    let originalAsset = player.currentItem?.asset
    XCTAssertEqual(player.currentItem?.duration.isNumeric, true)
    XCTAssertEqual(player.currentItem?.seekableTimeRanges.count, 1)
    XCTAssertEqual(states.last?.videoTracks.first?.width, 320)
    if retained { backend.quiesceForReplacement() } else { backend.deactivate() }
    XCTAssertEqual(states.last?.positionMs, 6500)
    XCTAssertEqual(states.last?.videoTracks.first?.width, 320)
    if !retained {
      let restored = try prepare(DashLoaderProtocol.configuration { $0.respond(data) })
      try backend.stagePreparedHls(source: source, prepared: restored, resume: true)
    }
    player.measuredTime = .invalid
    player.requestedSeek = nil
    player.landOnSeek = true
    try backend.activate()
    XCTAssertEqual(player.currentItem?.asset === originalAsset, retained)
    let requested = try XCTUnwrap(player.requestedSeek)
    XCTAssertEqual(CMTimeCompare(requested, boundary), 0, "Restoration must not cross back into the previous Period")
    XCTAssertEqual(CMTimeCompare(player.measuredTime, boundary), 0)
    backend.emitState()
    XCTAssertEqual(states.last?.positionMs, 6500, "Public timeline remains milliseconds")
    XCTAssertEqual(states.last?.videoTracks.first?.id, "dash-video-w320-h180-b1000")
    XCTAssertEqual(states.last?.videoTracks.first?.isSelected, false)
  }

  @MainActor
  func testLiveEdgeRestorationPreservesExplicitAndIndefiniteLiveBehavior() throws {
    for explicitLive in [false, true] {
      let player = DashCatalogClockPlayer()
      player.measuredTime = CMTime(value: 6_500_500, timescale: 1_000_000)
      let end = CMTime(value: 8_001_000, timescale: 1_000_000)
      player.timelineDuration = explicitLive ? end : .indefinite
      player.timelineRanges = [NSValue(timeRange: CMTimeRange(start: .zero, duration: end))]
      let backend = YlAvPlayerBackend(playerId: 99,
        services: .init(platform: .current, textureOutput: AppleTestTexture(), makeDisplayDriver: { _ in AppleTestDisplay() }),
        configuration: .init(map: ["audioPolicy": "appManaged"]), player: player, emit: { _ in })
      defer { backend.dispose() }
      try backend.open(.init(uri: "https://origin.test/live.m3u8", kind: .network, formatHint: .hls,
        intent: explicitLive ? .live : .automatic))
      backend.deactivate()
      player.measuredTime = .invalid
      player.requestedSeek = nil
      player.landOnSeek = true
      try backend.activate()
      XCTAssertNil(player.requestedSeek, "Live near-edge restore must retain its deferred edge seek")
      try backend.seekToLiveEdge()
      XCTAssertEqual(CMTimeCompare(try XCTUnwrap(player.requestedSeek), end), 0)
      XCTAssertEqual(CMTimeCompare(player.measuredTime, end), 0)
    }
  }

  @MainActor
  func testLoadCapsDropActualOversizedBufferBeforeDirectReturnAndPublication() async throws {
    let data = mpd
    let prepared = try YlPreparedHlsAsset(originURL: origin, isDash: true,
      videoConstraints: .init(maxWidth: 320, maxHeight: 180, maxBitrate: nil), headers: [:],
      configuration: .init(map: [:]), cancellationToken: .init(),
      sessionConfiguration: DashLoaderProtocol.configuration { $0.respond(data) })
    let output = AppleTestTexture()
    let pixels = DashPixelOutput(width: 640, height: 360)
    var tick: (() -> Void)?
    var failures: [NativePlayerError] = [], firstFrames = 0
    let backend = YlAvPlayerBackend(playerId: 99,
      services: .init(platform: .current, textureOutput: output,
        makeDisplayDriver: { tick = $0; return AppleTestDisplay() }),
      configuration: .init(map: ["audioPolicy": "appManaged"]), makeVideoOutput: { _ in pixels }, emit: {
        if case .failure(let error) = $0.event { failures.append(error); XCTAssertTrue(Thread.isMainThread) }
        if case .firstFrame = $0.event { firstFrames += 1 }
      })
    defer { backend.dispose() }
    let source = YlAppleSourceDescriptor(uri: origin.absoluteString, kind: .network, formatHint: .dash)
    try backend.stagePreparedHls(source: source, prepared: prepared, resume: false)
    try backend.activate()
    XCTAssertNil(backend.copyPixelBuffer()?.takeRetainedValue())
    tick?()
    for _ in 0..<12 { await Task.yield() }
    XCTAssertEqual(output.frames.count, 0)
    XCTAssertEqual(firstFrames, 0)
    XCTAssertEqual(failures.map(\.code), ["decoder.quality_constraint_unsupported"])
    XCTAssertNil(backend.copyPixelBuffer()?.takeRetainedValue())
  }

  @MainActor func testConfirmedCapsFrameFailureCannotBecomeSilentAfterSeek() async throws {
    let player = DashCatalogClockPlayer(), pixels = DashPixelOutput(width: 640, height: 360)
    var failures: [String] = []
    let backend = YlAvPlayerBackend(playerId: 99,
      services: .init(platform: .current, textureOutput: AppleTestTexture(), makeDisplayDriver: { _ in AppleTestDisplay() }),
      configuration: .init(map: ["audioPolicy": "appManaged"]), player: player, makeVideoOutput: { _ in pixels }, emit: {
        if case .failure(let error) = $0.event { failures.append(error.code) }
      })
    defer { backend.dispose() }
    let data = mpd
    let prepared = try YlPreparedHlsAsset(originURL: origin, isDash: true,
      videoConstraints: .init(maxWidth: 320, maxHeight: 180, maxBitrate: nil), headers: [:],
      configuration: .init(map: [:]), cancellationToken: .init(), sessionConfiguration: DashLoaderProtocol.configuration { $0.respond(data) })
    try backend.stagePreparedHls(source: .init(uri: origin.absoluteString, kind: .network, formatHint: .dash), prepared: prepared, resume: false)
    try backend.activate()
    XCTAssertNil(backend.copyPixelBuffer()?.takeRetainedValue(), "Current caps violation is synchronously rejected and latched")
    try backend.seek(toMs: 1000)
    try XCTUnwrap(player.seekCompletion)(true)
    let drained = expectation(description: "confirmed terminal delivered")
    DispatchQueue.main.async { drained.fulfill() }; await fulfillment(of: [drained], timeout: 1)
    XCTAssertEqual(failures, ["decoder.quality_constraint_unsupported"], "Seek must not suppress a confirmed terminal latch and silently block output")
  }

  @MainActor func testSeekRevisionRejectsInFlightRasterCopyAndStaleFixedFailure() async throws {
    for fixed in [false, true] {
      let player = DashCatalogClockPlayer(), pixels = DashPixelOutput(width: fixed ? 640 : 320, height: fixed ? 360 : 180)
      var failures: [String] = []
      let backend = YlAvPlayerBackend(playerId: 99,
        services: .init(platform: .current, textureOutput: AppleTestTexture(), makeDisplayDriver: { _ in AppleTestDisplay() }),
        configuration: .init(map: ["audioPolicy": "appManaged"]), player: player, makeVideoOutput: { _ in pixels }, emit: {
          if case .failure(let error) = $0.event { failures.append(error.code) }
        })
      defer { backend.dispose() }
      let data = mpd
      try backend.stagePreparedHls(source: .init(uri: origin.absoluteString, kind: .network, formatHint: .dash),
        prepared: prepare(DashLoaderProtocol.configuration { $0.respond(data) }), resume: false)
      try backend.activate()
      if fixed {
        let track = try XCTUnwrap(backend.confirmedVideoTracks.first { $0.width == 320 })
        backend.acceptVideoSelection(.init(fixedTrackId: track.id, reason: "user"))
        // Commit a fixed landing before the background copy snapshots FramePolicy.
        try backend.seek(toMs: 0); try XCTUnwrap(player.seekCompletion)(true)
        let fixedReady = expectation(description: "fixed policy ready")
        DispatchQueue.main.async { fixedReady.fulfill() }; await fulfillment(of: [fixedReady], timeout: 1)
        XCTAssertEqual(backend.videoSelection.fixedTrackId, track.id)
      }
      let entered = expectation(description: "raster copy entered"), released = DispatchSemaphore(value: 0)
      defer { released.signal() }
      pixels.beforeCopy = { entered.fulfill(); XCTAssertEqual(released.wait(timeout: .now()+3), .success) }
      let copy = Task.detached { backend.copyPixelBuffer()?.takeRetainedValue() != nil }
      await fulfillment(of: [entered], timeout: 1)
      try backend.seek(toMs: 1000)
      player.measuredTime = CMTime(seconds: 1, preferredTimescale: 1000)
      try XCTUnwrap(player.seekCompletion)(true)
      let landed = expectation(description: "seek landed")
      DispatchQueue.main.async { landed.fulfill() }; await fulfillment(of: [landed], timeout: 1)
      released.signal()
      let copied = await copy.value
      XCTAssertFalse(copied, "Old raster copy cannot cross a complete seek transition")
      let drained = expectation(description: "old errors drained")
      DispatchQueue.main.async { drained.fulfill() }; await fulfillment(of: [drained], timeout: 1)
      XCTAssertFalse(failures.contains("decoder.quality_constraint_unsupported"), "A stale fixed buffer cannot terminate the new landing")
    }
  }

  @MainActor func testRetiredRecoveryLandingCannotFailLaterIntentOrLifecycle() async throws {
    for action in ["seek", "replacement", "stop", "deactivate", "dispose"] {
      let player = DashCatalogClockPlayer(), pixels = DashPixelOutput(width: 320, height: 180)
      var failures: [String] = []
      let backend = YlAvPlayerBackend(playerId: 99,
        services: .init(platform: .current, textureOutput: AppleTestTexture(), makeDisplayDriver: { _ in AppleTestDisplay() }),
        configuration: .init(map: ["audioPolicy": "appManaged"]), player: player, makeVideoOutput: { _ in pixels }, emit: {
          if case .failure(let error) = $0.event { failures.append(error.code) }
        })
      defer { backend.dispose() }
      let data = mpd, source = YlAppleSourceDescriptor(uri: origin.absoluteString, kind: .network, formatHint: .dash)
      let original = try prepare(DashLoaderProtocol.configuration { $0.respond(data) })
      let snapshot = try XCTUnwrap(original.loader.dashSnapshot)
      func candidate() throws -> YlPreparedHlsAsset {
        try YlPreparedHlsAsset(originURL: origin, isDash: true, headers: [:], configuration: .init(map: [:]),
          cancellationToken: .init(), dashSnapshot: snapshot)
      }
      try backend.stagePreparedHls(source: source, prepared: original, resume: false); try backend.activate()
      player.measuredTime = CMTime(seconds: 12, preferredTimescale: 1000)
      try backend.replaceActiveDash(source: source, prepared: candidate())
      let retired = try XCTUnwrap(player.seekCompletion)
      switch action {
      case "seek": try backend.seek(toMs: 20_000)
      case "replacement": try backend.replaceActiveDash(source: source, prepared: candidate())
      case "stop": backend.stop()
      case "deactivate": backend.deactivate()
      default: backend.dispose()
      }
      retired(false); retired(true)
      let drained = expectation(description: "retired landing " + action)
      DispatchQueue.main.async { drained.fulfill() }; await fulfillment(of: [drained], timeout: 1)
      XCTAssertTrue(failures.isEmpty, action)
      XCTAssertNil(backend.copyPixelBuffer()?.takeRetainedValue(), "Retired completion has no publication authority: " + action)
      if action == "seek" || action == "replacement" {
        player.measuredTime = try XCTUnwrap(player.requestedSeek)
        try XCTUnwrap(player.seekCompletion)(true)
        let landed = expectation(description: "current landing " + action)
        DispatchQueue.main.async { landed.fulfill() }; await fulfillment(of: [landed], timeout: 1)
        XCTAssertNotNil(backend.copyPixelBuffer()?.takeRetainedValue(), action)
        XCTAssertTrue(failures.isEmpty)
      }
    }
  }

  @MainActor func testRecoveryCommitRefusalKeepsOldOutputAndSecondAttemptBudget() async throws {
    let player = DashCatalogClockPlayer(), pixels = DashPixelOutput(width: 320, height: 180)
    let backend = YlAvPlayerBackend(playerId: 99,
      services: .init(platform: .current, textureOutput: AppleTestTexture(), makeDisplayDriver: { _ in AppleTestDisplay() }),
      configuration: .init(map: ["audioPolicy": "appManaged"]), player: player, makeVideoOutput: { _ in pixels }, emit: { _ in })
    defer { backend.dispose() }
    let data = mpd, source = YlAppleSourceDescriptor(uri: origin.absoluteString, kind: .network, formatHint: .dash)
    let original = try prepare(DashLoaderProtocol.configuration { $0.respond(data) })
    let snapshot = try XCTUnwrap(original.loader.dashSnapshot)
    func candidate() throws -> YlPreparedHlsAsset {
      try YlPreparedHlsAsset(originURL: origin, isDash: true, headers: [:], configuration: .init(map: [:]),
        cancellationToken: .init(), dashSnapshot: snapshot)
    }
    try backend.stagePreparedHls(source: source, prepared: original, resume: false); try backend.activate(); try backend.play()
    player.measuredTime = CMTime(seconds: 12, preferredTimescale: 1000)
    let oldItem = player.currentItem, oldGeneration = backend.dashRecoveryItemGeneration
    XCTAssertNotNil(backend.copyPixelBuffer()?.takeRetainedValue())
    let first = try candidate(), second = try candidate()
    var now = 0.0, deadlines: [() -> Void] = [], commits = 0, preparations = 0
    let controller = YlDashAutoRecoveryController(clock: { now }, schedule: { _, callback in deadlines.append(callback) })
    controller.useSource(.init(sessionId: "source", loadRequestId: "same"))
    let refused = expectation(description: "audio ownership refused commit")
    controller.onEvent = { _ in refused.fulfill() }
    backend.beforeAudioOutput = { throw NativePlayerError(category: "resource", code: "ios.audio_session_failed", message: "Controlled audio refusal") }
    func tick(_ time: Double, prepared: YlPreparedHlsAsset, held: (() -> Void)? = nil) {
      now = time
      controller.tick(productionSample(time, high: time == 0), prepare: { _ in
        preparations += 1; held?(); return .headeredHls(source: source, prepared: prepared)
      }, currentSample: { self.productionSample(now) }, commit: { candidate in
        commits += 1
        guard case let .headeredHls(_, prepared) = candidate else { throw YlOpenCancellationToken.cancellationError() }
        let before = backend.dashRecoveryItemGeneration
        try backend.replaceActiveDash(source: source, prepared: prepared)
        return ["itemChanged": before != backend.dashRecoveryItemGeneration]
      })
    }
    for t in [0.0, 1, 9, 17, 17.5] { tick(t, prepared: first) }
    await fulfillment(of: [refused], timeout: 3)
    XCTAssertTrue(player.currentItem === oldItem); XCTAssertEqual(backend.dashRecoveryItemGeneration, oldGeneration)
    XCTAssertEqual(CMTimeGetSeconds(player.currentTime()), 12)
    XCTAssertNotNil(backend.copyPixelBuffer()?.takeRetainedValue(), "Refused commit preserves usable old output")
    XCTAssertNil(first.loader.dashSnapshot, "Rejected candidate releases its loader")
    XCTAssertEqual(controller.events.first?["failureCode"] as? String, "ios.audio_session_failed")
    XCTAssertNotEqual(controller.events.first?["outcome"] as? String, "installed")
    XCTAssertEqual(controller.policy.attempts, 1); XCTAssertEqual(commits, 1)
    backend.beforeAudioOutput = {}
    let started = expectation(description: "second preparation held"), installed = expectation(description: "second installed")
    let release = DispatchSemaphore(value: 0); defer { release.signal() }
    controller.onEvent = { _ in installed.fulfill() }
    for t in [20.0, 28, 36, 44, 47, 47.99] { tick(t, prepared: second) }
    XCTAssertEqual(controller.policy.attempts, 2); XCTAssertEqual(preparations, 1)
    tick(48, prepared: second, held: { started.fulfill(); XCTAssertEqual(release.wait(timeout: .now()+3), .success) })
    await fulfillment(of: [started], timeout: 1)
    XCTAssertEqual(deadlines.count, 2); deadlines[0]()
    XCTAssertEqual(controller.events.count, 1, "Old deadline cannot cancel the second ticket")
    release.signal(); await fulfillment(of: [installed], timeout: 3)
    XCTAssertEqual(controller.events.last?["outcome"] as? String, "installed")
    XCTAssertEqual(controller.events.last?["due"] as? Double, 48)
    XCTAssertFalse(player.currentItem === oldItem); XCTAssertEqual(commits, 2)
    for t in 49...80 { tick(Double(t), prepared: second) }
    XCTAssertEqual(controller.policy.attempts, 2); XCTAssertEqual(preparations, 2)
    XCTAssertEqual(controller.events.count, 2, "Commit failure never refunds a reservation")
  }

  @MainActor func testRetiredSourceDeadlineCannotCancelFreshSourceRecovery() async throws {
    var now = 0.0, deadlines: [() -> Void] = [], commits = 0
    let controller = YlDashAutoRecoveryController(clock: { now }, schedule: { _, callback in deadlines.append(callback) })
    let source = YlAppleSourceDescriptor(uri: "https://owned.example/movie.mpd", kind: .network, formatHint: .dash)
    let oldStarted = expectation(description: "old preparation"), newStarted = expectation(description: "new preparation")
    let oldRelease = DispatchSemaphore(value: 0), newRelease = DispatchSemaphore(value: 0)
    defer { oldRelease.signal(); newRelease.signal() }
    func reserve(_ identity: String, started: XCTestExpectation, release: DispatchSemaphore) {
      controller.useSource(.init(sessionId: identity, loadRequestId: "reused"))
      for t in [0.0, 1, 9, 17, 17.5] {
        now = t
        controller.tick(productionSample(t, high: t == 0), prepare: { token in
          token.onCancel { release.signal() }; started.fulfill()
          XCTAssertEqual(release.wait(timeout: .now()+3), .success)
          return .avPlayer(source: source)
        }, currentSample: { self.productionSample(now) }, commit: { _ in commits += 1; return [:] })
      }
    }
    reserve("old", started: oldStarted, release: oldRelease)
    await fulfillment(of: [oldStarted], timeout: 1)
    reserve("new", started: newStarted, release: newRelease)
    await fulfillment(of: [newStarted], timeout: 1)
    XCTAssertTrue(controller.events.isEmpty); XCTAssertEqual(controller.policy.attempts, 1)
    XCTAssertEqual(deadlines.count, 2); deadlines[0]()
    XCTAssertTrue(controller.events.isEmpty, "Old source deadline cannot cancel a fresh source ticket")
    let installed = expectation(description: "fresh source installed")
    controller.onEvent = { _ in installed.fulfill() }; newRelease.signal()
    await fulfillment(of: [installed], timeout: 2)
    XCTAssertEqual(controller.events.count, 1); XCTAssertEqual(commits, 1)
    XCTAssertEqual(controller.events.first?["outcome"] as? String, "installed")
    XCTAssertEqual(controller.policy.attempts, 1)
  }

  @MainActor func testRecoveryLandingDeadlineOnlyCurrentOperationCanFail() async throws {
    for action in ["rebind", "success", "failure", "seek-success", "seek-timeout", "replacement", "stop", "deactivate", "dispose", "pause"] {
      let player = DashCatalogClockPlayer(), pixels = DashPixelOutput(width: 320, height: 180)
      var deadlines: [(Double, () -> Void)] = [], failures: [NativePlayerError] = [], reboundFailures: [NativePlayerError] = []
      let backend = YlAvPlayerBackend(playerId: 99,
        services: .init(platform: .current, textureOutput: AppleTestTexture(), makeDisplayDriver: { _ in AppleTestDisplay() }),
        configuration: .init(map: ["audioPolicy": "appManaged", "network": ["readTimeoutMs": 1234]]),
        player: player, makeVideoOutput: { _ in pixels }, scheduleRuntimeResumeTimeout: { deadlines.append(($0, $1)) }, emit: {
          if case .failure(let error) = $0.event { failures.append(error) }
        })
      defer { backend.dispose() }
      let data = mpd, source = YlAppleSourceDescriptor(uri: origin.absoluteString, kind: .network, formatHint: .dash)
      let original = try prepare(DashLoaderProtocol.configuration { $0.respond(data) })
      let snapshot = try XCTUnwrap(original.loader.dashSnapshot)
      func candidate() throws -> YlPreparedHlsAsset {
        try YlPreparedHlsAsset(originURL: origin, isDash: true, headers: [:], configuration: .init(map: [:]),
          cancellationToken: .init(), dashSnapshot: snapshot)
      }
      try backend.stagePreparedHls(source: source, prepared: original, resume: false); try backend.activate()
      player.measuredTime = CMTime(seconds: 12, preferredTimescale: 1000)
      try backend.replaceActiveDash(source: source, prepared: candidate())
      XCTAssertEqual(deadlines.count, 1); XCTAssertEqual(deadlines[0].0, 1.234)
      let firstCallback = try XCTUnwrap(player.seekCompletion)
      switch action {
      case "rebind": backend.bindCallbacks {
        if case .failure(let error) = $0.event { reboundFailures.append(error) }
      }
      case "success": firstCallback(true)
      case "failure": firstCallback(false)
      case "seek-success", "seek-timeout": try backend.seek(toMs: 20_000)
      case "replacement": try backend.replaceActiveDash(source: source, prepared: candidate())
      case "stop": backend.stop()
      case "deactivate": backend.deactivate()
      case "dispose": backend.dispose()
      default: try backend.pause()
      }
      let drained = expectation(description: "intent " + action)
      DispatchQueue.main.async { drained.fulfill() }; await fulfillment(of: [drained], timeout: 1)
      deadlines[0].1()
      if action == "rebind" {
        XCTAssertEqual(deadlines.count, 1, "Rebinding cannot extend the original deadline")
        XCTAssertEqual(reboundFailures.map(\.code), ["source.seek_failed"])
        XCTAssertTrue(failures.isEmpty, "Retired subscribers do not receive the current failure")
        deadlines[0].1(); XCTAssertEqual(reboundFailures.count, 1)
      }
      XCTAssertEqual(failures.count, ["failure", "pause"].contains(action) ? 1 : 0, action)
      if action.hasPrefix("seek-") || action == "replacement" {
        XCTAssertEqual(deadlines.count, 2); XCTAssertEqual(deadlines[1].0, 1.234)
        XCTAssertTrue(backend.diagnosticResumeSeekPending)
        XCTAssertNil(backend.copyPixelBuffer()?.takeRetainedValue())
        if action == "seek-success" {
          player.measuredTime = try XCTUnwrap(player.requestedSeek)
          try XCTUnwrap(player.seekCompletion)(true)
          let landed = expectation(description: "latest landing")
          DispatchQueue.main.async { landed.fulfill() }; await fulfillment(of: [landed], timeout: 1)
        }
        deadlines[1].1()
        XCTAssertEqual(failures.count, action == "seek-success" ? 0 : 1)
      }
      for deadline in deadlines { deadline.1() }
      let shouldFail = ["failure", "pause", "seek-timeout", "replacement"].contains(action)
      XCTAssertEqual(failures.map(\.code), shouldFail ? ["source.seek_failed"] : [], action)
      if ["pause", "seek-timeout", "replacement"].contains(action) {
        XCTAssertEqual(failures.first?.diagnostic, "AVPlayer(phase=resumeSeek, timeoutMs=1234)")
      }
      if action == "success" || action == "seek-success" {
        XCTAssertNotNil(backend.copyPixelBuffer()?.takeRetainedValue())
      } else {
        XCTAssertNil(backend.copyPixelBuffer()?.takeRetainedValue())
      }
      XCTAssertFalse(backend.diagnosticResumeSeekPending)
    }
  }

  @MainActor func testRecoveryDeadlineUsesExistingConfigurationAndLeavesOrdinarySeekUnchanged() async throws {
    for configured in [0, 250, 15_000, 120_000] {
      let player = DashCatalogClockPlayer()
      var deadlines: [Double] = []
      let backend = YlAvPlayerBackend(playerId: 99,
        services: .init(platform: .current, textureOutput: AppleTestTexture(), makeDisplayDriver: { _ in AppleTestDisplay() }),
        configuration: .init(map: ["audioPolicy": "appManaged", "network": ["readTimeoutMs": configured]]),
        player: player, scheduleRuntimeResumeTimeout: { delay, _ in deadlines.append(delay) }, emit: { _ in })
      defer { backend.dispose() }
      let data = mpd, source = YlAppleSourceDescriptor(uri: origin.absoluteString, kind: .network, formatHint: .dash)
      let original = try prepare(DashLoaderProtocol.configuration { $0.respond(data) })
      let snapshot = try XCTUnwrap(original.loader.dashSnapshot)
      try backend.stagePreparedHls(source: source, prepared: original, resume: false); try backend.activate()
      try backend.seek(toMs: 12_000)
      XCTAssertTrue(deadlines.isEmpty, "Ordinary public seek gains no new deadline")
      let replacement = try YlPreparedHlsAsset(originURL: origin, isDash: true, headers: [:],
        configuration: .init(map: [:]), cancellationToken: .init(), dashSnapshot: snapshot)
      try backend.replaceActiveDash(source: source, prepared: replacement)
      XCTAssertEqual(deadlines, [Double(min(configured, 60_000)) / 1000])
    }
  }

  @MainActor func testMissingRecoveryLandingCallbackFailsWithinConfiguredReadTimeout() async throws {
    for scenario in ["paused", "playing", "seek-paused", "seek-playing"] {
      let publicSeek = scenario.hasPrefix("seek-")
      let player = DashCatalogClockPlayer(), pixels = DashPixelOutput(width: 320, height: 180)
      var failures: [NativePlayerError] = [], states: [YlNativeState] = []
      let backend = YlAvPlayerBackend(playerId: 99,
        services: .init(platform: .current, textureOutput: AppleTestTexture(), makeDisplayDriver: { _ in AppleTestDisplay() }),
        configuration: .init(map: ["audioPolicy": "appManaged", "network": ["readTimeoutMs": 100]]),
        player: player, makeVideoOutput: { _ in pixels }, emit: {
          if case .failure(let error) = $0.event { failures.append(error) }
          if case .state(let state) = $0.event { states.append(state) }
        })
      defer { backend.dispose() }
      let data = mpd, source = YlAppleSourceDescriptor(uri: origin.absoluteString, kind: .network, formatHint: .dash)
      let original = try prepare(DashLoaderProtocol.configuration { $0.respond(data) })
      let snapshot = try XCTUnwrap(original.loader.dashSnapshot)
      try backend.stagePreparedHls(source: source, prepared: original, resume: false); try backend.activate()
      if scenario.hasSuffix("playing") { try backend.play() }
      player.measuredTime = CMTime(seconds: 12, preferredTimescale: 1000)
      let replacement = try YlPreparedHlsAsset(originURL: origin, isDash: true, headers: [:],
        configuration: .init(map: [:]), cancellationToken: .init(), dashSnapshot: snapshot)
      try backend.replaceActiveDash(source: source, prepared: replacement)
      if publicSeek { try backend.seek(toMs: 20_000) }
      let withheld = try XCTUnwrap(player.seekCompletion)
      XCTAssertTrue(backend.diagnosticResumeSeekPending)
      try await Task.sleep(nanoseconds: 350_000_000)
      XCTAssertEqual(failures.map(\.code), ["source.seek_failed"], "A paused missing callback must not wait indefinitely")
      XCTAssertEqual(states.last?.status, "error")
      XCTAssertFalse(backend.diagnosticResumeSeekPending)
      XCTAssertNil(backend.copyPixelBuffer()?.takeRetainedValue())
      withheld(true)
      let drained = expectation(description: "late callback after timeout")
      DispatchQueue.main.async { drained.fulfill() }; await fulfillment(of: [drained], timeout: 1)
      XCTAssertEqual(failures.count, 1)
      XCTAssertNil(backend.copyPixelBuffer()?.takeRetainedValue(), "Late success cannot revive expired output")
    }
  }

  @MainActor func testAutomaticReplacementFailedLandingCannotPublishWrongTimeline() async throws {
    for publicSeek in [false, true] {
      let player = DashCatalogClockPlayer(), output = AppleTestTexture(), pixels = DashPixelOutput(width: 320, height: 180)
      var failures: [NativePlayerError] = [], states: [YlNativeState] = []
      let backend = YlAvPlayerBackend(playerId: 99,
        services: .init(platform: .current, textureOutput: output, makeDisplayDriver: { _ in AppleTestDisplay() }),
        configuration: .init(map: ["audioPolicy": "appManaged"]), player: player, makeVideoOutput: { _ in pixels }, emit: {
          if case .failure(let error) = $0.event { failures.append(error) }
          if case .state(let state) = $0.event { states.append(state) }
        })
      defer { backend.dispose() }
      let data = mpd, source = YlAppleSourceDescriptor(uri: origin.absoluteString, kind: .network, formatHint: .dash)
      let original = try prepare(DashLoaderProtocol.configuration { $0.respond(data) })
      let snapshot = try XCTUnwrap(original.loader.dashSnapshot)
      try backend.stagePreparedHls(source: source, prepared: original, resume: false)
      try backend.activate()
      player.measuredTime = CMTime(seconds: 12, preferredTimescale: 1000)
      player.resetClockOnReplacement = true
      let replacement = try YlPreparedHlsAsset(originURL: origin, isDash: true, headers: [:],
        configuration: .init(map: [:]), cancellationToken: .init(), dashSnapshot: snapshot)
      try backend.replaceActiveDash(source: source, prepared: replacement)
      if publicSeek { try backend.seek(toMs: 20_000) }
      XCTAssertEqual(CMTimeGetSeconds(try XCTUnwrap(player.requestedSeek)), publicSeek ? 20 : 12)
      XCTAssertNil(backend.copyPixelBuffer()?.takeRetainedValue())
      let failedLanding = try XCTUnwrap(player.seekCompletion)
      failedLanding(false)
      let drained = expectation(description: "failed landing delivered")
      DispatchQueue.main.async { drained.fulfill() }; await fulfillment(of: [drained], timeout: 1)
      XCTAssertNil(backend.copyPixelBuffer()?.takeRetainedValue(), "A failed recovery landing cannot open output at the new item's zero position")
      XCTAssertEqual(failures.map(\.code), ["source.seek_failed"])
      XCTAssertEqual(states.last?.status, "error")
      failedLanding(false)
      let duplicate = expectation(description: "duplicate drained")
      DispatchQueue.main.async { duplicate.fulfill() }; await fulfillment(of: [duplicate], timeout: 1)
      XCTAssertEqual(failures.count, 1, "Only the current landing can terminate once")
    }
  }

  @MainActor func testAutomaticUserSeekBlocksOldFramesUntilLatestLanding() async throws {
    let player = DashCatalogClockPlayer(), output = AppleTestTexture(), pixels = DashPixelOutput(width: 320, height: 180)
    var tick: (() -> Void)?
    let backend = YlAvPlayerBackend(playerId: 99,
      services: .init(platform: .current, textureOutput: output, makeDisplayDriver: { tick = $0; return AppleTestDisplay() }),
      configuration: .init(map: ["audioPolicy": "appManaged"]), player: player, makeVideoOutput: { _ in pixels }, emit: { _ in })
    defer { backend.dispose() }
    let data = mpd
    try backend.stagePreparedHls(source: .init(uri: origin.absoluteString, kind: .network, formatHint: .dash),
      prepared: prepare(DashLoaderProtocol.configuration { $0.respond(data) }), resume: false)
    try backend.activate(); try backend.play(); tick?()
    let count = output.frames.count
    XCTAssertGreaterThan(count, 0)
    try backend.seek(toMs: 1000)
    let first = try XCTUnwrap(player.seekCompletion)
    tick?(); XCTAssertEqual(output.frames.count, count, "Automatic selection cannot publish the old timeline while seek is pending")
    XCTAssertNil(backend.copyPixelBuffer()?.takeRetainedValue())
    try backend.seek(toMs: 2000)
    let latest = try XCTUnwrap(player.seekCompletion)
    first(true)
    let staleDrained = expectation(description: "stale callback drained")
    DispatchQueue.main.async { staleDrained.fulfill() }; await fulfillment(of: [staleDrained], timeout: 1)
    XCTAssertNil(backend.copyPixelBuffer()?.takeRetainedValue(), "An older seek callback cannot reopen publication")
    player.measuredTime = CMTime(seconds: 2, preferredTimescale: 1000); pixels.measuredItemTime = player.measuredTime
    latest(true)
    let landed = expectation(description: "latest callback drained")
    DispatchQueue.main.async { landed.fulfill() }; await fulfillment(of: [landed], timeout: 1)
    tick?(); XCTAssertEqual(output.frames.count, count + 1)
  }

  @MainActor
  func testSameSessionAutomaticReplacementRetainsFrameOnlyWithoutChangedIntent() async throws {
    // A same-URI new load is not the same session. A seek or quality change
    // must not keep a frame from the old timeline/policy visible.
    for mode in ["same", "new-session", "uri", "manifest", "caps", "fixed", "seek", "pause"] {
      let player = DashCatalogClockPlayer(), output = AppleTestTexture()
      let pixels = DashPixelOutput(width: 320, height: 180)
      var tick: (() -> Void)?
      let backend = YlAvPlayerBackend(playerId: 99,
        services: .init(platform: .current, textureOutput: output, makeDisplayDriver: { tick = $0; return AppleTestDisplay() }),
        configuration: .init(map: ["audioPolicy": "appManaged"]), player: player,
        makeVideoOutput: { _ in pixels }, emit: { _ in })
      defer { backend.dispose() }
      let source = YlAppleSourceDescriptor(uri: origin.absoluteString, kind: .network, formatHint: .dash)
      let data = mpd
      let original = try prepare(DashLoaderProtocol.configuration { $0.respond(data) })
      let snapshot = try XCTUnwrap(original.loader.dashSnapshot)
      try backend.stagePreparedHls(source: source, prepared: original, resume: false)
      try backend.activate(); try backend.play()
      tick?()
      XCTAssertFalse(output.frames.isEmpty, mode)
      player.measuredTime = CMTime(value: 1_000_500, timescale: 1_000_000)
      var replacementSource = source
      if mode == "new-session" { replacementSource.managedRequestIntent = .init() }
      if mode == "uri" { replacementSource.uri = "https://origin.test/other.mpd" }
      if mode == "seek" { try backend.seek(toMs: 2_000) }
      if mode == "pause" { try backend.pause() }
      let changed = YlDashManifestSnapshot(data: data + Data([10]), effectiveURL: snapshot.effectiveURL,
        credentialsStripped: snapshot.credentialsStripped)
      let replacement = try YlPreparedHlsAsset(originURL: origin, isDash: true,
        videoConstraints: mode == "caps" ? .init(maxWidth: 320, maxHeight: 180, maxBitrate: nil) : .unconstrained,
        fixedTrackId: mode == "fixed" ? "dash-video-w320-h180-b1000" : nil,
        headers: [:], configuration: .init(map: [:]), cancellationToken: .init(),
        dashSnapshot: mode == "manifest" ? changed : snapshot)
      let clears = output.clears, frames = output.frames.count, oldItem = player.currentItem
      try backend.replaceActiveDash(source: replacementSource, prepared: replacement,
        selection: mode == "fixed" ? .init(fixedTrackId: "dash-video-w320-h180-b1000", reason: "user") : nil)
      XCTAssertFalse(player.currentItem === oldItem, mode)
      XCTAssertEqual(output.clears - clears, mode == "same" ? 0 : 1, mode)
      tick?()
      XCTAssertEqual(output.frames.count, frames, "Retaining a frame cannot publish before seek landing: \(mode)")
      backend.stop()
      XCTAssertGreaterThan(output.clears, clears, "Stop always clears retained output: \(mode)")
    }
  }

  @MainActor
  func testRuntimeMetadataBeforeHeldResumeKeepsAudioSelectionRotationAndReadiness() async throws {
    let media = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "h264_aac", withExtension: "mp4"))
    let data = mpd
    let player = DashCatalogClockPlayer(), output = AppleTestTexture()
    let pixels = DashPixelOutput(width: 320, height: 180)
    var states: [YlNativeState] = []
    let backend = YlAvPlayerBackend(playerId: 99,
      services: .init(platform: .current, textureOutput: output, makeDisplayDriver: { _ in AppleTestDisplay() }),
      configuration: .init(map: ["audioPolicy": "appManaged"]), player: player,
      makePlayerItem: { _ in AVPlayerItem(url: media) }, makeVideoOutput: { _ in pixels },
      emit: { if case .state(let state) = $0.event { states.append(state) } })
    defer { backend.dispose() }
    let source = YlAppleSourceDescriptor(uri: origin.absoluteString, kind: .network, formatHint: .dash)
    let original = try prepare(DashLoaderProtocol.configuration { $0.respond(data) })
    let snapshot = try XCTUnwrap(original.loader.dashSnapshot)
    try backend.stagePreparedHls(source: source, prepared: original, resume: false)
    try backend.activate()
    try await AppleHostCharacterizations.waitFor { states.last?.audioTracks.isEmpty == false }
    try backend.selectAudioTrack("audio-0")
    XCTAssertEqual(states.last?.audioTracks.first?.isSelected, true)
    player.measuredTime = CMTime(value: 1_000_500, timescale: 1_000_000)
    let replacement = try YlPreparedHlsAsset(originURL: origin, isDash: true,
      videoConstraints: .init(maxWidth: 640, maxHeight: 640, maxBitrate: nil), headers: [:],
      configuration: .init(map: [:]), cancellationToken: .init(), dashSnapshot: snapshot)
    try backend.replaceActiveDash(source: source, prepared: replacement)
    let heldSeek = try XCTUnwrap(player.seekCompletion)
    // The actual AVAsset reader must finish while the resume seek stays held.
    try await AppleHostCharacterizations.waitFor { states.last?.status == "ready" }
    try await AppleHostCharacterizations.waitFor { states.last?.audioTracks.isEmpty == false }
    XCTAssertEqual(states.last?.audioTracks.first?.id, "audio-0")
    XCTAssertEqual(states.last?.audioTracks.first?.isSelected, true)
    XCTAssertNotNil(states.last?.geometry)
    let rotated = YlVideoGeometryResolver.resolve(encodedSize: .init(width: 320, height: 180),
      cleanAperture: nil, pixelAspectRatio: 1, rotationDegrees: 90)
    XCTAssertTrue(backend.applyMetadataGeometry(rotated, hasVideoTracks: true))
    backend.emitState()
    XCTAssertEqual(states.last?.geometry?.rotationDegrees, 90)
    XCTAssertNil(backend.copyPixelBuffer()?.takeRetainedValue(), "Metadata does not open the pending-seek frame gate")
    player.measuredTime = CMTime(value: 1_001_000, timescale: 1_000_000)
    heldSeek(true)
    for _ in 0..<12 { await Task.yield() }
    backend.emitState()
    XCTAssertEqual(states.last?.status, "ready")
    XCTAssertEqual(states.last?.audioTracks.first?.isSelected, true)
    XCTAssertEqual(states.last?.geometry?.rotationDegrees, 90)
    XCTAssertNotNil(backend.copyPixelBuffer()?.takeRetainedValue())
  }

  func testRuntimeSnapshotKeepsOriginalEffectiveURLAndClearsCancelledLoaderOwnership() throws {
    let data = mpd
    let effective = URL(string: "https://origin.test/redirected/movie.mpd")!
    let context = YlHlsCredentialContext()
    context.strip(origin.absoluteString)
    let prepared = try prepare(DashLoaderProtocol.configuration { $0.respond(data, finalURL: effective) }, context: context)
    let snapshot = try XCTUnwrap(prepared.loader.dashSnapshot)
    XCTAssertEqual(snapshot.data, data)
    XCTAssertEqual(snapshot.effectiveURL, effective)
    XCTAssertTrue(snapshot.credentialsStripped)
    prepared.discard()
    XCTAssertNil(prepared.loader.dashSnapshot)
    let token = YlOpenCancellationToken()
    let restored = try YlPreparedHlsAsset(originURL: origin, isDash: true,
      videoConstraints: .init(maxWidth: 640, maxHeight: nil, maxBitrate: nil), headers: ["Authorization": "private"],
      configuration: .init(map: [:]), cancellationToken: token, dashSnapshot: snapshot,
      credentialContext: context, sessionConfiguration: DashLoaderProtocol.configuration { _ in XCTFail("Snapshot recompilation cannot refetch") })
    XCTAssertEqual(restored.loader.dashSnapshot?.effectiveURL, effective)
    XCTAssertEqual(restored.loader.videoCatalog?.tracks(at: 0).count, 1)
    XCTAssertTrue(context.isStripped("https://origin.test/redirected/init.mp4"))
    XCTAssertEqual(DashLoaderProtocol.captured.count, 0)
    token.cancel()
    XCTAssertNil(restored.loader.dashSnapshot)
    XCTAssertNil(restored.loader.videoCatalog)
    XCTAssertEqual(snapshot.data, data)
  }

  @MainActor
  func testRuntimeCapsCommitSamplesLatestExactTimeAndPauseAndFreezesPendingSeek() async throws {
    let entered = expectation(description: "caps preparation entered")
    let release = DispatchSemaphore(value: 0); defer { release.signal() }
    let server = try DashHTTPServer(); defer { server.close() }
    let data = changingCatalogMPD
    server.handler = { _ in (200, [:], data) }
    let player = DashCatalogClockPlayer(), output = AppleTestTexture()
    var states: [YlNativeState] = []
    let coordinator = YlAppleSessionCoordinator(playerId: 99,
      services: .init(platform: .current, textureOutput: output, makeDisplayDriver: { _ in AppleTestDisplay() }),
      configuration: .init(map: ["audioPolicy": "appManaged"]), textureOwner: .init(output: output, onFrame: { _ in }),
      avPlayer: player, beforeDashCapsPreparation: { token in
        entered.fulfill(); _ = release.wait(timeout: .now() + 5); try token.throwIfCancelled()
      }, emit: { _, callback in if case .state(let state) = callback.event { states.append(state) } })
    defer { coordinator.dispose() }
    try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
      coordinator.load(.init(source: .init(uri: server.url("/movie.mpd").absoluteString, kind: .network, formatHint: .dash)),
        identity: .init(sessionId: "stable", loadRequestId: "load"), willCommit: { _ in }, didCommit: {}, didRollback: {},
        completion: { c.resume(with: $0.mapError { $0 as Error }) })
    }
    let old = player.currentItem
    var result: Result<Void, NativePlayerError>?
    coordinator.execute(.constraints(.init(maxWidth: 640, maxHeight: nil, maxBitrate: nil))) { result = $0 }
    await fulfillment(of: [entered], timeout: 2)
    XCTAssertNil(result); XCTAssertTrue(player.currentItem === old)
    player.landOnSeek = true
    try coordinator.executeSynchronous(.seek(4_000))
    player.seekCompletion?(true)
    for _ in 0..<8 { await Task.yield() }
    player.measuredTime = CMTime(value: 4_000_500, timescale: 1_000_000)
    try coordinator.executeSynchronous(.pause)
    try coordinator.executeSynchronous(.speed(1.5))
    try coordinator.executeSynchronous(.volume(0.25))
    player.resetClockOnReplacement = true; player.landOnSeek = false
    release.signal()
    try await AppleHostCharacterizations.waitFor { result != nil }
    try result?.get()
    XCTAssertFalse(player.currentItem === old)
    XCTAssertEqual(CMTimeCompare(try XCTUnwrap(player.requestedSeek), CMTime(value: 4_000_500, timescale: 1_000_000)), 0)
    XCTAssertFalse(coordinator.currentPlaybackIntent)
    XCTAssertEqual(player.volume, 0.25)
    XCTAssertEqual(coordinator.acceptedVideoConstraints.maxWidth, 640)
    XCTAssertEqual(states.last?.positionMs, 4_000)
    XCTAssertEqual(states.last?.videoTracks.first?.id, "dash-video-w320-h180-b1000")
    let completion = player.seekCompletion
    player.measuredTime = CMTime(value: 4_001_000, timescale: 1_000_000)
    completion?(true)
    for _ in 0..<8 { await Task.yield() }
    coordinator.emitState()
    XCTAssertEqual(states.last?.positionMs, 4_001)
  }

  @MainActor
  func testFixedSelectionPreparationReconcilesLatestPeriodAndTransportIntent() async throws {
    let entered = expectation(description: "caps preparation entered")
    let release = DispatchSemaphore(value: 0); defer { release.signal() }
    let server = try DashHTTPServer(); defer { server.close() }
    let data = changingCatalogMPD
    server.handler = { _ in (200, [:], data) }
    let player = DashCatalogClockPlayer(), output = AppleTestTexture()
    var states: [YlNativeState] = []
    let coordinator = YlAppleSessionCoordinator(playerId: 99,
      services: .init(platform: .current, textureOutput: output, makeDisplayDriver: { _ in AppleTestDisplay() }),
      configuration: .init(map: ["audioPolicy": "appManaged"]), textureOwner: .init(output: output, onFrame: { _ in }),
      avPlayer: player, beforeDashCapsPreparation: { token in
        entered.fulfill(); _ = release.wait(timeout: .now() + 5); try token.throwIfCancelled()
      }, emit: { _, callback in if case .state(let state) = callback.event { states.append(state) } })
    defer { coordinator.dispose() }
    try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
      coordinator.load(.init(source: .init(uri: server.url("/movie.mpd").absoluteString, kind: .network, formatHint: .dash)),
        identity: .init(sessionId: "stable", loadRequestId: "load"), willCommit: { _ in }, didCommit: {}, didRollback: {},
        completion: { c.resume(with: $0.mapError { $0 as Error }) })
    }
    let old = player.currentItem
    var result: Result<Void, NativePlayerError>?
    coordinator.execute(.videoTrack("dash-video-w640-h360-b1000")) { result = $0 }
    await fulfillment(of: [entered], timeout: 2)
    XCTAssertNil(result); XCTAssertTrue(player.currentItem === old)
    player.landOnSeek = true
    try coordinator.executeSynchronous(.seek(4_000))
    player.seekCompletion?(true)
    for _ in 0..<8 { await Task.yield() }
    player.measuredTime = CMTime(value: 4_000_500, timescale: 1_000_000)
    try coordinator.executeSynchronous(.pause)
    try coordinator.executeSynchronous(.speed(1.5))
    try coordinator.executeSynchronous(.volume(0.25))
    player.resetClockOnReplacement = true; player.landOnSeek = false
    release.signal()
    try await AppleHostCharacterizations.waitFor { result != nil }
    try result?.get()
    XCTAssertFalse(player.currentItem === old)
    XCTAssertEqual(CMTimeCompare(try XCTUnwrap(player.requestedSeek), CMTime(value: 4_000_500, timescale: 1_000_000)), 0)
    XCTAssertFalse(coordinator.currentPlaybackIntent)
    XCTAssertEqual(player.volume, 0.25)
    XCTAssertNil(coordinator.acceptedVideoConstraints.maxWidth)
    XCTAssertEqual(states.last?.videoSelection.reason, "trackUnavailable")
    XCTAssertNil(states.last?.videoSelection.fixedTrackId)
    XCTAssertEqual(states.last?.positionMs, 4_000)
    XCTAssertEqual(states.last?.videoTracks.first?.id, "dash-video-w320-h180-b1000")
    let completion = player.seekCompletion
    player.measuredTime = CMTime(value: 4_001_000, timescale: 1_000_000)
    completion?(true)
    for _ in 0..<8 { await Task.yield() }
    coordinator.emitState()
    XCTAssertEqual(states.last?.positionMs, 4_001)
  }

  @MainActor
  func testRuntimeCapsTransfersLatestUnlandedSeekAndRejectsRetiredCompletions() async throws {
    for targetMs: Int64 in [5_000, 0] {
      let entered = expectation(description: "caps held for unresolved seek")
      let release = DispatchSemaphore(value: 0); defer { release.signal() }
      let server = try DashHTTPServer(); defer { server.close() }
      let data = changingCatalogMPD; server.handler = { _ in (200, [:], data) }
      let player = DashCatalogClockPlayer(), output = AppleTestTexture()
      var states: [YlNativeState] = [], preparations = 0
      let coordinator = YlAppleSessionCoordinator(playerId: 99,
        services: .init(platform: .current, textureOutput: output, makeDisplayDriver: { _ in AppleTestDisplay() }),
        configuration: .init(map: ["audioPolicy": "appManaged"]), textureOwner: .init(output: output, onFrame: { _ in }),
        avPlayer: player, beforeDashCapsPreparation: { token in
          preparations += 1
          if preparations == 1 { entered.fulfill(); _ = release.wait(timeout: .now() + 5) }
          try token.throwIfCancelled()
        }, emit: { _, callback in if case .state(let state) = callback.event { states.append(state) } })
      defer { coordinator.dispose() }
      func load(_ id: String) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
          coordinator.load(.init(source: .init(uri: server.url("/movie.mpd").absoluteString, kind: .network, formatHint: .dash)),
            identity: .init(sessionId: id, loadRequestId: id), willCommit: { _ in }, didCommit: {}, didRollback: {},
            completion: { c.resume(with: $0.mapError { $0 as Error }) })
        }
      }
      try await load("accepted")
      player.measuredTime = CMTime(value: 1_000_500, timescale: 1_000_000)
      let oldItem = player.currentItem
      var result: Result<Void, NativePlayerError>?
      coordinator.execute(.constraints(.init(maxWidth: 640, maxHeight: nil, maxBitrate: nil))) { result = $0 }
      await fulfillment(of: [entered], timeout: 2)
      XCTAssertFalse(player.landOnSeek)
      try coordinator.executeSynchronous(.seek(2_000))
      let superseded = try XCTUnwrap(player.seekCompletion)
      try coordinator.executeSynchronous(.seek(targetMs))
      let retired = try XCTUnwrap(player.seekCompletion)
      superseded(false)
      for _ in 0..<8 { await Task.yield() }
      coordinator.emitState()
      XCTAssertEqual(states.last?.positionMs, 1_000, "Ordinary pending seek must still publish measured time")
      XCTAssertTrue(player.currentItem === oldItem)
      player.resetClockOnReplacement = true
      release.signal()
      try await AppleHostCharacterizations.waitFor { result != nil }
      try result?.get()
      XCTAssertFalse(player.currentItem === oldItem)
      XCTAssertEqual(CMTimeCompare(try XCTUnwrap(player.requestedSeek), CMTime(value: targetMs, timescale: 1_000)), 0)
      let transferred = try XCTUnwrap(player.seekCompletion)
      retired(true)
      for _ in 0..<8 { await Task.yield() }
      coordinator.emitState()
      XCTAssertEqual(states.last?.positionMs, targetMs, "Retired item completion cannot clear the transferred anchor")
      try coordinator.executeSynchronous(.seek(6_000))
      let latest = try XCTUnwrap(player.seekCompletion)
      transferred(false)
      for _ in 0..<8 { await Task.yield() }
      coordinator.emitState()
      XCTAssertEqual(states.last?.positionMs, 6_000, "Superseded replacement seek cannot clear the newest anchor")
      player.measuredTime = CMTime(value: 6_001_500, timescale: 1_000_000)
      latest(true)
      for _ in 0..<8 { await Task.yield() }
      result = nil
      coordinator.execute(.constraints(.unconstrained)) { result = $0 }
      try await AppleHostCharacterizations.waitFor { result != nil }
      try result?.get()
      XCTAssertEqual(CMTimeCompare(try XCTUnwrap(player.requestedSeek), CMTime(value: 6_001_500, timescale: 1_000_000)), 0,
        "Completed user seek no longer overrides the measured fractional clock")
      try coordinator.executeSynchronous(.seek(7_000))
      let stoppedSeek = try XCTUnwrap(player.seekCompletion)
      coordinator.stop()
      try await load("after-stop")
      stoppedSeek(true)
      for _ in 0..<8 { await Task.yield() }
      player.measuredTime = CMTime(value: 2_001_500, timescale: 1_000_000)
      result = nil
      coordinator.execute(.constraints(.init(maxWidth: 640, maxHeight: nil, maxBitrate: nil))) { result = $0 }
      try await AppleHostCharacterizations.waitFor { result != nil }
      try result?.get()
      XCTAssertEqual(CMTimeCompare(try XCTUnwrap(player.requestedSeek), CMTime(value: 2_001_500, timescale: 1_000_000)), 0,
        "Stop and new Load cannot retain a retired user seek")
    }
  }

  @MainActor
  func testFixedSelectionTransfersLatestUnlandedSeekAndRejectsRetiredCompletions() async throws {
    for targetMs: Int64 in [5_000, 0] {
      let entered = expectation(description: "caps held for unresolved seek")
      let release = DispatchSemaphore(value: 0); defer { release.signal() }
      let server = try DashHTTPServer(); defer { server.close() }
      let data = changingCatalogMPD; server.handler = { _ in (200, [:], data) }
      let player = DashCatalogClockPlayer(), output = AppleTestTexture()
      var states: [YlNativeState] = [], preparations = 0
      let coordinator = YlAppleSessionCoordinator(playerId: 99,
        services: .init(platform: .current, textureOutput: output, makeDisplayDriver: { _ in AppleTestDisplay() }),
        configuration: .init(map: ["audioPolicy": "appManaged"]), textureOwner: .init(output: output, onFrame: { _ in }),
        avPlayer: player, beforeDashCapsPreparation: { token in
          preparations += 1
          if preparations == 1 { entered.fulfill(); _ = release.wait(timeout: .now() + 5) }
          try token.throwIfCancelled()
        }, emit: { _, callback in if case .state(let state) = callback.event { states.append(state) } })
      defer { coordinator.dispose() }
      func load(_ id: String) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
          coordinator.load(.init(source: .init(uri: server.url("/movie.mpd").absoluteString, kind: .network, formatHint: .dash)),
            identity: .init(sessionId: id, loadRequestId: id), willCommit: { _ in }, didCommit: {}, didRollback: {},
            completion: { c.resume(with: $0.mapError { $0 as Error }) })
        }
      }
      try await load("accepted")
      player.measuredTime = CMTime(value: 1_000_500, timescale: 1_000_000)
      let oldItem = player.currentItem
      var result: Result<Void, NativePlayerError>?
      coordinator.execute(.videoTrack("dash-video-w640-h360-b1000")) { result = $0 }
      await fulfillment(of: [entered], timeout: 2)
      XCTAssertFalse(player.landOnSeek)
      try coordinator.executeSynchronous(.seek(2_000))
      let superseded = try XCTUnwrap(player.seekCompletion)
      try coordinator.executeSynchronous(.seek(targetMs))
      let retired = try XCTUnwrap(player.seekCompletion)
      superseded(false)
      for _ in 0..<8 { await Task.yield() }
      coordinator.emitState()
      XCTAssertEqual(states.last?.positionMs, 1_000, "Ordinary pending seek must still publish measured time")
      XCTAssertTrue(player.currentItem === oldItem)
      player.resetClockOnReplacement = true
      release.signal()
      try await AppleHostCharacterizations.waitFor { result != nil }
      try result?.get()
      XCTAssertFalse(player.currentItem === oldItem)
      XCTAssertEqual(CMTimeCompare(try XCTUnwrap(player.requestedSeek), CMTime(value: targetMs, timescale: 1_000)), 0)
      XCTAssertEqual(states.last?.videoSelection.fixedTrackId, "dash-video-w640-h360-b1000")
      XCTAssertEqual(states.last?.videoTracks.map(\.width), [640])
      let transferred = try XCTUnwrap(player.seekCompletion)
      retired(true)
      for _ in 0..<8 { await Task.yield() }
      coordinator.emitState()
      XCTAssertEqual(states.last?.positionMs, targetMs, "Retired item completion cannot clear the transferred anchor")
      try coordinator.executeSynchronous(.seek(6_000))
      let latest = try XCTUnwrap(player.seekCompletion)
      transferred(false)
      for _ in 0..<8 { await Task.yield() }
      coordinator.emitState()
      XCTAssertEqual(states.last?.positionMs, 6_000, "Superseded replacement seek cannot clear the newest anchor")
      player.measuredTime = CMTime(value: 6_001_500, timescale: 1_000_000)
      latest(true)
      for _ in 0..<8 { await Task.yield() }
      result = nil
      coordinator.execute(.constraints(.unconstrained)) { result = $0 }
      try await AppleHostCharacterizations.waitFor { result != nil }
      try result?.get()
      XCTAssertEqual(CMTimeCompare(try XCTUnwrap(player.requestedSeek), CMTime(value: 6_001_500, timescale: 1_000_000)), 0,
        "Completed user seek no longer overrides the measured fractional clock")
      try coordinator.executeSynchronous(.seek(7_000))
      let stoppedSeek = try XCTUnwrap(player.seekCompletion)
      coordinator.stop()
      try await load("after-stop")
      stoppedSeek(true)
      for _ in 0..<8 { await Task.yield() }
      player.measuredTime = CMTime(value: 2_001_500, timescale: 1_000_000)
      result = nil
      coordinator.execute(.constraints(.init(maxWidth: 640, maxHeight: nil, maxBitrate: nil))) { result = $0 }
      try await AppleHostCharacterizations.waitFor { result != nil }
      try result?.get()
      XCTAssertEqual(CMTimeCompare(try XCTUnwrap(player.requestedSeek), CMTime(value: 2_001_500, timescale: 1_000_000)), 0,
        "Stop and new Load cannot retain a retired user seek")
    }
  }

  @MainActor
  func testRuntimeCapsSupersedingNoOpAndLifecycleCancelPendingExactlyOnce() async throws {
    for action in ["newer", "noop", "stop", "dispose", "deactivate", "memory", "load"] {
      let entered = expectation(description: "pending \(action)")
      let release = DispatchSemaphore(value: 0); defer { release.signal() }
      let server = try DashHTTPServer(); defer { server.close() }
      let data = mpd; server.handler = { _ in (200, [:], data) }
      let player = AVPlayer(), output = AppleTestTexture()
      var calls = 0
      let coordinator = YlAppleSessionCoordinator(playerId: 99,
        services: .init(platform: .current, textureOutput: output, makeDisplayDriver: { _ in AppleTestDisplay() }),
        configuration: .init(map: ["audioPolicy": "appManaged"]), textureOwner: .init(output: output, onFrame: { _ in }),
        avPlayer: player, beforeDashCapsPreparation: { token in
          calls += 1
          if calls == 1 { entered.fulfill(); _ = release.wait(timeout: .now() + 5) }
          try token.throwIfCancelled()
        }, emit: { _, _ in })
      defer { coordinator.dispose() }
      func load(_ id: String) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
          coordinator.load(.init(source: .init(uri: server.url("/movie.mpd").absoluteString, kind: .network, formatHint: .dash)),
            identity: .init(sessionId: id, loadRequestId: id), willCommit: { _ in }, didCommit: {}, didRollback: {},
            completion: { c.resume(with: $0.mapError { $0 as Error }) })
        }
      }
      try await load("stable")
      let old = player.currentItem
      var results: [Result<Void, NativePlayerError>] = []
      coordinator.execute(.constraints(.init(maxWidth: 640, maxHeight: nil, maxBitrate: nil))) { results.append($0) }
      await fulfillment(of: [entered], timeout: 2)
      var second: Result<Void, NativePlayerError>?
      switch action {
      case "newer": coordinator.execute(.constraints(.init(maxWidth: 320, maxHeight: nil, maxBitrate: nil))) { second = $0 }
      case "noop": coordinator.execute(.constraints(.unconstrained)) { second = $0 }
      case "stop": coordinator.stop()
      case "dispose": coordinator.dispose()
      case "deactivate": coordinator.deactivate()
      case "memory": coordinator.handleMemoryWarning()
      default: try await load("next")
      }
      XCTAssertEqual(results.count, 1)
      if case .failure(let error) = results.first { XCTAssertEqual(error.code, "network.cancelled") }
      else { XCTFail("Pending caps must be cancelled") }
      if action == "noop" { XCTAssertTrue(player.currentItem === old); try second?.get() }
      release.signal()
      if action == "newer" { try await AppleHostCharacterizations.waitFor { second != nil }; try second?.get(); XCTAssertEqual(coordinator.acceptedVideoConstraints.maxWidth, 320) }
      for _ in 0..<12 { await Task.yield() }
      XCTAssertEqual(results.count, 1)
    }
  }

  @MainActor
  func testFixedSelectionSharesCapsSupersessionAndLifecycleCancellation() async throws {
    for action in ["newer", "noop", "caps", "stop", "dispose", "deactivate", "memory", "load"] {
      let entered = expectation(description: "pending \(action)")
      let release = DispatchSemaphore(value: 0); defer { release.signal() }
      let server = try DashHTTPServer(); defer { server.close() }
      let data = twoQualityMPD; server.handler = { _ in (200, [:], data) }
      let player = AVPlayer(), output = AppleTestTexture()
      var calls = 0
      let coordinator = YlAppleSessionCoordinator(playerId: 99,
        services: .init(platform: .current, textureOutput: output, makeDisplayDriver: { _ in AppleTestDisplay() }),
        configuration: .init(map: ["audioPolicy": "appManaged"]), textureOwner: .init(output: output, onFrame: { _ in }),
        avPlayer: player, beforeDashCapsPreparation: { token in
          calls += 1
          if calls == 1 { entered.fulfill(); _ = release.wait(timeout: .now() + 5) }
          try token.throwIfCancelled()
        }, emit: { _, _ in })
      defer { coordinator.dispose() }
      func load(_ id: String) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
          coordinator.load(.init(source: .init(uri: server.url("/movie.mpd").absoluteString, kind: .network, formatHint: .dash)),
            identity: .init(sessionId: id, loadRequestId: id), willCommit: { _ in }, didCommit: {}, didRollback: {},
            completion: { c.resume(with: $0.mapError { $0 as Error }) })
        }
      }
      try await load("stable")
      let old = player.currentItem
      var results: [Result<Void, NativePlayerError>] = []
      coordinator.execute(.videoTrack("dash-video-w640-h360-b2000")) { results.append($0) }
      await fulfillment(of: [entered], timeout: 2)
      var second: Result<Void, NativePlayerError>?
      switch action {
      case "newer": coordinator.execute(.videoTrack("dash-video-w320-h180-b1000")) { second = $0 }
      case "caps": coordinator.execute(.constraints(.init(maxWidth: 320, maxHeight: nil, maxBitrate: nil))) { second = $0 }
      case "noop": coordinator.execute(.videoTrack(nil)) { second = $0 }
      case "stop": coordinator.stop()
      case "dispose": coordinator.dispose()
      case "deactivate": coordinator.deactivate()
      case "memory": coordinator.handleMemoryWarning()
      default: try await load("next")
      }
      XCTAssertEqual(results.count, 1)
      if case .failure(let error) = results.first { XCTAssertEqual(error.code, "network.cancelled") }
      else { XCTFail("Pending caps must be cancelled") }
      if action == "noop" { XCTAssertTrue(player.currentItem === old); try second?.get() }
      release.signal()
      if action == "newer" || action == "caps" { try await AppleHostCharacterizations.waitFor { second != nil }; try second?.get() }
      for _ in 0..<12 { await Task.yield() }
      XCTAssertEqual(results.count, 1)
    }
  }

  @MainActor
  func testFixedSelectionConfirmedLandingFallbackIsStickyAndRestorationRetainsPolicy() async throws {
    let data = changingCatalogMPD
    let server = try DashHTTPServer(); defer { server.close() }
    server.handler = { _ in (200, [:], data) }
    let player = DashCatalogClockPlayer(), output = AppleTestTexture()
    var states: [YlNativeState] = []
    let coordinator = YlAppleSessionCoordinator(playerId: 99,
      services: .init(platform: .current, textureOutput: output, makeDisplayDriver: { _ in AppleTestDisplay() }),
      configuration: .init(map: ["audioPolicy": "appManaged"]), textureOwner: .init(output: output, onFrame: { _ in }),
      avPlayer: player, emit: { _, callback in if case .state(let state) = callback.event { states.append(state) } })
    defer { coordinator.dispose() }
    func load(_ id: String) async throws {
      try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
        coordinator.load(.init(source: .init(uri: server.url("/movie.mpd").absoluteString, kind: .network, formatHint: .dash)),
          identity: .init(sessionId: id, loadRequestId: id), willCommit: { _ in }, didCommit: {}, didRollback: {},
          completion: { c.resume(with: $0.mapError { $0 as Error }) })
      }
    }
    func command(_ command: YlApplePlaybackCommand) async throws {
      try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
        coordinator.execute(command) { c.resume(with: $0.mapError { $0 as Error }) }
      }
    }
    try await load("stable")
    try await command(.videoTrack("dash-video-w640-h360-b1000"))
    XCTAssertEqual(states.last?.videoSelection.fixedTrackId, "dash-video-w640-h360-b1000")
    let fixedItem = player.currentItem
    let fixedLoader = try XCTUnwrap((fixedItem?.asset as? AVURLAsset)?.resourceLoader.delegate as? YlHlsResourceLoader)
    // Reading the whole future playlist must not change the current mode.
    _ = read(fixedLoader, try child(read(fixedLoader, try fixedLoader.encodedAssetURL()).received))
    coordinator.emitState()
    XCTAssertEqual(states.last?.videoSelection.reason, "user")
    try coordinator.executeSynchronous(.seek(5_000))
    let retired = try XCTUnwrap(player.seekCompletion)
    player.measuredTime = CMTime(value: 5_000_000, timescale: 1_000_000)
    coordinator.emitState()
    XCTAssertTrue(player.currentItem === fixedItem)
    XCTAssertEqual(states.last?.videoTracks.map(\.width), [640], "Unlanded seek retains coherent fixed catalog")
    XCTAssertEqual(states.last?.videoSelection.fixedTrackId, "dash-video-w640-h360-b1000")
    retired(false)
    for _ in 0..<12 { await Task.yield() }
    XCTAssertTrue(player.currentItem === fixedItem, "Cancelled seek completion cannot trigger PD-01")
    XCTAssertEqual(states.last?.videoSelection.reason, "user")
    XCTAssertEqual(CMTimeCompare(try XCTUnwrap(player.requestedSeek), .zero), 0, "Cancelled landing recovers without another user command")
    player.measuredTime = .zero
    player.seekCompletion?(true)
    for _ in 0..<8 { await Task.yield() }
    XCTAssertEqual(states.last?.videoSelection.reason, "user")
    try coordinator.executeSynchronous(.seek(5_000))
    player.measuredTime = CMTime(value: 5_000, timescale: 1_000)
    player.seekCompletion?(true)
    for _ in 0..<12 { await Task.yield() }
    XCTAssertFalse(player.currentItem === fixedItem)
    XCTAssertNil(states.last?.videoSelection.fixedTrackId)
    XCTAssertEqual(states.last?.videoSelection.reason, "trackUnavailable")
    XCTAssertEqual(states.last?.videoTracks.map(\.width), [320])
    let automaticItem = player.currentItem
    player.seekCompletion?(true)
    for _ in 0..<8 { await Task.yield() }
    player.landOnSeek = true
    try coordinator.executeSynchronous(.seek(1_000))
    player.seekCompletion?(true)
    for _ in 0..<8 { await Task.yield() }
    coordinator.emitState()
    XCTAssertTrue(player.currentItem === automaticItem)
    XCTAssertEqual(states.last?.videoSelection.reason, "trackUnavailable")
    XCTAssertNil(states.last?.videoSelection.fixedTrackId)
    XCTAssertEqual(states.last?.videoTracks.map(\.width), [640])
    coordinator.deactivate()
    do { try await command(.videoTrack("dash-video-w640-h360-b1000")); XCTFail("Inactive changed mode must reject") }
    catch { XCTAssertEqual((error as? NativePlayerError)?.code, "policy.video_selection_unsupported") }
    try await command(.play)
    player.seekCompletion?(true)
    for _ in 0..<8 { await Task.yield() }
    coordinator.emitState()
    XCTAssertEqual(states.last?.videoSelection.reason, "trackUnavailable")
    XCTAssertEqual(server.requests.filter { $0.path == "/movie.mpd" }.count, 1)
    coordinator.stop(); try await load("new")
    XCTAssertEqual(states.last?.videoSelection.reason, "initial")
    XCTAssertNil(states.last?.videoSelection.fixedTrackId)
    retired(true)
    for _ in 0..<8 { await Task.yield() }
    XCTAssertEqual(states.last?.videoSelection.reason, "initial")
  }

  @MainActor
  func testFixedRecoveryFailureAndTimeoutSurfaceSafeFailureWithoutAuto() async throws {
    for timeout in [false, true] {
      let data = changingCatalogMPD
      let config = DashLoaderProtocol.configuration { $0.respond(data) }
      let player = DashCatalogClockPlayer()
      var states: [YlNativeState] = [], failures: [NativePlayerError] = []
      let backend = YlAvPlayerBackend(playerId: 99,
        services: .init(platform: .current, textureOutput: AppleTestTexture(), makeDisplayDriver: { _ in AppleTestDisplay() }),
        configuration: .init(map: ["audioPolicy": "appManaged"]), player: player, emit: {
          if case .state(let state) = $0.event { states.append(state) }
          if case .failure(let error) = $0.event { failures.append(error) }
        })
      defer { backend.dispose() }
      let source = YlAppleSourceDescriptor(uri: origin.absoluteString, kind: .network, formatHint: .dash)
      let original = try prepare(config), snapshot = try XCTUnwrap(original.loader.dashSnapshot)
      try backend.stagePreparedHls(source: source, prepared: original, resume: false); try backend.activate()
      let fixed = try YlPreparedHlsAsset(originURL: origin, isDash: true, fixedTrackId: "dash-video-w640-h360-b1000",
        headers: [:], configuration: .init(map: [:]), cancellationToken: .init(), dashSnapshot: snapshot)
      fixed.automaticCandidate = try YlPreparedHlsAsset(originURL: origin, isDash: true,
        headers: [:], configuration: .init(map: [:]), cancellationToken: .init(), dashSnapshot: snapshot)
      try backend.replaceActiveDash(source: source, prepared: fixed, selection: .init(fixedTrackId: "dash-video-w640-h360-b1000", reason: "user"))
      try backend.seek(toMs: 5_000)
      player.measuredTime = CMTime(value: 5_000, timescale: 1_000)
      player.seekCompletion?(false)
      for _ in 0..<8 { await Task.yield() }
      XCTAssertEqual(CMTimeCompare(try XCTUnwrap(player.requestedSeek), .zero), 0)
      if timeout { try await Task.sleep(nanoseconds: 5_200_000_000) }
      else { player.seekCompletion?(false); for _ in 0..<8 { await Task.yield() } }
      XCTAssertEqual(failures.map(\.code), ["source.seek_failed"])
      XCTAssertEqual(states.last?.status, "error")
      XCTAssertEqual(states.last?.videoSelection.reason, "user")
      XCTAssertEqual(states.last?.videoTracks.map(\.width), [640])
      XCTAssertNil(backend.copyPixelBuffer()?.takeRetainedValue())
      player.seekCompletion?(true)
      for _ in 0..<8 { await Task.yield() }
      XCTAssertEqual(failures.count, 1)
    }
  }

  @MainActor
  func testFixedLeaseRollbackRebuildsSpareAndNaturalPeriodFallback() async throws {
    let data = changingCatalogMPD
    let server = try DashHTTPServer(); defer { server.close() }
    server.handler = { _ in (200, [:], data) }
    let player = DashCatalogClockPlayer(), output = AppleTestTexture()
    var states: [YlNativeState] = []
    let coordinator = YlAppleSessionCoordinator(playerId: 99,
      services: .init(platform: .ios, textureOutput: output, makeDisplayDriver: { _ in AppleTestDisplay() }),
      configuration: .init(map: ["audioPolicy": "appManaged"]), textureOwner: .init(output: output, onFrame: { _ in }),
      avPlayer: player, emit: { _, callback in if case .state(let state) = callback.event { states.append(state) } })
    defer { coordinator.dispose() }
    try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
      coordinator.load(.init(source: .init(uri: server.url("/movie.mpd").absoluteString, kind: .network, formatHint: .dash)),
        identity: .init(sessionId: "stable", loadRequestId: "load"), willCommit: { _ in }, didCommit: {}, didRollback: {},
        completion: { c.resume(with: $0.mapError { $0 as Error }) })
    }
    try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
      coordinator.execute(.videoTrack("dash-video-w640-h360-b1000")) { c.resume(with: $0.mapError { $0 as Error }) }
    }
    let old = player.currentItem
    coordinator.quiesceForHardwareDecoderLease()
    XCTAssertNil(player.currentItem)
    coordinator.restoreAfterHardwareDecoderRollback(forcePlay: false)
    try await AppleHostCharacterizations.waitFor { player.currentItem != nil }
    XCTAssertFalse(player.currentItem === old)
    player.seekCompletion?(true)
    for _ in 0..<8 { await Task.yield() }
    XCTAssertEqual(states.last?.videoSelection.fixedTrackId, "dash-video-w640-h360-b1000")
    XCTAssertFalse(coordinator.currentPlaybackIntent)
    let restored = player.currentItem
    player.measuredTime = CMTime(value: 5_000, timescale: 1_000)
    player.tick?(player.measuredTime)
    XCTAssertFalse(player.currentItem === restored)
    XCTAssertEqual(states.last?.videoSelection.reason, "trackUnavailable")
    XCTAssertNil(states.last?.videoSelection.fixedTrackId)
    XCTAssertEqual(server.requests.filter { $0.path == "/movie.mpd" }.count, 1)
  }

  @MainActor
  func testFixedFrameCannotPublishAfterFallbackRetiresItsItem() async throws {
    let data = changingCatalogMPD
    let player = DashCatalogClockPlayer(), output = AppleTestTexture()
    let pixels = DashPixelOutput(width: 640, height: 360)
    var tick: (() -> Void)?, states: [YlNativeState] = []
    let backend = YlAvPlayerBackend(playerId: 99,
      services: .init(platform: .current, textureOutput: output, makeDisplayDriver: { tick = $0; return AppleTestDisplay() }),
      configuration: .init(map: ["audioPolicy": "appManaged"]), player: player, makeVideoOutput: { _ in pixels }, emit: {
        if case .state(let state) = $0.event { states.append(state) }
      })
    defer { backend.dispose() }
    let source = YlAppleSourceDescriptor(uri: origin.absoluteString, kind: .network, formatHint: .dash)
    let original = try prepare(DashLoaderProtocol.configuration { $0.respond(data) })
    let snapshot = try XCTUnwrap(original.loader.dashSnapshot)
    try backend.stagePreparedHls(source: source, prepared: original, resume: false); try backend.activate()
    let fixed = try YlPreparedHlsAsset(originURL: origin, isDash: true, fixedTrackId: "dash-video-w640-h360-b1000",
      headers: [:], configuration: .init(map: [:]), cancellationToken: .init(), dashSnapshot: snapshot)
    fixed.automaticCandidate = try YlPreparedHlsAsset(originURL: origin, isDash: true,
      headers: [:], configuration: .init(map: [:]), cancellationToken: .init(), dashSnapshot: snapshot)
    try backend.replaceActiveDash(source: source, prepared: fixed, selection: .init(fixedTrackId: "dash-video-w640-h360-b1000", reason: "user"))
    // A previous-Period output sample can overlap the authoritative clock's
    // boundary. The metadata/state sample synchronously retires this item.
    player.measuredTime = CMTime(value: 5_000, timescale: 1_000)
    pixels.measuredItemTime = .zero
    tick?()
    XCTAssertEqual(states.last?.videoSelection.reason, "trackUnavailable")
    XCTAssertTrue(output.frames.isEmpty, "The retired fixed item must not publish after automatic installation")
  }

  @MainActor
  func testFixedOutputRejectsFuturePeriodAndContradictoryPixelsBeforePublication() async throws {
    let data = changingCatalogMPD
    let player = DashCatalogClockPlayer(), output = AppleTestTexture()
    let pixels = DashPixelOutput(width: 320, height: 180)
    var states: [YlNativeState] = [], failures: [NativePlayerError] = []
    let backend = YlAvPlayerBackend(playerId: 99,
      services: .init(platform: .current, textureOutput: output, makeDisplayDriver: { _ in AppleTestDisplay() }),
      configuration: .init(map: ["audioPolicy": "appManaged"]), player: player, makeVideoOutput: { _ in pixels }, emit: {
        if case .state(let state) = $0.event { states.append(state) }
        if case .failure(let error) = $0.event { failures.append(error) }
      })
    defer { backend.dispose() }
    let source = YlAppleSourceDescriptor(uri: origin.absoluteString, kind: .network, formatHint: .dash)
    let original = try prepare(DashLoaderProtocol.configuration { $0.respond(data) })
    let snapshot = try XCTUnwrap(original.loader.dashSnapshot)
    try backend.stagePreparedHls(source: source, prepared: original, resume: false); try backend.activate()
    let fixed = try YlPreparedHlsAsset(originURL: origin, isDash: true, fixedTrackId: "dash-video-w640-h360-b1000",
      headers: [:], configuration: .init(map: [:]), cancellationToken: .init(), dashSnapshot: snapshot)
    fixed.automaticCandidate = try YlPreparedHlsAsset(originURL: origin, isDash: true,
      headers: [:], configuration: .init(map: [:]), cancellationToken: .init(), dashSnapshot: snapshot)
    try backend.replaceActiveDash(source: source, prepared: fixed, selection: .init(fixedTrackId: "dash-video-w640-h360-b1000", reason: "user"))
    pixels.measuredItemTime = CMTime(value: 5_000, timescale: 1_000)
    XCTAssertNil(backend.copyPixelBuffer()?.takeRetainedValue())
    for _ in 0..<8 { await Task.yield() }
    XCTAssertTrue(failures.isEmpty, "Prefetched future Period is not current authority")
    XCTAssertEqual(states.last?.videoSelection.reason, "user")
    XCTAssertEqual(states.last?.videoTracks.map(\.width), [640])
    pixels.measuredItemTime = .zero
    XCTAssertNil(backend.copyPixelBuffer()?.takeRetainedValue())
    for _ in 0..<8 { await Task.yield() }
    XCTAssertEqual(failures.map(\.code), ["decoder.quality_constraint_unsupported"])
    XCTAssertNil(states.last?.geometry)
    XCTAssertTrue(output.frames.isEmpty)
    XCTAssertNil(backend.copyPixelBuffer()?.takeRetainedValue())
  }

  @MainActor
  func testFixedAutomaticInstallationFailureRetainsTruthfulModeAndReleasesSpare() async throws {
    let data = changingCatalogMPD
    let player = DashCatalogClockPlayer()
    var states: [YlNativeState] = [], failures: [NativePlayerError] = []
    let backend = YlAvPlayerBackend(playerId: 99,
      services: .init(platform: .current, textureOutput: AppleTestTexture(), makeDisplayDriver: { _ in AppleTestDisplay() }),
      configuration: .init(map: ["audioPolicy": "appManaged"]), player: player, emit: {
        if case .state(let state) = $0.event { states.append(state) }
        if case .failure(let error) = $0.event { failures.append(error) }
      })
    defer { backend.dispose() }
    let source = YlAppleSourceDescriptor(uri: origin.absoluteString, kind: .network, formatHint: .dash)
    let original = try prepare(DashLoaderProtocol.configuration { $0.respond(data) })
    let snapshot = try XCTUnwrap(original.loader.dashSnapshot)
    try backend.stagePreparedHls(source: source, prepared: original, resume: false); try backend.activate()
    let fixed = try YlPreparedHlsAsset(originURL: origin, isDash: true, fixedTrackId: "dash-video-w640-h360-b1000",
      headers: [:], configuration: .init(map: [:]), cancellationToken: .init(), dashSnapshot: snapshot)
    let automatic = try YlPreparedHlsAsset(originURL: origin, isDash: true,
      headers: [:], configuration: .init(map: [:]), cancellationToken: .init(), dashSnapshot: snapshot)
    fixed.automaticCandidate = automatic
    try backend.replaceActiveDash(source: source, prepared: fixed, selection: .init(fixedTrackId: "dash-video-w640-h360-b1000", reason: "user"))
    try backend.play()
    backend.beforeAudioOutput = { throw YlNativeVideoSelection.unsupported }
    player.measuredTime = CMTime(value: 5_000, timescale: 1_000)
    backend.emitState()
    XCTAssertEqual(failures.count, 1)
    XCTAssertEqual(states.last?.status, "error")
    XCTAssertEqual(states.last?.videoSelection.reason, "user")
    XCTAssertEqual(states.last?.videoTracks.map(\.width), [640])
    XCTAssertNil(automatic.loader.dashSnapshot)
    backend.emitState()
    XCTAssertEqual(failures.count, 1)
  }

  @MainActor
  func testFixedSelectionHostProjectsHighAndKeepsFullCatalog() async throws {
    let one = String(data: mpd, encoding: .utf8)!
    let high = "<Representation id=\"high\" bandwidth=\"2000\" codecs=\"avc1.64001f\" width=\"640\" height=\"360\"><SegmentTemplate initialization=\"high-init.mp4\" media=\"high-$Number$.m4s\" duration=\"2\"/></Representation>"
    let data = Data(one.replacingOccurrences(of: "</AdaptationSet>", with: high + "</AdaptationSet>").utf8)
    let server = try DashHTTPServer(); defer { server.close() }
    server.handler = { _ in (200, [:], data) }
    let fixture = AppleHostFixture(); defer { fixture.host.close() }
    let loaded = try await fixture.host.load(request: AppleHostFixture.request("fixed", url: server.url("/movie.mpd").absoluteString, format: .dash))
    let originalItem = fixture.av.currentItem
    do {
      try await fixture.host.selectVideoTrack(command: .init(sessionId: loaded.sessionId, trackId: "private-missing-id"))
      XCTFail("An unknown ID must reject")
    } catch let error as PigeonError { XCTAssertEqual(error.code, "policy.video_selection_unsupported") }
    XCTAssertTrue(fixture.av.currentItem === originalItem)
    try await fixture.host.selectVideoTrack(command: .init(sessionId: loaded.sessionId, trackId: "dash-video-w640-h360-b2000"))
    let selectedItem = fixture.av.currentItem
    try await fixture.host.selectVideoTrack(command: .init(sessionId: loaded.sessionId, trackId: "dash-video-w640-h360-b2000"))
    XCTAssertTrue(fixture.av.currentItem === selectedItem)
    let loader = try XCTUnwrap((fixture.av.currentItem?.asset as? AVURLAsset)?.resourceLoader.delegate as? YlHlsResourceLoader)
    XCTAssertEqual(loader.videoCatalog?.tracks(at: 0).map(\.id), ["dash-video-w320-h180-b1000", "dash-video-w640-h360-b2000"])
    let master = read(loader, try loader.encodedAssetURL())
    let media = String(data: read(loader, try child(master.received)).received, encoding: .utf8)!
    XCTAssertTrue(media.contains("high-init.mp4"))
    XCTAssertFalse(media.contains("/init.mp4"))
    XCTAssertEqual(server.requests.filter { $0.path == "/movie.mpd" }.count, 1)
    let accepted = fixture.av.currentItem
    do {
      try await fixture.host.setVideoConstraints(command: .init(sessionId: loaded.sessionId, constraints: .init(maxWidth: 320)))
      XCTFail("Fixed high cannot be silently cleared by a cap")
    } catch let error as PigeonError { XCTAssertEqual(error.code, "decoder.quality_constraint_unsupported") }
    XCTAssertTrue(fixture.av.currentItem === accepted)
    try await fixture.host.selectVideoTrack(command: .init(sessionId: loaded.sessionId, trackId: nil))
    let auto = try XCTUnwrap((fixture.av.currentItem?.asset as? AVURLAsset)?.resourceLoader.delegate as? YlHlsResourceLoader)
    let autoMaster = String(data: read(auto, try auto.encodedAssetURL()).received, encoding: .utf8)!
    XCTAssertEqual(autoMaster.components(separatedBy: "#EXT-X-STREAM-INF:").count - 1, 2)
  }

  @MainActor
  func testRuntimeCapsClearRestoresAcceptedOriginalWithoutRefetch() async throws {
    let one = String(data: mpd, encoding: .utf8)!
    let high = "<Representation id=\"high\" bandwidth=\"2000\" codecs=\"avc1.64001f\" width=\"640\" height=\"360\"><SegmentTemplate initialization=\"init.mp4\" media=\"seg-$Number$.m4s\" duration=\"2\"/></Representation>"
    let data = Data(one.replacingOccurrences(of: "</AdaptationSet>", with: high + "</AdaptationSet>").utf8)
    let server = try DashHTTPServer(); defer { server.close() }
    server.handler = { _ in (200, [:], data) }
    let fixture = AppleHostFixture(); defer { fixture.host.close() }
    let loaded = try await fixture.host.load(request: AppleHostFixture.request("runtime", url: server.url("/movie.mpd").absoluteString, format: .dash, width: 320))
    let old = fixture.av.currentItem
    try await fixture.host.setVideoConstraints(command: .init(sessionId: loaded.sessionId, constraints: .init()))
    XCTAssertFalse(fixture.av.currentItem === old)
    XCTAssertEqual(fixture.host.sessionId, loaded.sessionId)
    XCTAssertEqual(fixture.host.acceptedVideoConstraints, .unconstrained)
    let loader = try XCTUnwrap((fixture.av.currentItem?.asset as? AVURLAsset)?.resourceLoader.delegate as? YlHlsResourceLoader)
    XCTAssertEqual(loader.videoCatalog?.tracks(at: 0).count, 2)
    XCTAssertEqual(server.requests.filter { $0.path == "/movie.mpd" }.count, 1)
    try await fixture.host.setVideoConstraints(command: .init(sessionId: loaded.sessionId, constraints: .init(maxWidth: 320)))
    let capped = try XCTUnwrap(fixture.av.currentItem)
    XCTAssertEqual(fixture.host.acceptedVideoConstraints.maxWidth, 320)
    fixture.host.suspend(); fixture.host.resume()
    try await AppleHostCharacterizations.waitFor { fixture.av.currentItem != nil && fixture.av.currentItem !== capped }
    try await fixture.host.setVideoConstraints(command: .init(sessionId: loaded.sessionId, constraints: .init()))
    let restored = try XCTUnwrap((fixture.av.currentItem?.asset as? AVURLAsset)?.resourceLoader.delegate as? YlHlsResourceLoader)
    XCTAssertEqual(restored.videoCatalog?.tracks(at: 0).count, 2)
    XCTAssertEqual(server.requests.filter { $0.path == "/movie.mpd" }.count, 1)
  }

  @MainActor
  func testLoadCapsRuntimeMutationFailsBeforeAcceptedIntentAndSurvivesRestore() async throws {
    let data = mpd
    let server = try DashHTTPServer(); defer { server.close() }
    server.handler = { _ in (200, [:], data) }
    let fixture = AppleHostFixture(); defer { fixture.host.close() }
    let loaded = try await fixture.host.load(request: AppleHostFixture.request("caps", url: server.url("/movie.mpd").absoluteString, format: .dash, width: 320))
    try await fixture.host.setVideoConstraints(command: .init(sessionId: loaded.sessionId, constraints: .init(maxWidth: 320)))
    do {
      try await fixture.host.setVideoConstraints(command: .init(sessionId: loaded.sessionId, constraints: .init(maxWidth: 160)))
      XCTFail("An infeasible cap must fail before acceptance")
    } catch let error as PigeonError { XCTAssertEqual(error.code, "decoder.quality_constraint_unsupported") }
    XCTAssertEqual(fixture.host.acceptedVideoConstraints.maxWidth, 320)
    let old = fixture.av.currentItem
    do {
      _ = try await fixture.host.load(request: AppleHostFixture.request("empty-candidate", url: server.url("/movie.mpd").absoluteString, format: .dash, width: 319))
      XCTFail("An ineligible replacement must not commit")
    } catch let error as PigeonError {
      XCTAssertEqual(error.code, "decoder.quality_constraint_unsupported")
    }
    XCTAssertTrue(fixture.av.currentItem === old)
    XCTAssertEqual(fixture.host.sessionId, loaded.sessionId)
    XCTAssertEqual(fixture.host.acceptedVideoConstraints.maxWidth, 320)
    fixture.host.suspend()
    do {
      try await fixture.host.setVideoConstraints(command: .init(sessionId: loaded.sessionId, constraints: .init()))
      XCTFail("Inactive changes require reload")
    } catch let error as PigeonError { XCTAssertEqual(error.code, "policy.video_constraints_reload_required") }
    fixture.host.resume()
    try await AppleHostCharacterizations.waitFor { fixture.av.currentItem != nil && fixture.av.currentItem !== old }
    let restored = try XCTUnwrap((fixture.av.currentItem?.asset as? AVURLAsset)?.resourceLoader.delegate as? YlHlsResourceLoader)
    XCTAssertEqual(restored.videoConstraints.maxWidth, 320)
    let next = try await fixture.host.load(request: AppleHostFixture.request("new", url: server.url("/movie.mpd").absoluteString, format: .dash))
    XCTAssertNotEqual(next.sessionId, loaded.sessionId)
    XCTAssertNil(fixture.host.acceptedVideoConstraints.maxWidth)
    try await fixture.host.stop()
    XCTAssertNil(fixture.host.acceptedVideoConstraints.maxWidth)
  }

  func testLoadCapsLoaderRejectsIneligibleCandidateBeforePublishingAssetAndRedactsErrors() throws {
    let data = mpd
    XCTAssertThrowsError(try YlPreparedHlsAsset(originURL: origin, isDash: true,
      videoConstraints: .init(maxWidth: nil, maxHeight: 179, maxBitrate: nil), headers: ["Authorization": "secret"],
      configuration: .init(map: [:]), cancellationToken: .init(),
      sessionConfiguration: DashLoaderProtocol.configuration { $0.respond(data) })) { error in
        let safe = YlAppleSafeDiagnostics.failure(error, scope: .command)
        XCTAssertEqual(safe.code, "decoder.quality_constraint_unsupported")
        XCTAssertTrue(safe.message.contains("constraints"))
        XCTAssertFalse(safe.message.contains("private")); XCTAssertFalse(safe.message.contains("secret"))
      }
    XCTAssertEqual(DashLoaderProtocol.captured.count, 1)
    let safe = YlAppleSafeDiagnostics.failure(NativePlayerError(category: "unsupported",
      code: "policy.video_constraints_reload_required", message: "https://private.test?token=secret"), scope: .command)
    XCTAssertEqual(safe.code, "policy.video_constraints_reload_required")
    XCTAssertTrue(safe.message.contains("Reload")); XCTAssertFalse(safe.retryable)
    XCTAssertFalse(safe.message.contains("private")); XCTAssertFalse(safe.message.contains("secret"))
  }

  @MainActor
  func testLoadCapsPixelAspectRatioRejectsAndRetiredFailureCannotPoisonNewItem() async throws {
    let data = mpd
    let replacement = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "h264_aac", withExtension: "mp4"))
    let prepared = try YlPreparedHlsAsset(originURL: origin, isDash: true,
      videoConstraints: .init(maxWidth: 320, maxHeight: 180, maxBitrate: nil), headers: [:],
      configuration: .init(map: [:]), cancellationToken: .init(),
      sessionConfiguration: DashLoaderProtocol.configuration { $0.respond(data) })
    let pixels = DashPixelOutput(width: 320, height: 180)
    CVBufferSetAttachment(pixels.buffer, kCVImageBufferPixelAspectRatioKey,
      [kCVImageBufferPixelAspectRatioHorizontalSpacingKey: 2, kCVImageBufferPixelAspectRatioVerticalSpacingKey: 1] as CFDictionary, .shouldPropagate)
    let output = AppleTestTexture()
    var tick: (() -> Void)?, failures: [String] = [], frames = 0
    let backend = YlAvPlayerBackend(playerId: 99,
      services: .init(platform: .current, textureOutput: output, makeDisplayDriver: { tick = $0; return AppleTestDisplay() }),
      configuration: .init(map: ["audioPolicy": "appManaged"]), makeVideoOutput: { _ in pixels }, emit: {
        if case .failure(let error) = $0.event { failures.append(error.code) }; if case .firstFrame = $0.event { frames += 1 }
      })
    defer { backend.dispose() }
    try backend.stagePreparedHls(source: .init(uri: origin.absoluteString, kind: .network, formatHint: .dash), prepared: prepared, resume: false)
    try backend.activate()
    XCTAssertNil(backend.copyPixelBuffer()?.takeRetainedValue())
    // Replace before the queued failure reaches main: it belongs to the old item.
    try backend.open(.init(uri: replacement.absoluteString, kind: .file, formatHint: .mp4))
    for _ in 0..<12 { await Task.yield() }
    XCTAssertTrue(failures.isEmpty, "Unexpected failures: \(failures)")
    XCTAssertNotNil(backend.copyPixelBuffer()?.takeRetainedValue())
    tick?()
    XCTAssertEqual(output.frames.count, 1); XCTAssertEqual(frames, 1)
  }

  @MainActor
  func testLoadCapsExactPixelBoundaryPublishesAndBackendRejectsChangedTuple() throws {
    let data = mpd
    let prepared = try YlPreparedHlsAsset(originURL: origin, isDash: true,
      videoConstraints: .init(maxWidth: 320, maxHeight: 180, maxBitrate: nil), headers: [:],
      configuration: .init(map: [:]), cancellationToken: .init(),
      sessionConfiguration: DashLoaderProtocol.configuration { $0.respond(data) })
    let pixels = DashPixelOutput(width: 320, height: 180), output = AppleTestTexture()
    var tick: (() -> Void)?, frames = 0
    let backend = YlAvPlayerBackend(playerId: 99,
      services: .init(platform: .current, textureOutput: output, makeDisplayDriver: { tick = $0; return AppleTestDisplay() }),
      configuration: .init(map: ["audioPolicy": "appManaged"]), makeVideoOutput: { _ in pixels }, emit: { if case .firstFrame = $0.event { frames += 1 } })
    defer { backend.dispose() }
    try backend.stagePreparedHls(source: .init(uri: origin.absoluteString, kind: .network, formatHint: .dash), prepared: prepared, resume: false)
    try backend.activate()
    XCTAssertNoThrow(try backend.setVideoConstraints(.init(maxWidth: 320, maxHeight: 180, maxBitrate: nil)))
    XCTAssertThrowsError(try backend.setVideoConstraints(.unconstrained))
    XCTAssertNotNil(backend.copyPixelBuffer()?.takeRetainedValue())
    tick?(); XCTAssertEqual(output.frames.count, 1); XCTAssertEqual(frames, 1)
    backend.stop(); XCTAssertNoThrow(try backend.setVideoConstraints(.unconstrained))
  }

  @MainActor
  func testLoadCapsLegacyNilOptionsCaptureOnMainAndPendingRestorationRejectsChanges() async throws {
    let data = mpd, held = expectation(description: "legacy candidate preparing")
    let release = DispatchSemaphore(value: 0); defer { release.signal() }
    let server = try DashHTTPServer(); defer { server.close() }
    server.handler = { [weak server] _ in if server?.requests.count == 1 { held.fulfill(); _ = release.wait(timeout: .now() + 6) }; return (200, [:], data) }
    let player = AVPlayer(), output = AppleTestTexture()
    let coordinator = YlAppleSessionCoordinator(playerId: 99,
      services: .init(platform: .current, textureOutput: output, makeDisplayDriver: { _ in AppleTestDisplay() }),
      configuration: .init(map: ["audioPolicy": "appManaged"]),
      textureOwner: .init(output: output, onFrame: { _ in }), avPlayer: player, emit: { _, _ in })
    defer { coordinator.dispose() }
    func load(_ source: YlAppleSourceDescriptor, _ id: String) async throws {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
        coordinator.load(.init(source: source), identity: .init(sessionId: id, loadRequestId: id),
          willCommit: { _ in }, didCommit: {}, didRollback: {}, completion: { continuation.resume(with: $0.mapError { $0 as Error }) })
      }
    }
    try await load(.init(uri: "https://origin.test/a.mp4", kind: .network, formatHint: .mp4), "old")
    try coordinator.executeSynchronous(.constraints(.init(maxWidth: 320, maxHeight: nil, maxBitrate: nil)))
    let pending = Task { try await load(.init(uri: server.url("/movie.mpd").absoluteString, kind: .network, formatHint: .dash), "dash") }
    await fulfillment(of: [held], timeout: 3)
    try coordinator.executeSynchronous(.constraints(.init(maxWidth: 640, maxHeight: nil, maxBitrate: nil)))
    release.signal(); try await pending.value
    XCTAssertEqual(coordinator.acceptedVideoConstraints.maxWidth, 320)
    XCTAssertEqual((player.currentItem?.asset as? AVURLAsset).flatMap { $0.resourceLoader.delegate as? YlHlsResourceLoader }?.videoConstraints.maxWidth, 320)
    coordinator.deactivate()
    coordinator.restoreAfterHardwareDecoderRollback(forcePlay: false)
    XCTAssertThrowsError(try coordinator.executeSynchronous(.constraints(.unconstrained))) { error in
      XCTAssertEqual((error as? NativePlayerError)?.code, "policy.video_constraints_reload_required")
    }
    XCTAssertNoThrow(try coordinator.executeSynchronous(.constraints(.init(maxWidth: 320, maxHeight: nil, maxBitrate: nil))))
    XCTAssertEqual(coordinator.acceptedVideoConstraints.maxWidth, 320)
    try await AppleHostCharacterizations.waitFor { coordinator.isActive }
    XCTAssertEqual(coordinator.acceptedVideoConstraints.maxWidth, 320)
  }

  @MainActor
  func testLoadCapsLateMetadataCannotRotatePublishedPixelsBeyondCapsOrErasePAR() async throws {
    for invalidMetadata in [false, true] {
      let data = mpd
      let prepared = try YlPreparedHlsAsset(originURL: origin, isDash: true,
        videoConstraints: .init(maxWidth: 640, maxHeight: 180, maxBitrate: nil), headers: [:],
        configuration: .init(map: [:]), cancellationToken: .init(),
        sessionConfiguration: DashLoaderProtocol.configuration { $0.respond(data) })
      let pixels = DashPixelOutput(width: 320, height: 180), output = AppleTestTexture()
      CVBufferSetAttachment(pixels.buffer, kCVImageBufferPixelAspectRatioKey,
        [kCVImageBufferPixelAspectRatioHorizontalSpacingKey: 2, kCVImageBufferPixelAspectRatioVerticalSpacingKey: 1] as CFDictionary, .shouldPropagate)
      var tick: (() -> Void)?, failures = 0
      var states: [YlNativeState] = []
      let backend = YlAvPlayerBackend(playerId: 99,
        services: .init(platform: .current, textureOutput: output, makeDisplayDriver: { tick = $0; return AppleTestDisplay() }),
        configuration: .init(map: ["audioPolicy": "appManaged"]), makeVideoOutput: { _ in pixels }, emit: { if case .failure = $0.event { failures += 1 }; if case .state(let state) = $0.event { states.append(state) } })
      defer { backend.dispose() }
      try backend.stagePreparedHls(source: .init(uri: origin.absoluteString, kind: .network, formatHint: .dash), prepared: prepared, resume: false)
      try backend.activate()
      tick?(); XCTAssertEqual(output.frames.count, 1)
      let plainMetadata = YlVideoGeometryResolver.resolve(encodedSize: .init(width: 320, height: 180), cleanAperture: nil, pixelAspectRatio: 1, rotationDegrees: 0)
      XCTAssertTrue(backend.applyMetadataGeometry(plainMetadata, hasVideoTracks: true))
      backend.emitState()
      XCTAssertEqual(states.last?.geometry?.pixelAspectRatio, 2)
      let metadata = YlVideoGeometryResolver.resolve(encodedSize: .init(width: 320, height: 180), cleanAperture: nil, pixelAspectRatio: 1, rotationDegrees: 90)
      XCTAssertFalse(backend.applyMetadataGeometry(invalidMetadata ? nil : metadata, hasVideoTracks: true))
      XCTAssertNil(backend.copyPixelBuffer()?.takeRetainedValue())
      tick?(); XCTAssertEqual(output.frames.count, 1)
      for _ in 0..<12 { await Task.yield() }
      XCTAssertEqual(failures, 1)
      XCTAssertFalse(states.contains { $0.geometry?.rotationDegrees == 90 })
    }
  }

  @MainActor
  func testLoadCapsRetainedDashCannotVetoLegacyMp4AfterFallbackChangesAcceptedTuple() async throws {
    let data = mpd
    let server = try DashHTTPServer(); defer { server.close() }
    server.handler = { _ in (200, [:], data) }
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("dash-caps-fallback-\(UUID().uuidString).mkv")
    try AppleHostCharacterizations.fixtureMedia().write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    let player = AVPlayer(), output = AppleTestTexture()
    var states: [YlNativeState] = []
    let coordinator = YlAppleSessionCoordinator(playerId: 99,
      services: .init(platform: .current, textureOutput: output, makeDisplayDriver: { _ in AppleTestDisplay() }),
      configuration: .init(map: ["audioPolicy": "appManaged"]),
      textureOwner: .init(output: output, onFrame: { _ in }), avPlayer: player,
      videoSessionFactory: DashPassiveVTFactory(), emit: { _, callback in if case .state(let state) = callback.event { states.append(state) } })
    defer { coordinator.dispose() }
    func load(_ source: YlAppleSourceDescriptor, _ id: String) async throws {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
        coordinator.load(.init(source: source), identity: .init(sessionId: id, loadRequestId: id),
          willCommit: { _ in }, didCommit: {}, didRollback: {}, completion: { continuation.resume(with: $0.mapError { $0 as Error }) })
      }
    }
    for (index, inherited) in [YlAppleVideoConstraints(maxWidth: 640, maxHeight: nil, maxBitrate: nil), .unconstrained].enumerated() {
      try await load(.init(uri: server.url("/movie.mpd").absoluteString, kind: .network, formatHint: .dash,
        loadOptions: .init(videoConstraints: .init(maxWidth: 320, maxHeight: nil, maxBitrate: nil))), "dash-\(index)")
      // Runtime changes are now prepared asynchronously; a new Load still owns its tuple.
      try await load(.init(uri: file.absoluteString, kind: .file, formatHint: .matroska,
        loadOptions: .init(videoConstraints: inherited)), "fallback-\(index)")
      coordinator.emitState()
      guard case .managedFallback? = states.last?.engine else { return XCTFail("The real fallback must be current before returning to AVPlayer") }
      XCTAssertEqual(coordinator.acceptedVideoConstraints, inherited)
      do {
        try await load(.init(uri: "https://origin.test/legacy.mp4", kind: .network, formatHint: .mp4), "legacy-\(index)")
      } catch let error as NativePlayerError {
        return XCTFail("Legacy MP4 Load failed with \(error.code)")
      }
      XCTAssertEqual(coordinator.identity?.sessionId, "legacy-\(index)")
      XCTAssertEqual(coordinator.acceptedVideoConstraints, inherited)
      XCTAssertEqual((player.currentItem?.asset as? AVURLAsset)?.url.absoluteString, "https://origin.test/legacy.mp4")
      XCTAssertEqual(player.currentItem?.preferredMaximumResolution.width, inherited.maxWidth.map(CGFloat.init) ?? 0)
    }
  }

  @MainActor
  func testHeaderedHlsRestoreKeepsLatestPreferencesWhileNewLoadKeepsCapturedTuple() async throws {
    let original = YlAppleVideoConstraints(maxWidth: 320, maxHeight: nil, maxBitrate: nil)
    for restoring in [true, false] {
      for changed in [YlAppleVideoConstraints(maxWidth: 640, maxHeight: nil, maxBitrate: nil), .unconstrained] {
        let held = expectation(description: "HLS preflight held")
        let release = DispatchSemaphore(value: 0); defer { release.signal() }
        let server = try DashHTTPServer(); defer { server.close() }
        let manifest = Data("#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\nsegment.ts\n#EXT-X-ENDLIST\n".utf8)
        server.handler = { [weak server] request in
          if request.path == "/master.m3u8", server?.requests.filter({ $0.path == "/master.m3u8" }).count == 2 {
            held.fulfill(); _ = release.wait(timeout: .now() + 6)
          }
          return (200, ["Content-Type": "application/vnd.apple.mpegurl"], manifest)
        }
        let player = AVPlayer(), output = AppleTestTexture()
        let coordinator = YlAppleSessionCoordinator(playerId: 99,
          services: .init(platform: .current, textureOutput: output, makeDisplayDriver: { _ in AppleTestDisplay() }),
          configuration: .init(map: ["audioPolicy": "appManaged"]),
          textureOwner: .init(output: output, onFrame: { _ in }), avPlayer: player, emit: { _, _ in })
        defer { coordinator.dispose() }
        func load(_ source: YlAppleSourceDescriptor, _ id: String) async throws {
          try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            coordinator.load(.init(source: source), identity: .init(sessionId: id, loadRequestId: id),
              willCommit: { _ in }, didCommit: {}, didRollback: {}, completion: { continuation.resume(with: $0.mapError { $0 as Error }) })
          }
        }
        var source = YlAppleSourceDescriptor(uri: server.url("/master.m3u8").absoluteString, kind: .network,
          formatHint: .hls, headers: ["X-Client": "ordinary"], loadOptions: .init(videoConstraints: original))
        try await load(source, "accepted")
        let oldItem = try XCTUnwrap(player.currentItem)
        XCTAssertEqual(oldItem.preferredMaximumResolution.width, 320)
        if restoring { coordinator.deactivate() }
        source.loadOptions = nil
        let pending = Task {
          if restoring {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
              coordinator.beginActivation(forcePlay: false, willCommit: { _ in }, didCommit: {}, didRollback: {},
                completion: { continuation.resume(with: $0.mapError { $0 as Error }) })
            }
          } else { try await load(source, "new-load") }
        }
        await fulfillment(of: [held], timeout: 3)
        XCTAssertNoThrow(try coordinator.executeSynchronous(.constraints(changed)))
        XCTAssertEqual(coordinator.acceptedVideoConstraints, changed)
        release.signal(); try await pending.value
        let expected = restoring ? changed : original
        XCTAssertEqual(coordinator.acceptedVideoConstraints, expected)
        XCTAssertEqual(player.currentItem?.preferredMaximumResolution.width, expected.maxWidth.map(CGFloat.init) ?? 0)
        XCTAssertFalse(player.currentItem === oldItem)
        XCTAssertEqual(coordinator.identity?.sessionId, restoring ? "accepted" : "new-load")
      }
    }
  }

  func testProxyRequestTimingRetainsTerminalOwnershipUntilObserverReturns() throws {
    let server = try DashHTTPServer(); defer { server.close() }
    server.handler = { _ in (200, ["X-Yl-Request-Id": "19"], Data([1, 2])) }
    let entered = expectation(description: "terminal observer entered")
    let release = DispatchSemaphore(value: 0); defer { release.signal() }
    YlHlsMediaProxy.diagnosticRequestObserver = { _ in
      entered.fulfill(); _ = release.wait(timeout: .now() + 4)
    }
    defer { YlHlsMediaProxy.diagnosticRequestObserver = nil }
    let proxy = try YlHlsMediaProxy(originURL: server.url("/media"), headers: [:], configuration: .init(map: [:]))
    defer { proxy.cancelAll() }
    let done = expectation(description: "downstream finished")
    URLSession.shared.dataTask(with: try proxy.proxyURL(for: server.url("/media"))) { _, _, _ in done.fulfill() }.resume()
    wait(for: [entered], timeout: 3)
    XCTAssertEqual(proxy.diagnosticSnapshot["activeTasks"], 0)
    XCTAssertEqual(proxy.diagnosticSnapshot["activeRequestTraces"], 1)
    let capture = try XCTUnwrap(YlHlsMediaProxy.diagnosticRequestCapture)
    capture.stop()
    XCTAssertNil(capture.makeTrace(proxyID: "stopped", requestID: 99))
    proxy.cancelAll()
    XCTAssertFalse(capture.wait(timeout: 0.01), "Sealed is not the same as delivered")
    release.signal()
    XCTAssertTrue(capture.wait(timeout: 2))
    XCTAssertEqual(proxy.diagnosticSnapshot["activeRequestTraces"], 0)
    wait(for: [done], timeout: 3)
  }

  func testProxyResourceTokenIsStableOnlyWithinOneProxy() throws {
    let server = try DashHTTPServer(); defer { server.close() }
    server.handler = { _ in (200, [:], Data([1, 2])) }
    let lock = NSLock(); var rows: [[String: Any]] = []
    YlHlsMediaProxy.diagnosticRequestObserver = { row in lock.withLock { rows.append(row) } }
    defer { YlHlsMediaProxy.diagnosticRequestObserver = nil }
    let origin = server.url("/private?credential=secret")
    let first = try YlHlsMediaProxy(originURL: origin, headers: [:], configuration: .init(map: [:]))
    let second = try YlHlsMediaProxy(originURL: origin, headers: [:], configuration: .init(map: [:]))
    defer { first.cancelAll(); second.cancelAll() }
    var tokens: [String] = []
    for (proxy, target) in [(first, origin), (first, origin), (first, server.url("/other")), (second, origin)] {
      let done = expectation(description: "resource observation")
      URLSession.shared.dataTask(with: try proxy.proxyURL(for: target)) { data, _, error in
        XCTAssertNil(error); XCTAssertEqual(data, Data([1, 2])); done.fulfill()
      }.resume()
      wait(for: [done], timeout: 3)
      XCTAssertTrue(try XCTUnwrap(YlHlsMediaProxy.diagnosticRequestCapture).wait(timeout: 2))
      let row = try XCTUnwrap(lock.withLock { rows.last })
      let token = try XCTUnwrap(row["resourceToken"] as? String)
      XCTAssertEqual(token.count, 64)
      XCTAssertTrue(token.allSatisfy { "0123456789abcdef".contains($0) })
      tokens.append(token)
      let serialized = String(decoding: try JSONSerialization.data(withJSONObject: row), as: UTF8.self)
      for secret in ["secret", "credential", "private", "http:"] { XCTAssertFalse(serialized.contains(secret)) }
    }
    XCTAssertEqual(rows.count, 4)
    XCTAssertEqual(tokens[0], tokens[1], "Same URL within one proxy must be comparable")
    XCTAssertNotEqual(tokens[0], tokens[2], "Different resources must remain distinct")
    XCTAssertNotEqual(tokens[0], tokens[3], "Tokens must not link separate proxies")
  }

  private func halfClosedClient(_ url: URL, done: XCTestExpectation) -> NWConnection {
    let client = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: UInt16(url.port!))!, using: .tcp)
    let ready = expectation(description: "half closed client ready")
    client.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
    client.start(queue: .global()); wait(for: [ready], timeout: 2)
    var payload = Data()
    func read() {
      client.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, complete, error in
        XCTAssertNil(error)
        if let data { payload.append(data) }
        if complete || error != nil {
          XCTAssertEqual(Data(payload.suffix(2)), Data([1, 2])); done.fulfill()
        } else { read() }
      }
    }
    read()
    client.send(content: Data("GET \(url.path) HTTP/1.1\r\nHost: owned\r\nConnection: close\r\n\r\n".utf8),
      contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { XCTAssertNil($0) })
    return client
  }

  func testQueuedHalfClosedRequestReceivesResponseAfterSlotRelease() throws {
    let server = try DashHTTPServer(); defer { server.close() }
    let held = expectation(description: "first upstream slot held")
    let release = DispatchSemaphore(value: 0); defer { release.signal() }
    server.handler = { request in
      if request.path == "/held" { held.fulfill(); XCTAssertEqual(release.wait(timeout: .now() + 6), .success) }
      return (200, [:], Data([1, 2]))
    }
    let proxy = try YlHlsMediaProxy(originURL: server.url("/held"), headers: [:], configuration: .init(map: [:]), sessionFactory: { config, delegate, queue in
      config.httpMaximumConnectionsPerHost = 1
      return URLSession(configuration: config, delegate: delegate, delegateQueue: queue)
    })
    defer { proxy.cancelAll() }
    let firstDone = expectation(description: "first body")
    let first = halfClosedClient(try proxy.proxyURL(for: server.url("/held")), done: firstDone); defer { first.cancel() }
    wait(for: [held], timeout: 2)
    let secondDone = expectation(description: "queued half closed body")
    let second = halfClosedClient(try proxy.proxyURL(for: server.url("/queued")), done: secondDone); defer { second.cancel() }
    let admitted = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in proxy.diagnosticSnapshot["activeTasks"] == 2 }, object: nil)
    wait(for: [admitted], timeout: 2)
    XCTAssertEqual(server.requests.map(\.path), ["/held"])
    release.signal(); wait(for: [firstDone, secondDone], timeout: 3)
    XCTAssertEqual(server.requests.map(\.path), ["/held", "/queued"])
    let drained = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
      proxy.diagnosticSnapshot["activeConnections"] == 0 && proxy.diagnosticSnapshot["activeTasks"] == 0 && proxy.diagnosticSnapshot["connectionDeadlines"] == 0
    }, object: nil)
    wait(for: [drained], timeout: 2)
  }

  func testHalfClosedClientReceivesCompleteDirectAndProxyResponses() throws {
    let server = try DashHTTPServer(); defer { server.close() }
    server.handler = { _ in (200, [:], Data([1, 2, 3, 4])) }
    let lock = NSLock(); var traces: [[String: Any]] = []
    YlHlsMediaProxy.diagnosticRequestObserver = { row in lock.withLock { traces.append(row) } }
    defer { YlHlsMediaProxy.diagnosticRequestObserver = nil }
    let proxy = try YlHlsMediaProxy(originURL: server.url("/half-close"), headers: [:], configuration: .init(map: [:]))
    defer { proxy.cancelAll() }
    var observations: [[String: Any]] = []
    for proxied in [false, true] {
      let release = DispatchSemaphore(value: 0)
      defer { release.signal() }
      if proxied {
        // Hold only the response, after admission; isolate EOF from success.
        server.handler = { _ in
          XCTAssertEqual(release.wait(timeout: .now() + 8), .success)
          return (200, [:], Data([1, 2, 3, 4]))
        }
      }
      let url = try proxied ? proxy.proxyURL(for: server.url("/half-close")) : server.url("/half-close")
      let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: UInt16(url.port!))!, using: .tcp)
      defer { connection.cancel() }
      let ready = expectation(description: "half close ready")
      connection.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
      connection.start(queue: .global()); wait(for: [ready], timeout: 2)
      let received = expectation(description: "read side remains open after write EOF")
      var payload = Data(); var receiveFailed = false
      func read() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, complete, error in
          if let data { payload.append(data) }
          if complete || error != nil { receiveFailed = error != nil; received.fulfill() }
          else { read() }
        }
      }
      read()
      if proxied { DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { release.signal() } }
      connection.send(content: Data("GET \(url.path) HTTP/1.1\r\nHost: owned\r\nConnection: close\r\n\r\n".utf8),
        contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { XCTAssertNil($0) })
      wait(for: [received], timeout: 4)
      if !proxied {
        XCTAssertFalse(receiveFailed)
        XCTAssertEqual(Data(payload.suffix(4)), Data([1, 2, 3, 4]))
      } else {
        XCTAssertTrue(try XCTUnwrap(YlHlsMediaProxy.diagnosticRequestCapture).wait(timeout: 2))
        let row = try XCTUnwrap(lock.withLock { traces.first })
        XCTAssertEqual(row["cancelCause"] as? Int, 0)
        XCTAssertEqual(row["outcome"] as? Double, 0)
        XCTAssertFalse(receiveFailed)
        XCTAssertEqual(Data(payload.suffix(4)), Data([1, 2, 3, 4]))
        // A response delayed beyond write EOF must still be delivered.
      }
      observations.append(["proxied": proxied, "receivedBytes": payload.count,
        "receivedExpectedBody": Data(payload.suffix(4)) == Data([1, 2, 3, 4]),
        "receiveFailed": receiveFailed, "clientReadSideKeptOpen": true])
    }
    let evidence: [String: Any] = ["scenario": "same-write-half-close-direct-and-proxy",
      "observations": observations, "traces": lock.withLock { traces },
      "halfCloseSupportAccepted": false, "historicalCauseProven": false, "capabilityAccepted": false]
    let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: evidence, options: [.sortedKeys]), uniformTypeIdentifier: "public.json")
    attachment.name = "half-close-direction-evidence"; attachment.lifetime = .keepAlways
    XCTContext.runActivity(named: "Write EOF does not establish loss of response interest") { $0.add(attachment) }
  }

  func testProxyDeadlineReclaimsSilentClosedAndNonReadingClients() throws {
    var samples: [[String: Any]] = []
    for mode in 0..<4 {
      let server = try DashHTTPServer(); defer { server.close() }
      let entered = mode == 2 ? nil : expectation(description: "upstream entered")
      let release = DispatchSemaphore(value: 0); defer { release.signal() }
      server.handler = { _ in
        entered?.fulfill()
        if mode != 3 { _ = release.wait(timeout: .now() + 6) }
        return (200, [:], mode == 3 ? Data(repeating: 7, count: 8 * 1024 * 1024) : Data([1, 2]))
      }
      let lock = NSLock(); var rows: [[String: Any]] = []
      YlHlsMediaProxy.diagnosticRequestObserver = { row in lock.withLock { rows.append(row) } }
      defer { YlHlsMediaProxy.diagnosticRequestObserver = nil }
      let proxy = try YlHlsMediaProxy(originURL: server.url("/held"), headers: [:],
        configuration: .init(map: ["connectTimeoutMs": 80, "readTimeoutMs": 420]), sessionFactory: { config, delegate, queue in
          // Force the independent proxy deadline, not Foundation's timeout.
          config.timeoutIntervalForRequest = 30; config.timeoutIntervalForResource = 30
          return URLSession(configuration: config, delegate: delegate, delegateQueue: queue)
        })
      defer { proxy.cancelAll() }
      let url = try proxy.proxyURL(for: server.url("/held"))
      let client = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: UInt16(url.port!))!, using: .tcp)
      defer { client.cancel() }
      let ready = expectation(description: "deadline client ready")
      client.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
      let started = ProcessInfo.processInfo.systemUptime
      client.start(queue: .global()); wait(for: [ready], timeout: 2)
      let request = mode == 2 ? "GET /" : "GET \(url.path) HTTP/1.1\r\nHost: owned\r\n\r\n"
      client.send(content: Data(request.utf8), completion: .contentProcessed { XCTAssertNil($0) })
      if let entered { wait(for: [entered], timeout: 2) }
      if mode == 1 { client.cancel() }
      let drained = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
        proxy.diagnosticSnapshot["activeConnections"] == 0 && proxy.diagnosticSnapshot["activeTasks"] == 0 && proxy.diagnosticSnapshot["connectionDeadlines"] == 0
      }, object: nil)
      wait(for: [drained], timeout: 2)
      XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - started, 2.5)
      XCTAssertTrue(try XCTUnwrap(YlHlsMediaProxy.diagnosticRequestCapture).wait(timeout: 2))
      let captured = lock.withLock { rows }
      XCTAssertEqual(captured.count, mode == 2 ? 0 : 1)
      if mode == 0 { XCTAssertEqual(captured.first?["cancelCause"] as? Int, 4) }
      samples.append(["mode": mode, "elapsed": ProcessInfo.processInfo.systemUptime - started,
        "snapshot": proxy.diagnosticSnapshot, "traces": captured])
    }
    let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: ["samples": samples, "capabilityAccepted": false], options: [.sortedKeys]), uniformTypeIdentifier: "public.json")
    attachment.name = "bounded-connection-reclamation"; attachment.lifetime = .keepAlways
    XCTContext.runActivity(named: "Independent deadline reclaims stalled exchanges") { $0.add(attachment) }
  }

  func testProxyRequestTimingRecordsRealCancellationBeforeUpstreamResponse() throws {
    for downstream in [false, true] {
      let key = Data(UUID().uuidString.utf8)
      let server = try DashHTTPServer(connectionKey: key); defer { server.close() }
      let entered = expectation(description: "upstream entered")
      let release = DispatchSemaphore(value: 0); defer { release.signal() }
      server.handler = { _ in
        entered.fulfill(); _ = release.wait(timeout: .now() + 4)
        return (200, ["X-Yl-Request-Id": "18"], Data([1, 2]))
      }
      let capturedLock = NSLock(); var captured: [[String: Any]] = []
      var connectionRows: [[String: Any]] = []
      YlHlsMediaProxy.beginDiagnosticConnectionCapture(key: key,
        connections: { row in capturedLock.withLock { connectionRows.append(row) } },
        requests: { row in capturedLock.withLock { captured.append(row) } })
      defer { YlHlsMediaProxy.diagnosticRequestObserver = nil }
      let proxy = try YlHlsMediaProxy(originURL: server.url("/media"), headers: [:], configuration: .init(map: ["connectTimeoutMs": 80, "readTimeoutMs": 420]), sessionFactory: { config, delegate, queue in
        config.timeoutIntervalForRequest = 30; config.timeoutIntervalForResource = 30
        return URLSession(configuration: config, delegate: delegate, delegateQueue: queue)
      })
      defer { proxy.cancelAll() }
      let done = expectation(description: "cancelled downstream")
      let client = URLSession.shared.dataTask(with: try proxy.proxyURL(for: server.url("/media"))) { _, _, error in
        XCTAssertNotNil(error); done.fulfill()
      }
      client.resume()
      wait(for: [entered], timeout: 3)
      if downstream { client.cancel() } else { proxy.cancelAll() }
      wait(for: [done], timeout: 3)
      XCTAssertTrue(try XCTUnwrap(YlHlsMediaProxy.diagnosticRequestCapture).wait(timeout: 2))
      release.signal()
      let rows = capturedLock.withLock { captured }
      XCTAssertEqual(rows.count, 1)
      XCTAssertEqual(rows.first?["outcome"] as? Double, 1)
      XCTAssertEqual(rows.first?["version"] as? Int, 7)
      if rows.first?["cancelCause"] as? Int == 3 {
        XCTAssertTrue([1, 3].contains(rows.first?["cancelSource"] as? Int ?? -1))
        XCTAssertEqual(rows.first?["cancelErrorDomain"] as? Int, 1)
        XCTAssertNotEqual(rows.first?["cancelErrorCode"] as? Int, 0)
      } else {
        XCTAssertEqual(rows.first?["cancelSource"] as? Int, 0)
        XCTAssertEqual(rows.first?["cancelErrorDomain"] as? Int, 0)
        XCTAssertEqual(rows.first?["cancelErrorCode"] as? Int, 0)
      }
      if downstream {
        XCTAssertTrue([3, 4].contains(rows.first?["cancelCause"] as? Int ?? -1))
      } else { XCTAssertEqual(rows.first?["cancelCause"] as? Int, 1) }
      XCTAssertNil(rows.first?["response"])
      XCTAssertNil(rows.first?["upstreamComplete"])
      XCTAssertNotNil(rows.first?["taskComplete"])
      XCTAssertEqual(rows.first?["taskOutcome"] as? Int, 1)
      XCTAssertNotNil(rows.first?["downstreamTerminal"])
      XCTAssertNotNil(rows.first?["metrics"] as? [String: Any], "Cancellation must retain real late Foundation metrics")
      let connectionRow = try XCTUnwrap(capturedLock.withLock { connectionRows.first })
      let links = try XCTUnwrap(connectionRow["transactions"] as? [[String: Any]])
      XCTAssertEqual(links.count, 1)
      let linked = try XCTUnwrap(links.first?["connectionToken"] as? String)
      XCTAssertEqual(linked, try XCTUnwrap(server.requests.first?.connectionToken))
      XCTAssertEqual(server.requests.first?.headers["x-yl-trace-id"], rows.first?["correlationID"] as? String)
      XCTAssertEqual(links.first?["responsePresent"] as? Bool, false)
      XCTAssertEqual(links.first?["endpointFields"] as? Int, 15)
      let evidence: [String: Any] = ["trace": rows[0], "transactionConnections": connectionRow,
        "parsedServerConnectionTokens": [linked], "downstreamCancelled": downstream,
        "serverParsedBeforeCancellation": true, "capabilityAccepted": false]
      let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: evidence, options: [.sortedKeys]), uniformTypeIdentifier: "public.json")
      attachment.name = "cancel-before-response-connection-\(downstream)"; attachment.lifetime = .keepAlways
      XCTContext.runActivity(named: "Cancellation after proven server receipt") { $0.add(attachment) }

    }
  }


  func testProxyErrorSourceFreezesBeforeLateCallbackAndTaskSettlement() throws {
    let cases: [(Int, NWError?, Int, Int)] = [
      (1, .posix(.ECONNRESET), 1, 54), (2, .dns(-65538), 2, -65538),
      (3, .tls(-9806), 3, -9806), (3, nil, 4, 0)
    ]
    for (source, error, domain, code) in cases {
      var rows: [[String: Any]] = []
      let trace = YlHlsProxyRequestTrace(proxyID: "test-proxy", requestID: 1,
        resourceToken: String(repeating: "a", count: 64)) { rows.append($0) }
      trace.attachTask(); trace.body(bytes: 8)
      trace.finish(outcome: 1, cancelCause: 3, cancelSource: source, error: error)
      trace.finish(outcome: 1, cancelCause: 3, cancelSource: 1, error: .posix(.EBADF))
      trace.finish(outcome: 0); trace.body(bytes: 20)
      XCTAssertTrue(rows.isEmpty)
      trace.taskCompleted(outcome: 1); trace.taskCompleted(outcome: 0)
      XCTAssertEqual(rows.count, 1)
      XCTAssertEqual(rows[0]["cancelSource"] as? Int, source)
      XCTAssertEqual(rows[0]["cancelErrorDomain"] as? Int, domain)
      XCTAssertEqual(rows[0]["cancelErrorCode"] as? Int, code)
      XCTAssertEqual(rows[0]["bodyBytes"] as? Double, 8)
      XCTAssertEqual(rows[0]["taskOutcome"] as? Int, 1)
      XCTAssertEqual(rows[0]["outcome"] as? Double, 1)
      XCTAssertEqual(Set(rows[0].keys).intersection(["error", "localizedDescription", "url"]), [])
    }
  }

  func testProxyResetRecordsRealLoopbackErrorAndReclaimsTask() throws {
    let server = try DashHTTPServer(); defer { server.close() }
    let entered = expectation(description: "upstream held for real downstream reset")
    let release = DispatchSemaphore(value: 0); defer { release.signal() }
    server.handler = { _ in
      entered.fulfill(); _ = release.wait(timeout: .now() + 5)
      return (200, [:], Data([1, 2]))
    }
    let lock = NSLock(); var rows: [[String: Any]] = []
    YlHlsMediaProxy.diagnosticRequestObserver = { row in lock.withLock { rows.append(row) } }
    defer { YlHlsMediaProxy.diagnosticRequestObserver = nil }
    let proxy = try YlHlsMediaProxy(originURL: server.url("/held"), headers: [:], configuration: .init(map: [:]))
    defer { proxy.cancelAll() }
    let url = try proxy.proxyURL(for: server.url("/held"))
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    XCTAssertGreaterThanOrEqual(fd, 0); guard fd >= 0 else { return }
    var open = true; defer { if open { Darwin.close(fd) } }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); address.sin_family = sa_family_t(AF_INET)
    address.sin_port = UInt16(url.port!).bigEndian; address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    let connected = withUnsafePointer(to: &address) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    XCTAssertEqual(connected, 0); guard connected == 0 else { return }
    let request = Data("GET \(url.path) HTTP/1.1\r\nHost: owned\r\n\r\n".utf8)
    XCTAssertEqual(request.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }, request.count)
    wait(for: [entered], timeout: 3)
    var reset = linger(l_onoff: 1, l_linger: 0)
    XCTAssertEqual(setsockopt(fd, SOL_SOCKET, SO_LINGER, &reset, socklen_t(MemoryLayout<linger>.size)), 0)
    Darwin.close(fd); open = false
    XCTAssertTrue(try XCTUnwrap(YlHlsMediaProxy.diagnosticRequestCapture).wait(timeout: 3))
    let captured = lock.withLock { rows }
    XCTAssertEqual(captured.count, 1)
    let row = try XCTUnwrap(captured.first)
    XCTAssertEqual(row["outcome"] as? Double, 1)
    XCTAssertEqual(row["cancelCause"] as? Int, 3)
    XCTAssertTrue([1, 3].contains(row["cancelSource"] as? Int ?? -1), "OS callback order is not fixed")
    XCTAssertEqual(row["cancelErrorDomain"] as? Int, 1)
    XCTAssertEqual(row["cancelErrorCode"] as? Int, 54)
    XCTAssertEqual(row["taskOutcome"] as? Int, 1)
    XCTAssertEqual(proxy.diagnosticSnapshot["activeTasks"], 0)
    XCTAssertEqual(proxy.diagnosticSnapshot["activeConnections"], 0)
    XCTAssertEqual(proxy.diagnosticSnapshot["connectionDeadlines"], 0)
    let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]), uniformTypeIdentifier: "public.json")
    attachment.name = "loopback-reset-error-source"; attachment.lifetime = .keepAlways
    XCTContext.runActivity(named: "Real reset records first observed error callback") { $0.add(attachment) }
  }

  func testProxyRequestTimingSealsCancellationAndIgnoresLateSendCompletion() {
    var rows: [[String: Any]] = []
    let trace = YlHlsProxyRequestTrace(proxyID: "test-proxy", requestID: 1) { rows.append($0) }
    trace.attachTask()
    trace.response(status: 200, serverID: -1)
    trace.body(bytes: 8)
    let start = trace.enqueue()
    trace.finish(outcome: 1)
    trace.sent(started: start, bytes: 8, failed: false)
    trace.point("upstreamComplete")
    trace.finish(outcome: 1, cancelCause: 1)
    trace.finish(outcome: 0)
    XCTAssertTrue(rows.isEmpty, "Cancellation delivery waits for task settlement, not late sends")
    trace.taskCompleted(outcome: 1)
    trace.taskCompleted(outcome: 0)
    XCTAssertEqual(rows.count, 1)
    XCTAssertEqual(rows[0]["cancelCause"] as? Int, 4)
    XCTAssertEqual(rows[0]["taskOutcome"] as? Int, 1)
    XCTAssertEqual(rows[0]["outcome"] as? Double, 1)
    XCTAssertEqual(rows[0]["sendCount"] as? Double, 1)
    XCTAssertEqual(rows[0]["sendCompletions"] as? Double, 0)
    XCTAssertNil(rows[0]["serverRequestID"])
    XCTAssertNil(rows[0]["upstreamComplete"])
    XCTAssertEqual(rows[0]["sentBodyBytes"] as? Double, 0)
  }

  func testProxyCancellationCauseIsFixedBeforeDeferredObserverDelivery() throws {
    let ownership = NSLock()
    var rows: [[String: Any]] = []
    let trace = YlHlsProxyRequestTrace(proxyID: "owned", requestID: 1) { row in
      let unlocked = ownership.try()
      XCTAssertTrue(unlocked, "Observer must run after releasing proxy ownership")
      if unlocked { ownership.unlock() }
      rows.append(row)
    }
    trace.attachTask()
    trace.taskCompleted(outcome: 1)
    ownership.lock()
    let deliver = trace.prepareFinish(outcome: 1, cancelCause: 1)
    XCTAssertTrue(rows.isEmpty)
    ownership.unlock()
    trace.finish(outcome: 1, cancelCause: 4)
    XCTAssertTrue(rows.isEmpty, "Competing close cannot deliver or overwrite the reserved terminal row")
    try XCTUnwrap(deliver)()
    XCTAssertEqual(rows.count, 1)
    XCTAssertEqual(rows[0]["cancelCause"] as? Int, 1)
  }

  func testProxyPreparedCancellationStillWaitsForTaskSettlement() {
    var rows: [[String: Any]] = []
    let trace = YlHlsProxyRequestTrace(proxyID: "owned", requestID: 1) { rows.append($0) }
    trace.attachTask()
    XCTAssertNil(trace.prepareFinish(outcome: 1, cancelCause: 1))
    trace.finish(outcome: 1, cancelCause: 3, cancelSource: 1, error: .posix(.ECONNRESET))
    XCTAssertTrue(rows.isEmpty)
    trace.taskCompleted(outcome: 1)
    trace.taskCompleted(outcome: 1)
    XCTAssertEqual(rows.count, 1)
    XCTAssertEqual(rows[0]["cancelCause"] as? Int, 1)
    XCTAssertEqual(rows[0]["taskOutcome"] as? Int, 1)
  }

  func testProxyTransactionDurationPreservesUnavailableAndInvalidDates() {
    let start = Date(timeIntervalSince1970: 100)
    XCTAssertEqual(YlHlsProxyRequestTrace.intervalState(from: nil, to: start), 1)
    XCTAssertEqual(YlHlsProxyRequestTrace.intervalState(from: start, to: nil), 2)
    XCTAssertEqual(YlHlsProxyRequestTrace.intervalState(from: nil, to: nil), 3)
    XCTAssertEqual(YlHlsProxyRequestTrace.intervalState(from: start, to: start.addingTimeInterval(-1)), 4)
    XCTAssertEqual(YlHlsProxyRequestTrace.intervalState(from: start, to: Date(timeIntervalSince1970: .infinity)), 4)
    XCTAssertEqual(YlHlsProxyRequestTrace.intervalState(from: start, to: start), 0)
    XCTAssertTrue(YlHlsProxyRequestTrace.reportedByteCount(-1) is NSNull)
    XCTAssertTrue(YlHlsProxyRequestTrace.reportedByteCount(Int64.min) is NSNull)
    XCTAssertEqual(YlHlsProxyRequestTrace.reportedByteCount(0) as? Int64, 0)
    XCTAssertEqual(YlHlsProxyRequestTrace.reportedByteCount(Int64.max) as? Int64, Int64.max)
    XCTAssertNil(YlHlsProxyRequestTrace.interval(from: nil, to: start))
    XCTAssertNil(YlHlsProxyRequestTrace.interval(from: start, to: nil))
    XCTAssertNil(YlHlsProxyRequestTrace.interval(from: start, to: start.addingTimeInterval(-1)))
    XCTAssertNil(YlHlsProxyRequestTrace.interval(from: start, to: Date(timeIntervalSince1970: .infinity)))
    XCTAssertEqual(YlHlsProxyRequestTrace.interval(from: start, to: start), 0)
    XCTAssertEqual(YlHlsProxyRequestTrace.interval(from: start, to: start.addingTimeInterval(2)), 2)
  }

  func testProxyRequestTimingCorrelatesOwnedServerWithoutResourceIdentity() throws {
    let server = try DashHTTPServer(); defer { server.close() }
    server.handler = { _ in (200, ["X-Yl-Request-Id": "17"], Data([1, 2, 3, 4])) }
    let boundary = expectation(description: "one request boundary")
    let capturedLock = NSLock()
    var captured: [[String: Any]] = []
    YlHlsMediaProxy.diagnosticRequestObserver = { row in
      capturedLock.withLock { captured.append(row) }; boundary.fulfill()
    }
    defer { YlHlsMediaProxy.diagnosticRequestObserver = nil }
    let proxy = try YlHlsMediaProxy(originURL: server.url("/private?token=secret"),
      headers: ["Authorization": "secret"], configuration: .init(map: [:]))
    defer { proxy.cancelAll() }
    let bodyDone = expectation(description: "proxied body")
    // Keep the downstream connection alive until proxy EOF. URLSession may
    // close as soon as Content-Length bytes arrive, before upstream completion.
    let url = try proxy.proxyURL(for: server.url("/private?token=secret"))
    let client = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: UInt16(url.port!))!, using: .tcp)
    defer { client.cancel() }
    let ready = expectation(description: "downstream ready")
    client.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
    client.start(queue: DispatchQueue(label: "proxy.metrics.test.client"))
    wait(for: [ready], timeout: 2)
    var payload = Data()
    func receive() {
      client.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, complete, error in
        XCTAssertNil(error)
        if let data { payload.append(data) }
        if complete || error != nil {
          XCTAssertEqual(Data(payload.suffix(4)), Data([1, 2, 3, 4])); bodyDone.fulfill()
        } else { receive() }
      }
    }
    receive()
    client.send(content: Data("GET \(url.path) HTTP/1.1\r\nHost: owned\r\n\r\n".utf8),
      completion: .contentProcessed { XCTAssertNil($0) })
    wait(for: [bodyDone, boundary], timeout: 4)
    let rows = capturedLock.withLock { captured }
    XCTAssertEqual(rows.count, 1)
    guard let row = rows.first else { return }
    XCTAssertEqual(row["serverRequestID"] as? Double, 17)
    XCTAssertEqual(row["bodyBytes"] as? Double, 4)
    XCTAssertEqual(row["sentBodyBytes"] as? Double, 4)
    XCTAssertEqual(row["outcome"] as? Double, 0)
    let metrics = try XCTUnwrap(row["metrics"] as? [String: Any])
    let transactions = try XCTUnwrap(metrics["transactions"] as? [[String: Any]])
    XCTAssertEqual(transactions.count, 1)
    XCTAssertEqual(metrics["transactionCount"] as? Int, 1)
    XCTAssertNotNil(transactions.first?["responseSeconds"] as? Double)
    for (before, after) in [("admission", "response"), ("response", "firstBody"),
      ("firstBody", "lastBody"), ("lastBody", "upstreamComplete"),
      ("lastSendComplete", "terminal"), ("upstreamComplete", "terminal")] {
      XCTAssertLessThanOrEqual(try XCTUnwrap(row[before] as? Double), try XCTUnwrap(row[after] as? Double))
    }
    let serialized = String(decoding: try JSONSerialization.data(withJSONObject: row), as: UTF8.self)
    for secret in ["secret", "private", "Authorization", "http:"] { XCTAssertFalse(serialized.contains(secret)) }
    proxy.cancelAll()
    XCTAssertEqual(capturedLock.withLock { captured.count }, 1)
  }

  func testQueuedCancellationPreservesUnknownConnectionWithoutInventingServerReceipt() throws {
    let key = Data(UUID().uuidString.utf8)
    let server = try DashHTTPServer(connectionKey: key); defer { server.close() }
    let entered = expectation(description: "first upstream slot held")
    let release = DispatchSemaphore(value: 0); defer { release.signal() }
    server.handler = { _ in
      entered.fulfill(); _ = release.wait(timeout: .now() + 6)
      return (200, [:], Data([1, 2]))
    }
    let lock = NSLock(); var rows: [[String: Any]] = []; var links: [[String: Any]] = []
    YlHlsMediaProxy.beginDiagnosticConnectionCapture(key: key,
      connections: { row in lock.withLock { links.append(row) } },
      requests: { row in lock.withLock { rows.append(row) } })
    defer { YlHlsMediaProxy.diagnosticRequestObserver = nil }
    let proxy = try YlHlsMediaProxy(originURL: server.url("/held"), headers: [:], configuration: .init(map: [:]), sessionFactory: { config, delegate, queue in
      config.httpMaximumConnectionsPerHost = 1
      return URLSession(configuration: config, delegate: delegate, delegateQueue: queue)
    })
    defer { proxy.cancelAll() }
    let firstDone = expectation(description: "first cancelled")
    let first = URLSession.shared.dataTask(with: try proxy.proxyURL(for: server.url("/held"))) { _, _, error in
      XCTAssertNotNil(error); firstDone.fulfill()
    }
    first.resume(); wait(for: [entered], timeout: 2)
    let secondDone = expectation(description: "queued cancelled")
    let second = URLSession.shared.dataTask(with: try proxy.proxyURL(for: server.url("/queued"))) { _, _, error in
      XCTAssertNotNil(error); secondDone.fulfill()
    }
    second.resume()
    let admitted = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in proxy.diagnosticSnapshot["activeTasks"] == 2 }, object: nil)
    wait(for: [admitted], timeout: 2)
    proxy.cancelAll(); wait(for: [firstDone, secondDone], timeout: 3)
    XCTAssertTrue(try XCTUnwrap(YlHlsMediaProxy.diagnosticRequestCapture).wait(timeout: 2))
    let captured = lock.withLock { rows }; let connectionRows = lock.withLock { links }
    XCTAssertEqual(captured.count, 2); XCTAssertEqual(connectionRows.count, 2)
    let queued = try XCTUnwrap(captured.first { $0["requestID"] as? Double == 2 })
    let queuedLink = try XCTUnwrap(connectionRows.first { $0["requestID"] as? Int == 2 })
    let taskIDs = try connectionRows.map { try XCTUnwrap($0["foundationTaskID"] as? String) }
    XCTAssertEqual(Set(taskIDs).count, 2)
    XCTAssertTrue(try XCTUnwrap(queuedLink["foundationTaskID"] as? String).hasSuffix(".<2>"))
    let transactions = try XCTUnwrap(queuedLink["transactions"] as? [[String: Any]])
    XCTAssertTrue(transactions.allSatisfy { $0["connectionToken"] is NSNull })
    XCTAssertTrue(transactions.allSatisfy { ($0["endpointFields"] as? Int) != 15 })
    XCTAssertEqual(queued["cancelCause"] as? Int, 1)
    XCTAssertEqual(server.requests.map(\.path), ["/held"])
    XCTAssertFalse(server.requests.contains { $0.headers["x-yl-trace-id"] == queued["correlationID"] as? String })
    let evidence: [String: Any] = ["traces": captured, "transactionConnections": connectionRows,
      "parsedServerTraceIDs": server.requests.compactMap { $0.headers["x-yl-trace-id"] },
      "parsedServerConnectionTokens": server.requests.map { $0.connectionToken as Any? ?? NSNull() },
      "acceptedServerConnectionTokens": server.connectionTokens.map { $0 as Any? ?? NSNull() },
      "connectionLimit": 1, "queuedPhysicalReceipt": "unknown", "capabilityAccepted": false]
    let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: evidence, options: [.sortedKeys]), uniformTypeIdentifier: "public.json")
    attachment.name = "queued-cancel-connection-evidence"; attachment.lifetime = .keepAlways
    XCTContext.runActivity(named: "Queued task has no invented server receipt") { $0.add(attachment) }
  }

  func testProxyTransactionsPreserveMissingResponseDatesAfterOwnedConnectionClose() throws {
    let clientLogStart = Date()
    let knownID = "<87654321-ABCD-1234-1234-123456789ABC>.<17>"
    XCTAssertEqual(YlHlsProxyConnectionCapture.taskIdentity("LocalDataTask " + knownID), knownID.lowercased())
    for description in ["http://private?token=secret", "LocalDataTask " + knownID + " secret",
      "LocalDataTask " + knownID + "\n", "LocalDataTask <invalid>.<17>"] {
      XCTAssertNil(YlHlsProxyConnectionCapture.taskIdentity(description))
    }
    let key = Data(UUID().uuidString.utf8)
    let server = try DashHTTPServer(connectionKey: key); defer { server.close() }
    server.handler = { _ in
      if server.requests.count == 1 { return (0, [:], Data()) }
      return (200, ["X-Yl-Request-Id": "17"], Data([1, 2, 3, 4]))
    }
    let boundary = expectation(description: "one request boundary")
    let capturedLock = NSLock()
    var captured: [[String: Any]] = []
    var connectionRows: [[String: Any]] = []
    YlHlsMediaProxy.beginDiagnosticConnectionCapture(key: key,
      connections: { row in capturedLock.withLock { connectionRows.append(row) } },
      requests: { row in capturedLock.withLock { captured.append(row) }; boundary.fulfill() })
    defer { YlHlsMediaProxy.diagnosticRequestObserver = nil }
    let proxy = try YlHlsMediaProxy(originURL: server.url("/private?token=secret"),
      headers: ["Authorization": "secret"], configuration: .init(map: [:]))
    defer { proxy.cancelAll() }
    let bodyDone = expectation(description: "proxied body")
    // Keep the downstream connection alive until proxy EOF. URLSession may
    // close as soon as Content-Length bytes arrive, before upstream completion.
    let url = try proxy.proxyURL(for: server.url("/private?token=secret"))
    let client = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: UInt16(url.port!))!, using: .tcp)
    defer { client.cancel() }
    let ready = expectation(description: "downstream ready")
    client.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
    client.start(queue: DispatchQueue(label: "proxy.metrics.test.client"))
    wait(for: [ready], timeout: 2)
    var payload = Data()
    func receive() {
      client.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, complete, error in
        XCTAssertNil(error)
        if let data { payload.append(data) }
        if complete || error != nil {
          XCTAssertEqual(Data(payload.suffix(4)), Data([1, 2, 3, 4])); bodyDone.fulfill()
        } else { receive() }
      }
    }
    receive()
    client.send(content: Data("GET \(url.path) HTTP/1.1\r\nHost: owned\r\n\r\n".utf8),
      completion: .contentProcessed { XCTAssertNil($0) })
    wait(for: [bodyDone, boundary], timeout: 4)
    let rows = capturedLock.withLock { captured }
    XCTAssertEqual(rows.count, 1)
    guard let row = rows.first else { return }
    XCTAssertEqual(row["serverRequestID"] as? Double, 17)
    XCTAssertEqual(row["bodyBytes"] as? Double, 4)
    XCTAssertEqual(row["sentBodyBytes"] as? Double, 4)
    XCTAssertEqual(row["outcome"] as? Double, 0)
    let metrics = try XCTUnwrap(row["metrics"] as? [String: Any])
    let transactions = try XCTUnwrap(metrics["transactions"] as? [[String: Any]])
    XCTAssertEqual(transactions.count, 2)
    XCTAssertEqual(server.requests.count, 2)
    XCTAssertEqual(row["version"] as? Int, 7)
    XCTAssertEqual(row["cancelCause"] as? Int, 0)
    XCTAssertEqual(metrics["version"] as? Int, 3)
    XCTAssertEqual(metrics["transactionCount"] as? Int, 2)
    let first = try XCTUnwrap(transactions.first)
    XCTAssertTrue(first["fetchSeconds"] is NSNull)
    XCTAssertTrue(first["responseWaitSeconds"] is NSNull)
    XCTAssertTrue(first["responseSeconds"] is NSNull)
    let states = try XCTUnwrap(first["durationStates"] as? [String: Int])
    XCTAssertEqual(states["fetchSeconds"], 2)
    XCTAssertEqual(states["responseWaitSeconds"], 2)
    XCTAssertEqual(states["responseSeconds"], 3)
    XCTAssertNotNil(transactions.last?["responseSeconds"] as? Double)
    let firstBytes = try XCTUnwrap(first["transportBytes"] as? [String: Any])
    let lastBytes = try XCTUnwrap(transactions.last?["transportBytes"] as? [String: Any])
    XCTAssertEqual(firstBytes["responseHeaders"] as? Int64, 0)
    XCTAssertEqual(firstBytes["responseBody"] as? Int64, 0)
    XCTAssertGreaterThan(try XCTUnwrap(lastBytes["responseHeaders"] as? Int64), 0)
    XCTAssertEqual(lastBytes["responseBody"] as? Int64, 4)
    let connectionRow = try XCTUnwrap(capturedLock.withLock { connectionRows.first })
    XCTAssertEqual(connectionRow["version"] as? Int, 3)
    let foundationTaskID = try XCTUnwrap(connectionRow["foundationTaskID"] as? String)
    XCTAssertNotNil(foundationTaskID.range(of: "^<[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}>\\.<1>$", options: .regularExpression))
    if ProcessInfo.processInfo.environment["YL_ABR_PROBE_CLIENT_LOG"] == "1" {
      let logURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jsonl")
      defer { try? FileManager.default.removeItem(at: logURL) }
      try AbrClientNetworkLog.write(since: clientLogStart, to: logURL)
      let data = try Data(contentsOf: logURL)
      let lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
      let logs = try lines.map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]) }
      XCTAssertFalse(logs.isEmpty)
      XCTAssertTrue(logs.allSatisfy { $0["pid"] as? Int32 == ProcessInfo.processInfo.processIdentifier })
      XCTAssertTrue(logs.contains { ($0["message"] as? String)?.lowercased().contains(foundationTaskID) == true })
      let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
      attachment.name = "current-process-network-log"; attachment.lifetime = .keepAlways
      XCTContext.runActivity(named: "Only this process exposes the exact Foundation task") { $0.add(attachment) }
    }
    let links = try XCTUnwrap(connectionRow["transactions"] as? [[String: Any]])
    XCTAssertEqual(links.count, 2)
    let tokens = try links.map { try XCTUnwrap($0["connectionToken"] as? String) }
    XCTAssertNotEqual(tokens[0], tokens[1])
    XCTAssertEqual(tokens, try server.requests.map { try XCTUnwrap($0.connectionToken) })
    XCTAssertEqual(links[0]["responsePresent"] as? Bool, false)
    XCTAssertEqual(links[1]["responsePresent"] as? Bool, true)
    XCTAssertTrue(links.allSatisfy { $0["proxyConnection"] as? Bool == false })
    XCTAssertTrue(links.allSatisfy { $0["endpointFields"] as? Int == 15 })
    let evidence: [String: Any] = ["trace": row, "transactionConnections": connectionRow,
      "parsedServerConnectionTokens": server.requests.map { $0.connectionToken as Any? ?? NSNull() },
      "acceptedServerConnectionTokens": server.connectionTokens.map { $0 as Any? ?? NSNull() },
      "parsedServerTraceIDs": server.requests.compactMap { $0.headers["x-yl-trace-id"] },
      "forcedFirstConnectionClose": true, "capabilityAccepted": false]
    let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: evidence, options: [.sortedKeys]), uniformTypeIdentifier: "public.json")
    attachment.name = "forced-close-transaction-bytes"; attachment.lifetime = .keepAlways
    XCTContext.runActivity(named: "Forced close transaction byte evidence") { $0.add(attachment) }

    for (before, after) in [("admission", "response"), ("response", "firstBody"),
      ("firstBody", "lastBody"), ("lastBody", "upstreamComplete"),
      ("lastSendComplete", "terminal"), ("upstreamComplete", "terminal")] {
      XCTAssertLessThanOrEqual(try XCTUnwrap(row[before] as? Double), try XCTUnwrap(row[after] as? Double))
    }
    let serialized = String(decoding: try JSONSerialization.data(withJSONObject: row), as: UTF8.self)
    for secret in ["secret", "private", "Authorization", "http:"] { XCTAssertFalse(serialized.contains(secret)) }
    proxy.cancelAll()
    XCTAssertEqual(capturedLock.withLock { captured.count }, 1)
  }

  func testExtremeNativeTimeoutsKeepProxyAndPreflightUsable() throws {
    // Native options intentionally preserve values above the map's 60s cap.
    // Integer addition before conversion used to trap for both extrema.
    let cases: [(Int64, Int64, Double, Double)] = [
      (.max, .max, 9_223_372_036_854_776, 18_446_744_073_709_552),
      (.min, .min, 0.001, 0.001),
      (90_000, 120_000, 120, 210),
      (10_000, 15_000, 15, 25),
      (0, 0, 0.001, 0.001)
    ]
    for (connect, read, requestSeconds, resourceSeconds) in cases {
      let config = YlNetworkConfiguration(connectTimeoutMs: connect, readTimeoutMs: read,
        maxRetries: 0, baseRetryDelayMs: 0, maxRetryDelayMs: 0, maxRedirects: 0)
      var sessions = 0
      let factory: (URLSessionConfiguration, URLSessionDelegate, OperationQueue) -> URLSession = { value, delegate, queue in
        sessions += 1
        XCTAssertEqual(value.timeoutIntervalForRequest, requestSeconds, accuracy: max(0.000_001, requestSeconds * 1e-15))
        XCTAssertEqual(value.timeoutIntervalForResource, resourceSeconds, accuracy: max(0.000_001, resourceSeconds * 1e-15))
        return URLSession(configuration: value, delegate: delegate, delegateQueue: queue)
      }
      let server = try DashHTTPServer(); defer { server.close() }
      server.handler = { _ in (200, [:], Data([1, 2, 3, 4])) }
      let proxy = try YlHlsMediaProxy(originURL: server.url("/media"), headers: [:],
        configuration: config, sessionFactory: factory)
      defer { proxy.cancelAll() }
      let loader = try YlHlsResourceLoader(originURL: origin, isDash: true, headers: [:],
        configuration: config, sessionFactory: factory)
      defer { loader.cancelAll() }
      let snapshot = YlDashManifestSnapshot(data: mpd, effectiveURL: origin,
        credentialsStripped: false, indexes: [:])
      try loader.preflight(cancellationToken: .init(), snapshot: snapshot)
      XCTAssertEqual(loader.dashSnapshot?.data, mpd)
      XCTAssertEqual(sessions, 2)
      if connect == Int64.max {
        let done = expectation(description: "extreme timeout proxy still responds")
        URLSession.shared.dataTask(with: try proxy.proxyURL(for: server.url("/media"))) { body, _, error in
          XCTAssertNil(error); XCTAssertEqual(body, Data([1, 2, 3, 4])); done.fulfill()
        }.resume()
        wait(for: [done], timeout: 4)
        proxy.cancelAll()
        XCTAssertEqual(proxy.diagnosticSnapshot["activeConnections"], 0)
        XCTAssertEqual(proxy.diagnosticSnapshot["connectionDeadlines"], 0)
      }
    }
  }

  func testProxyBoundarySnapshotTracksRealRequestAndCancellationWithoutResourceIdentity() throws {
    let server = try DashHTTPServer()
    defer { server.close() }
    server.handler = { _ in (200, [:], Data([1, 2, 3, 4])) }
    let proxy = try YlHlsMediaProxy(originURL: server.url("/private?token=secret"),
      headers: ["Authorization": "secret"], configuration: .init(map: [:]))
    defer { proxy.cancelAll() }
    XCTAssertEqual(proxy.diagnosticSnapshot["admittedRequests"], 0)
    let done = expectation(description: "real proxied bytes")
    URLSession.shared.dataTask(with: try proxy.proxyURL(for: server.url("/private?token=secret"))) { body, _, error in
      XCTAssertNil(error); XCTAssertEqual(body, Data([1, 2, 3, 4])); done.fulfill()
    }.resume()
    wait(for: [done], timeout: 4)
    let deadline = Date().addingTimeInterval(2)
    while (proxy.diagnosticSnapshot["activeTasks"] != 0 || proxy.diagnosticSnapshot["upstreamCompletions"] != 1) && Date() < deadline {
      RunLoop.current.run(until: Date().addingTimeInterval(0.01))
    }
    let snapshot = proxy.diagnosticSnapshot
    XCTAssertEqual(snapshot["acceptedConnections"], 1)
    XCTAssertEqual(snapshot["admittedRequests"], 1)
    XCTAssertEqual(snapshot["upstreamCompletions"], 1)
    XCTAssertEqual(snapshot["receivedBodyBytes"], 4)
    XCTAssertEqual(snapshot["activeTasks"], 0)
    XCTAssertEqual(snapshot["pendingSends"], 0)
    XCTAssertGreaterThan(snapshot["lastAdmissionUptime"] ?? 0, 0)
    XCTAssertTrue(snapshot.keys.allSatisfy { !$0.contains("secret") && !$0.contains("private") })
    proxy.cancelAll()
    XCTAssertEqual(proxy.diagnosticSnapshot["activeConnections"], 0)
    XCTAssertEqual(proxy.diagnosticSnapshot["cancelled"], 1)
    XCTAssertEqual(proxy.diagnosticSnapshot["admittedRequests"], 1)
  }

  func testProxyCancellationCannotInvalidateSessionDuringTaskAdmission() throws {
    let entered = expectation(description: "proxy reached URLSession task creation")
    let session = AdmissionRecordingSession(entered: entered)
    let proxy = try YlHlsMediaProxy(originURL: origin, headers: [:], configuration: .init(map: [:]), sessionFactory: { _, _, _ in session })
    defer { proxy.cancelAll() }
    let finished = expectation(description: "local connection closed")
    let url = try proxy.proxyURL(for: origin.deletingLastPathComponent().appendingPathComponent("segment.m4s"))
    URLSession.shared.dataTask(with: url) { _, _, _ in finished.fulfill() }.resume()
    wait(for: [entered], timeout: 3)
    let cancelled = expectation(description: "proxy cancellation finished")
    DispatchQueue.global().async {
      session.requestCancellation()
      proxy.cancelAll()
      cancelled.fulfill()
    }
    XCTAssertEqual(session.cancellationRequested.wait(timeout: .now() + 2), .success)
    // If invalidation can pass the in-flight admission, observe it before
    // releasing creation. Fixed code excludes it with the lifecycle lock.
    _ = session.invalidated.wait(timeout: .now() + 0.15)
    session.releaseCreation.signal()
    wait(for: [cancelled, finished], timeout: 3)
    XCTAssertEqual(session.events, ["create.enter", "cancel.request", "create.return", "resume", "invalidate", "cancel"])
    XCTAssertThrowsError(try proxy.proxyURL(for: origin))
  }

  func testLoaderCancellationCannotInvalidateSessionDuringTaskAdmission() throws {
    let entered = expectation(description: "loader reached URLSession task creation")
    let session = AdmissionRecordingSession(entered: entered)
    let loader = try YlHlsResourceLoader(originURL: origin, headers: [:], configuration: .init(map: [:]), sessionFactory: { _, _, _ in session })
    defer { loader.cancelAll() }
    let request = DashLoadingRequest(try loader.encodedAssetURL())
    let started = expectation(description: "startLoading returned")
    DispatchQueue.global().async { loader.startLoading(request); started.fulfill() }
    wait(for: [entered], timeout: 3)
    let cancelled = expectation(description: "loader cancellation finished")
    DispatchQueue.global().async {
      session.requestCancellation()
      loader.cancelAll()
      cancelled.fulfill()
    }
    XCTAssertEqual(session.cancellationRequested.wait(timeout: .now() + 2), .success)
    _ = session.invalidated.wait(timeout: .now() + 0.15)
    session.releaseCreation.signal()
    wait(for: [cancelled, started], timeout: 3)
    // Loader explicitly cancels its published task before session invalidation.
    XCTAssertEqual(session.events, ["create.enter", "cancel.request", "create.return", "resume", "cancel", "invalidate", "cancel"])
    XCTAssertEqual(request.finishCount, 1)
    XCTAssertEqual(request.error?.code, "network.cancelled")
  }

  func testPreflightCreatesPrivateMasterAndProxiesAllMediaWithoutCredentials() throws {
    let data = mpd
    let prepared = try prepare(DashLoaderProtocol.configuration { $0.respond(data, headers: ["Content-Type": "application/octet-stream"]) })
    defer { prepared.discard() }
    XCTAssertNotEqual(try YlHlsURLCodec.decode(prepared.asset.url), origin)
    let master = read(prepared.loader, prepared.asset.url)
    XCTAssertNil(master.error)
    XCTAssertEqual(master.contentLength, Int64(master.received.count))
    XCTAssertEqual(master.contentType, "com.apple.m3u-playlist")
    XCTAssertTrue(master.rangeSupported)
    let video = read(prepared.loader, try child(master.received))
    let text = try XCTUnwrap(String(data: video.received, encoding: .utf8))
    XCTAssertEqual(text.components(separatedBy: "http://127.0.0.1:").count - 1, 3)
    XCTAssertFalse(text.contains("origin.test")); XCTAssertTrue(text.contains("#EXT-X-ENDLIST"))
    XCTAssertEqual(DashLoaderProtocol.captured.count, 1)
    XCTAssertEqual(DashLoaderProtocol.captured.first?.url, origin)
  }

  func testRegistryMissAndWrongKindNeverReachNetworkOrRedirect() throws {
    let data = mpd
    let prepared = try prepare(DashLoaderProtocol.configuration { $0.respond(data) })
    defer { prepared.discard() }
    let plain = try YlHlsURLCodec.decode(prepared.asset.url)
    for url in [try YlHlsURLCodec.encode(plain.appendingPathComponent("missing"), kind: .manifest), try YlHlsURLCodec.encode(plain, kind: .media), try YlHlsURLCodec.encode(origin, kind: .manifest), try YlHlsURLCodec.encode(plain, kind: .key)] {
      let request = read(prepared.loader, url)
      XCTAssertEqual(request.error?.code, "container.hls_url_invalid")
      XCTAssertNil(request.redirectRequest); XCTAssertTrue(request.received.isEmpty)
    }
    XCTAssertEqual(DashLoaderProtocol.captured.count, 1)
  }

  func testVirtualManifestRangesClampHugeLengthAndUseCurrentOffset() throws {
    let data = mpd
    let prepared = try prepare(DashLoaderProtocol.configuration { $0.respond(data) })
    defer { prepared.discard() }
    let full = read(prepared.loader, prepared.asset.url).received
    for (offset, length) in [(4, 5), (7, Int.max), (full.count + 9, 5)] {
      let request = DashLoadingRequest(prepared.asset.url)
      request.requestedOffset = 2; request.currentOffset = Int64(offset); request.requestedLength = length; request.requestsAllDataToEnd = false
      prepared.loader.startLoading(request)
      let expected = Data(full.dropFirst(min(offset, full.count)).prefix(length))
      XCTAssertEqual(request.received, expected); XCTAssertNil(request.error)
      XCTAssertEqual(request.contentLength, Int64(full.count)); XCTAssertEqual(request.finishCount, 1)
    }
    XCTAssertEqual(DashLoaderProtocol.captured.count, 1)
  }

  func testCandidateDiscardDoesNotCancelTransferredSessionAndNamespacesDiffer() throws {
    let data = mpd
    let config = DashLoaderProtocol.configuration { $0.respond(data) }
    let active = try prepare(config)
    let retained = try active.takeLoader()
    defer { retained.cancelAll() }
    let candidate = try prepare(config)
    XCTAssertNotEqual(active.asset.url, candidate.asset.url)
    candidate.discard(); active.discard()
    XCTAssertEqual(read(candidate.loader, candidate.asset.url).error?.code, "network.cancelled")
    XCTAssertNil(read(retained, active.asset.url).error)
    XCTAssertThrowsError(try active.takeLoader())
    retained.cancelAll()
    XCTAssertEqual(read(retained, active.asset.url).error?.code, "network.cancelled")
  }

  func testRoot403IsSafeAndMalformedOrOversizedMPDFailBeforeAsset() throws {
    for scenario in ["403", "invalid", "declared-limit", "stream-limit"] {
      let config = DashLoaderProtocol.configuration { source in
        switch scenario {
        case "403": source.respond(Data("secret signed-url".utf8), status: 403)
        case "declared-limit": source.respond(Data(), headers: ["Content-Length": String(2 * 1024 * 1024 + 1)])
        case "stream-limit": source.respond(Data(repeating: 32, count: 2 * 1024 * 1024 + 1))
        default: source.respond(Data("<MPD>secret signed-url".utf8))
        }
      }
      XCTAssertThrowsError(try prepare(config)) { error in
        let native = error as? NativePlayerError
        XCTAssertEqual(native?.code, scenario == "403" ? "network.http_forbidden" : scenario.contains("limit") ? "resource.dash_manifest_too_large" : "container.dash_manifest_invalid")
        XCTAssertFalse(String(describing: native).contains("secret"))
        XCTAssertFalse(String(describing: native).contains("signed-url"))
        let published = YlAppleSafeDiagnostics.failure(error, scope: .command)
        XCTAssertEqual(published.code, native?.code)
        XCTAssertFalse(published.retryable)
        XCTAssertFalse(published.message.contains("secret"))
        XCTAssertFalse(published.message.contains("signed-url"))
        if scenario.contains("limit") { XCTAssertTrue(published.message.contains("2 MiB")) }
      }
    }
  }

  func testPreflightCancellationUnblocksAndCannotPublishLateAsset() {
    let started = expectation(description: "MPD request")
    let complete = expectation(description: "cancelled preparation")
    let token = YlOpenCancellationToken()
    let config = DashLoaderProtocol.configuration { _ in started.fulfill() }
    DispatchQueue.global().async {
      do { _ = try self.prepare(config, token: token); XCTFail("Cancelled preflight must fail") }
      catch { XCTAssertEqual((error as? NativePlayerError)?.code, "network.cancelled") }
      complete.fulfill()
    }
    wait(for: [started], timeout: 2)
    token.cancel()
    wait(for: [complete], timeout: 2)
    XCTAssertEqual(DashLoaderProtocol.captured.count, 1)
  }

  func testRecreatedLoaderRetainsStrippingWithoutStrippingSyntheticOrigin() throws {
    let data = mpd
    let context = YlHlsCredentialContext()
    context.strip(origin.absoluteString)
    context.strip("https://origin.test/root/init.mp4")
    let prepared = try prepare(DashLoaderProtocol.configuration { source in
      XCTAssertNil(source.request.value(forHTTPHeaderField: "Authorization"))
      XCTAssertEqual(source.request.value(forHTTPHeaderField: "X-Client"), "ordinary")
      source.respond(data)
    }, context: context, headers: ["Authorization": "secret", "X-Client": "ordinary"])
    defer { prepared.discard() }
    let master = read(prepared.loader, prepared.asset.url)
    let video = read(prepared.loader, try child(master.received))
    XCTAssertEqual(String(decoding: video.received, as: UTF8.self).components(separatedBy: "credentialsStripped=1").count - 1, 3)
    XCTAssertTrue(context.isStripped("https://origin.test/root/seg-2.m4s"))
    XCTAssertFalse(context.isStripped(try YlHlsURLCodec.decode(prepared.asset.url).absoluteString))
  }

  func testLargeExpandedRegistryFailsAndReleasesLoaderRetention() throws {
    let ledger = YlManagedBufferLedger()
    // Small MPD expands to a playlist well beyond the 2 MiB/4 MiB registry
    // bounds once every real resource has a loopback proxy address.
    let data = Data(String(decoding: mpd, as: UTF8.self).replacingOccurrences(of: "PT4S", with: "PT100000S").replacingOccurrences(of: "duration=\"2\"", with: "duration=\"1\"").utf8)
    try autoreleasepool {
      XCTAssertThrowsError(try prepare(DashLoaderProtocol.configuration { $0.respond(data) }, readTimeoutMs: 15_000, retention: ledger.acquireOpaqueHlsRetention())) { error in
        XCTAssertEqual((error as? NativePlayerError)?.code, "container.unsupported")
      }
    }
    let deadline = Date().addingTimeInterval(3)
    var scope: YlManagedBufferScope?
    while scope == nil && Date() < deadline {
      scope = try? ledger.makeScope(maxBytes: 1024)
      if scope == nil { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }
    XCTAssertNotNil(scope, "Failed compilation must release its opaque retention")
  }

  func testDiscardReleasesPrivateRegistryLoaderAndOpaqueRetention() throws {
    let data = mpd
    let ledger = YlManagedBufferLedger()
    weak var loader: YlHlsResourceLoader?
    try autoreleasepool {
      let prepared = try prepare(DashLoaderProtocol.configuration { $0.respond(data) }, retention: ledger.acquireOpaqueHlsRetention())
      loader = prepared.loader
      XCTAssertThrowsError(try ledger.makeScope(maxBytes: 1024))
      prepared.discard()
    }
    let deadline = Date().addingTimeInterval(3)
    while loader != nil && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    XCTAssertNil(loader)
    XCTAssertNoThrow(try ledger.makeScope(maxBytes: 1024))
  }

  @MainActor func testPublicLoadCredentialHistorySurvivesRollbackAndResetsOnlyOnCommit() async throws {
    let server = try DashHTTPServer(), other = try DashHTTPServer(), data = mpd
    defer { server.close(); other.close() }
    server.handler = { request in
      if request.path == "/movie.mpd" { return (200,[:],data) }
      if request.path == "/bad.mpd" { return (200,[:],Data("<MPD type=\"dynamic\"/>".utf8)) }
      if request.path == "/seg-1.m4s" && request.headers["range"] == "bytes=1-2" { return (302,["Location":other.url("/hop").absoluteString],Data()) }
      return (200,[:],Data([1,2,3]))
    }
    other.handler = { _ in (302,["Location":server.url("/returned").absoluteString],Data()) }
    let fixture = AppleHostFixture(); defer { fixture.host.close() }
    func request(_ id:String,_ token:String,_ path:String = "/movie.mpd") -> AppleLoadRequest {
      var request = AppleHostFixture.request(id,url:server.url(path).absoluteString,format:.dash)
      request.source.request = .init(headers:["X-Client":"ordinary"],credentials:["Authorization":token,"Cookie":token,"X-Session":token])
      return request
    }
    func loader() throws -> YlHlsResourceLoader {
      try XCTUnwrap((fixture.av.currentItem?.asset as? AVURLAsset)?.resourceLoader.delegate as? YlHlsResourceLoader)
    }
    func segment(_ loader:YlHlsResourceLoader) throws -> URL {
      let root = read(loader,try loader.encodedAssetURL())
      let video = read(loader,try child(root.received))
      return try XCTUnwrap(String(decoding:video.received,as:UTF8.self).split(separator:"\n").first { $0.hasPrefix("http:") }.flatMap { URL(string:String($0)) })
    }
    func fetch(_ url:URL) async throws -> URLResponse {
      // Distinguish the controlled redirect from AVPlayer's own read-ahead.
      var request = URLRequest(url:url); request.setValue("bytes=1-2",forHTTPHeaderField:"Range")
      return try await URLSession.shared.data(for:request).1
    }
    let first = try await fixture.host.load(request:request("first","first-fixture"))
    let oldItem = try XCTUnwrap(fixture.av.currentItem), oldLoader = try loader()
    let oldURL = try segment(oldLoader)
    let response = try await fetch(oldURL)
    XCTAssertEqual((response as? HTTPURLResponse)?.statusCode,200)
    XCTAssertTrue(oldLoader.credentialContext.isStripped(server.url("/seg-1.m4s").absoluteString))
    let oldRevision = oldLoader.credentialContext.revision
    do { _ = try await fixture.host.load(request:request("failed","failed-fixture","/bad.mpd")); XCTFail("Malformed candidate committed") }
    catch let error as PigeonError { XCTAssertEqual(error.code,"container.dash_dynamic_unsupported") }
    XCTAssertEqual(fixture.host.sessionId,first.sessionId); XCTAssertTrue(fixture.av.currentItem === oldItem)
    XCTAssertTrue(try loader() === oldLoader)
    _ = try await fetch(oldURL)
    let afterRollback = try XCTUnwrap(server.requests.last { $0.path == "/seg-1.m4s" && $0.headers["range"] == "bytes=1-2" })
    XCTAssertNil(afterRollback.headers["authorization"]); XCTAssertNil(afterRollback.headers["cookie"])
    XCTAssertNil(afterRollback.headers["x-session"]); XCTAssertEqual(afterRollback.headers["x-client"],"ordinary")
    let second = try await fixture.host.load(request:request("second","second-fixture"))
    let newLoader = try loader()
    XCTAssertNotEqual(first.sessionId,second.sessionId)
    XCTAssertFalse(newLoader.credentialContext === oldLoader.credentialContext)
    XCTAssertEqual(newLoader.credentialContext.revision,0)
    _ = try await fetch(segment(newLoader))
    let afterCommit = try XCTUnwrap(server.requests.last { $0.path == "/seg-1.m4s" && $0.headers["range"] == "bytes=1-2" })
    XCTAssertEqual(afterCommit.headers["authorization"],"second-fixture")
    XCTAssertEqual(afterCommit.headers["cookie"],"second-fixture"); XCTAssertEqual(afterCommit.headers["x-session"],"second-fixture")
    XCTAssertEqual(oldLoader.credentialContext.revision,oldRevision)
    XCTAssertEqual(oldLoader.diagnosticProxySnapshot["cancelled"],1)
    for r in other.requests + server.requests.filter({ $0.path == "/returned" }) {
      XCTAssertNil(r.headers["authorization"]); XCTAssertNil(r.headers["cookie"]); XCTAssertNil(r.headers["x-session"])
    }
  }

  @MainActor func testCommittedMediaFailureRetainsCredentialHistoryThroughRestorationAndFreshLoad() async throws {
    let server = try DashHTTPServer(), other = try DashHTTPServer(), data = mpd
    defer { server.close(); other.close() }
    server.handler = { request in
      if request.path == "/movie.mpd" { return (200,["Content-Type":"application/dash+xml"],data) }
      if request.path == "/init.mp4" { return (302,["Location":other.url("/hop").absoluteString],Data()) }
      return (410,["Content-Type":"video/mp4"],Data())
    }
    other.handler = { _ in (302,["Location":server.url("/gone.mp4").absoluteString],Data()) }
    let fixture = AppleHostFixture(); defer { fixture.host.close() }
    try fixture.host.attach()
    func request(_ id:String,_ secret:String) -> AppleLoadRequest {
      var value = AppleHostFixture.request(id,url:server.url("/movie.mpd").absoluteString,format:.dash)
      value.source.request = .init(headers:["X-Client":"ordinary","X-Fixture-Load":id],credentials:["Authorization":secret,"Cookie":secret,"X-Session":secret])
      return value
    }
    func loader() throws -> YlHlsResourceLoader {
      try XCTUnwrap((fixture.av.currentItem?.asset as? AVURLAsset)?.resourceLoader.delegate as? YlHlsResourceLoader)
    }
    func initURL(_ loader:YlHlsResourceLoader) throws -> URL {
      let root = read(loader,try loader.encodedAssetURL()), video = read(loader,try child(root.received))
      let line = try XCTUnwrap(String(decoding:video.received,as:UTF8.self).split(separator:"\n").first { $0.hasPrefix("#EXT-X-MAP:") })
      return try XCTUnwrap(line.split(separator:"\"").dropFirst().first.flatMap { URL(string:String($0)) })
    }
    // A successful Load reply acknowledges installation, not asynchronous media readiness.
    let accepted = try await fixture.host.load(request:request("failing","first-fixture"))
    let failedItem = try XCTUnwrap(fixture.av.currentItem), failedLoader = try loader()
    try await AppleHostCharacterizations.waitFor({ failedItem.status == .failed && fixture.callbacks.failures.contains { $0.sessionId == accepted.sessionId } },timeout:5)
    XCTAssertEqual(fixture.host.sessionId,accepted.sessionId)
    XCTAssertTrue(fixture.av.currentItem === failedItem)
    XCTAssertTrue(failedLoader.credentialContext.isStripped(server.url("/init.mp4").absoluteString))
    let failure = try XCTUnwrap(fixture.callbacks.failures.first { $0.sessionId == accepted.sessionId })
    XCTAssertEqual(failure.sessionId,accepted.sessionId)
    let revision = failedLoader.credentialContext.revision
    fixture.host.suspend(); fixture.host.resume()
    try await AppleHostCharacterizations.waitFor { fixture.av.currentItem != nil && fixture.av.currentItem !== failedItem }
    let restored = try loader()
    XCTAssertEqual(fixture.host.sessionId,accepted.sessionId)
    XCTAssertTrue(restored.credentialContext === failedLoader.credentialContext)
    // Distinguish this evidence request from AVPlayer read-ahead and retries.
    var probe = URLRequest(url:try initURL(restored)); probe.setValue("bytes=1-2",forHTTPHeaderField:"Range")
    let (_,response) = try await URLSession.shared.data(for:probe)
    XCTAssertEqual((response as? HTTPURLResponse)?.statusCode,410)
    let retried = try XCTUnwrap(server.requests.last { $0.path == "/init.mp4" && $0.headers["range"] == "bytes=1-2" })
    for key in ["authorization","cookie","x-session"] { XCTAssertNil(retried.headers[key]) }
    XCTAssertEqual(retried.headers["x-client"],"ordinary")
    XCTAssertEqual(restored.credentialContext.revision,revision)
    let fresh = try await fixture.host.load(request:request("fresh","second-fixture"))
    let freshLoader = try loader()
    XCTAssertNotEqual(fresh.sessionId,accepted.sessionId)
    XCTAssertFalse(freshLoader.credentialContext === failedLoader.credentialContext)
    try await AppleHostCharacterizations.waitFor { server.requests.contains { $0.path == "/init.mp4" && $0.headers["authorization"] == "second-fixture" } }
    let sent = try XCTUnwrap(server.requests.first { $0.path == "/init.mp4" && $0.headers["authorization"] == "second-fixture" })
    XCTAssertEqual(sent.headers["cookie"],"second-fixture"); XCTAssertEqual(sent.headers["x-session"],"second-fixture")
    // Complete this loader's init chain even if AVPlayer cancels read-ahead
    // after another media request fails. The loader remains owned by this Load.
    var freshProbe = URLRequest(url:try initURL(freshLoader)); freshProbe.setValue("bytes=2-3",forHTTPHeaderField:"Range")
    let (_,freshResponse) = try await URLSession.shared.data(for:freshProbe)
    XCTAssertEqual((freshResponse as? HTTPURLResponse)?.statusCode,410)
    try await AppleHostCharacterizations.waitFor({ server.requests.contains { $0.path == "/gone.mp4" && $0.headers["x-fixture-load"] == "fresh" } },timeout:5)
    for marker in ["failing","fresh"] {
      XCTAssertTrue(other.requests.contains { $0.path == "/hop" && $0.headers["x-fixture-load"] == marker })
      XCTAssertTrue(server.requests.contains { $0.path == "/gone.mp4" && $0.headers["x-fixture-load"] == marker })
    }
    XCTAssertThrowsError(try fixture.host.pause(command:.init(sessionId:accepted.sessionId)))
    XCTAssertEqual(failedLoader.diagnosticProxySnapshot["cancelled"],1)
    XCTAssertEqual(restored.diagnosticProxySnapshot["cancelled"],1)
    XCTAssertEqual(failedLoader.credentialContext.revision,revision)
    for r in other.requests + server.requests.filter({ $0.path == "/gone.mp4" }) {
      for key in ["authorization","cookie","x-session"] { XCTAssertNil(r.headers[key]) }
    }
  }

  @MainActor func testHeldBodyServerHandlesSplitHeadersAndContinuesUntilPeerEOF() async throws {
    let server = try DashHeldBodyServer(manifest:mpd,body:Data(repeating:1,count:128),redirect:URL(string:"http://127.0.0.1:1/revoke")!)
    defer { server.close() }
    let connection = NWConnection(host:"127.0.0.1",port:NWEndpoint.Port(rawValue:UInt16(server.url("/").port!))!,using:.tcp)
    defer { connection.cancel() }
    let ready = expectation(description:"client ready"), received = expectation(description:"partial response")
    let headerComplete = AbrPrerollCompletion()
    connection.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
    connection.start(queue:DispatchQueue.global()); await fulfillment(of:[ready],timeout:2)
    connection.receive(minimumIncompleteLength:1,maximumLength:4096) { data,_,_,error in
      XCTAssertNil(error); XCTAssertNotNil(data)
      XCTAssertEqual(headerComplete.result,true,"Server must not dispatch an incomplete request header")
      received.fulfill()
    }
    connection.send(content:Data("GET /ini".utf8),completion:.contentProcessed { _ in })
    try await Task.sleep(nanoseconds:100_000_000)
    headerComplete.finish(true)
    connection.send(content:Data("t.mp4 HTTP/1.1\r\nHost: owned\r\nX-Fixture-Hold: 1\r\n\r\n".utf8),completion:.contentProcessed { _ in })
    await fulfillment(of:[received],timeout:2)
    connection.send(content:Data("trailing-client-bytes".utf8),completion:.contentProcessed { _ in })
    try await Task.sleep(nanoseconds:100_000_000)
    connection.cancel()
    try await AppleHostCharacterizations.waitFor({ server.peerClosed==1 },timeout:2)
    XCTAssertEqual(server.heldCount,1)
  }

  @MainActor func testSameDashCandidateRevocationCancelsPartiallyReceivedUpstream() async throws {
    let frameworks = try XCTUnwrap(Bundle.main.privateFrameworksURL)
    let app = try XCTUnwrap(Bundle(url:frameworks.appendingPathComponent("App.framework")))
    let media = try XCTUnwrap(app.resourceURL).appendingPathComponent("flutter_assets/assets/test_media/dash_timeline/avc/init-0.m4s")
    let other = try DashHTTPServer(); other.handler = { _ in (200,[:],Data([1,2,3])) }
    let segmentBytes = try Data(contentsOf:media.deletingLastPathComponent().appendingPathComponent("chunk-0-00001.m4s"))
    let initBytes = try Data(contentsOf:media)
    let server = try DashHeldBodyServer(manifest:mpd,body:initBytes,redirect:other.url("/revoked"),
      normalBodies:["/init.mp4":initBytes,"/seg-1.m4s":segmentBytes,"/seg-2.m4s":segmentBytes])
    defer { server.close(); other.close() }
    let fixture = AppleHostFixture(); defer { fixture.host.close() }
    var request = AppleHostFixture.request("committed",url:server.url("/movie.mpd").absoluteString,format:.dash)
    request.source.request = .init(headers:[:],credentials:["Authorization":"fixture"])
    let accepted = try await fixture.host.load(request:request)
    let acceptedItem = try XCTUnwrap(fixture.av.currentItem)
    let active = try XCTUnwrap((acceptedItem.asset as? AVURLAsset)?.resourceLoader.delegate as? YlHlsResourceLoader)
    let context = active.credentialContext
    // Fixture-only header stalls candidate traffic, never the committed item's traffic.
    let candidate = try AbrDiagnosticCandidatePreparation.prepareReplacement(originURL:server.url("/movie.mpd"),headers:["X-Fixture-Hold":"1"],credentials:["Authorization":"fixture"],credentialContext:context)
    defer { candidate.discard() }
    let control = try YlHlsMediaProxy(originURL:server.url("/movie.mpd"),headers:[:],credentials:["Authorization":"fixture"],configuration:.init(map:[:]),credentialContext:context)
    defer { control.cancelAll() }
    var policy = AbrDiagnosticRecoveryPolicy()
    func sample(_ time:Double,width:Int = 320) -> AbrDiagnosticRecoveryPolicy.Sample {
      .init(time:time,generation:0,allowed:true,width:width,position:time,remaining:120-time,bufferAhead:10,
        bytes:Int64(time*200_000),transfer:time,requests:Int(time*4),overdue:1,credentialRevision:context.revision)
    }
    for (t,w) in [(0.0,640),(1.0,320),(9.0,320),(17.0,320)] { _ = policy.observe(sample(t,width:w)) }
    let ticket = try XCTUnwrap(policy.observe(sample(17.5))), epoch = ProcessInfo.processInfo.systemUptime
    var observedPartial = false, redirected = false, cleanup = 0
    let revoke = Task { @MainActor in
      do {
        try await AppleHostCharacterizations.waitFor({
          candidate.loader.diagnosticProxySnapshot["receivedBodyBytes",default:0]>0 &&
          candidate.loader.diagnosticProxySnapshot["activeTasks",default:0]>0
        },timeout:1.5)
        let beforeRevoke = candidate.loader.diagnosticProxySnapshot
        observedPartial = beforeRevoke["receivedBodyBytes",default:0]>0 && beforeRevoke["activeTasks",default:0]>0
        let evidence = try JSONSerialization.data(withJSONObject:beforeRevoke,options:[.sortedKeys])
        let attachment = XCTAttachment(data:evidence,uniformTypeIdentifier:"public.json")
        attachment.name = "candidate-before-revocation"; attachment.lifetime = .keepAlways
        XCTContext.runActivity(named:"Actual candidate transfer before revocation") { $0.add(attachment) }
        guard observedPartial else { return }
        let (_,response) = try await URLSession.shared.data(from:control.proxyURL(for:server.url("/revoke")))
        redirected = (response as? HTTPURLResponse)?.statusCode == 200
      } catch { XCTFail("Owned candidate did not reach partial upstream transfer and redirect") }
    }
    defer { revoke.cancel() }
    let result = await AbrDiagnosticPreroll.prepare(candidate.asset,position:.zero,deadlineUptime:epoch+2,
      allowed:{ policy.authorizes(ticket,sample(17.5+ProcessInfo.processInfo.systemUptime-epoch)) },
      cancelPending:{ cleanup += 1; candidate.discard() })
    await revoke.value
    XCTAssertTrue(observedPartial); XCTAssertTrue(redirected)
    XCTAssertEqual(result.outcome,"cancelled"); XCTAssertTrue(result.detached); XCTAssertNil(result.item)
    XCTAssertEqual(cleanup,1); XCTAssertEqual(policy.attempts,1)
    try await AppleHostCharacterizations.waitFor({
      let snap = candidate.loader.diagnosticProxySnapshot
      return snap["activeTasks"]==0 && snap["activeConnections"]==0 && snap["pendingSends"]==0 &&
        snap["cancelledCompletions",default:0]>0 && snap["upstreamCompletions"]==snap["admittedRequests"] &&
        server.peerClosed>0 && server.peerClosed==server.heldCount
    },timeout:2)
    XCTAssertThrowsError(try candidate.takeLoader())
    XCTAssertEqual(fixture.host.sessionId,accepted.sessionId); XCTAssertTrue(fixture.av.currentItem === acceptedItem)
    let root = read(active,try active.encodedAssetURL()); XCTAssertNil(root.error)
    let video = read(active,try child(root.received))
    let segmentURL = try XCTUnwrap(String(decoding:video.received,as:UTF8.self).split(separator:"\n").first { $0.hasPrefix("http:") }.flatMap { URL(string:String($0)) })
    let (continued,response) = try await URLSession.shared.data(from:segmentURL)
    XCTAssertEqual((response as? HTTPURLResponse)?.statusCode,200); XCTAssertEqual(continued,segmentBytes)
    XCTAssertEqual(active.diagnosticProxySnapshot["cancelled"],0)
    XCTAssertFalse(policy.authorizes(ticket,sample(17.5+ProcessInfo.processInfo.systemUptime-epoch)))
    XCTAssertTrue(other.requests.allSatisfy { $0.headers["authorization"] == nil })
  }

  func testActualMPDRedirectCrossOriginReturnAndProxyRangesNeverRestoreCredentials() throws {
    let data = mpd
    let other = try DashHTTPServer()
    let server = try DashHTTPServer()
    defer { server.close(); other.close() }
    other.handler = { _ in (302, ["Location": server.url("/final/movie.mpd").absoluteString], Data()) }
    server.handler = { request in
      if request.path == "/root.mpd" { return (302, ["Location": other.url("/hop").absoluteString], Data()) }
      if request.path == "/final/movie.mpd" { return (200, [:], data) }
      if request.headers["range"] == "bytes=2-4" { return (206, ["Content-Range": "bytes 2-4/6"], Data([2, 3, 4])) }
      return (200, [:], Data([0, 1, 2, 3, 4, 5]))
    }
    let context = YlHlsCredentialContext()
    func prepareNetwork() throws -> YlPreparedHlsAsset {
      try YlPreparedHlsAsset(originURL: server.url("/root.mpd"), isDash: true,
        headers: ["Authorization": "secret", "Cookie": "secret", "X-Client": "ordinary"], credentials: ["X-Session": "private"],
        configuration: .init(map: [:]), cancellationToken: .init(), credentialContext: context)
    }
    let prepared = try prepareNetwork()
    defer { prepared.discard() }
    let master = read(prepared.loader, prepared.asset.url)
    let video = read(prepared.loader, try child(master.received))
    let text = String(decoding: video.received, as: UTF8.self)
    let mapLine = try XCTUnwrap(text.split(separator: "\n").first { $0.hasPrefix("#EXT-X-MAP:") })
    let initURL = try XCTUnwrap(mapLine.split(separator: "\"").dropFirst().first.flatMap { URL(string: String($0)) })
    let mediaURL = try XCTUnwrap(text.split(separator: "\n").first { $0.hasPrefix("http:") }.flatMap { URL(string: String($0)) })
    for url in [initURL, mediaURL] {
      let done = expectation(description: "proxied range")
      var request = URLRequest(url: url); request.setValue("bytes=2-4", forHTTPHeaderField: "Range")
      URLSession.shared.dataTask(with: request) { body, response, error in
        XCTAssertNil(error); XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 206)
        XCTAssertEqual(body, Data([2, 3, 4])); done.fulfill()
      }.resume()
      wait(for: [done], timeout: 4)
    }
    XCTAssertEqual(server.requests.first?.headers["authorization"], "secret")
    XCTAssertEqual(server.requests.first?.headers["x-session"], "private")
    let descendants = Array(server.requests.dropFirst()) + other.requests
    XCTAssertTrue(descendants.contains { $0.path == "/final/init.mp4" })
    XCTAssertTrue(descendants.contains { $0.path == "/final/seg-1.m4s" })
    for request in descendants {
      XCTAssertNil(request.headers["authorization"]); XCTAssertNil(request.headers["cookie"])
      XCTAssertNil(request.headers["x-session"]); XCTAssertEqual(request.headers["x-client"], "ordinary")
    }
    XCTAssertTrue(context.isStripped(server.url("/root.mpd").absoluteString))
    XCTAssertTrue(context.isStripped(server.url("/final/init.mp4").absoluteString))
    let restored = try prepareNetwork(); defer { restored.discard() }
    XCTAssertNil(server.requests.last { $0.path == "/root.mpd" }?.headers["authorization"])
    XCTAssertNotEqual(prepared.asset.url, restored.asset.url)
  }

  @MainActor
  func testInactiveBackendCannotRegainPlaybackIntentFromDelayedPlayerRate() throws {
    let player = ResidualRatePlayer()
    let backend = YlAvPlayerBackend(playerId: 94,
      services: .init(platform: .current, textureOutput: AppleTestTexture(),
        makeDisplayDriver: { AppleClockDisplay(onTick: $0) }),
      configuration: PlayerConfiguration(map: ["audioPolicy": "appManaged"]), player: player, emit: { _ in })
    defer { backend.dispose() }
    try backend.activate()
    player.rate = 1
    XCTAssertTrue(backend.playbackIntent)
    backend.deactivate()
    XCTAssertFalse(backend.isActive)
    XCTAssertEqual(player.rate, 1, "Models a late native rate observation after pause/deactivation")
    XCTAssertFalse(backend.playbackIntent, "An inactive backend cannot regain intent from retired native output")
  }

  @MainActor
  func testActiveDashPlayDoesNotRefetchOrCancelPendingCandidate() async throws {
    try await assertActivePlayPreservesPendingCandidate(format: .dash)
  }

  @MainActor
  func testActiveHeaderedHlsPlayDoesNotRefetchOrCancelPendingCandidate() async throws {
    try await assertActivePlayPreservesPendingCandidate(format: .hls)
  }

  @MainActor
  private func assertActivePlayPreservesPendingCandidate(format: AppleMediaFormat) async throws {
    let data = format == .dash ? mpd : Data("#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\nsegment.ts\n#EXT-X-ENDLIST\n".utf8)
    let goodPath = format == .dash ? "/good.mpd" : "/good.m3u8"
    let held = expectation(description: "malformed candidate response held")
    let release = DispatchSemaphore(value: 0); defer { release.signal() }
    let server = try DashHTTPServer(); defer { server.close() }
    server.handler = { request in
      if request.path == goodPath { return (200, ["Content-Type": format == .dash ? "application/dash+xml" : "application/vnd.apple.mpegurl"], data) }
      if request.path == "/candidate.mpd" {
        held.fulfill(); _ = release.wait(timeout: .now() + 8)
        return (200, [:], Data("<MPD type=\"dynamic\"/>".utf8))
      }
      return (404, [:], Data())
    }
    let fixture = AppleHostFixture(); defer { fixture.host.close() }
    var source = AppleHostFixture.request("accepted", url: server.url(goodPath).absoluteString, format: format)
    source.source.request = .init(headers: ["X-Client": "ordinary"], credentials: ["X-Session": "private"])
    let accepted = try await fixture.host.load(request: source)
    let item = try XCTUnwrap(fixture.av.currentItem)
    let asset = try XCTUnwrap(item.asset as? AVURLAsset)
    let originalLoader = try XCTUnwrap(asset.resourceLoader.delegate as? YlHlsResourceLoader)
    XCTAssertTrue(fixture.host.isActive)
    let pending = Task { try await fixture.host.load(request: AppleHostFixture.request("candidate", url: server.url("/candidate.mpd").absoluteString, format: .dash)) }
    await fulfillment(of: [held], timeout: 3)
    if format == .dash {
      do {
        try await fixture.host.setVideoConstraints(command: .init(sessionId: accepted.sessionId, constraints: .init(maxWidth: 640)))
        XCTFail("Pending Load has priority")
      } catch let error as PigeonError { XCTAssertEqual(error.code, "network.cancelled") }
      XCTAssertTrue(fixture.av.currentItem === item)
    }
    try fixture.host.pause(command: .init(sessionId: accepted.sessionId))
    try await fixture.host.play(command: .init(sessionId: accepted.sessionId))
    XCTAssertEqual(fixture.host.sessionId, accepted.sessionId)
    XCTAssertTrue(fixture.av.currentItem === item, "Active play must keep the accepted item")
    XCTAssertEqual(server.requests.filter { $0.path == goodPath }.count, 1, "Active play cannot refetch the accepted source")
    release.signal()
    do { _ = try await pending.value; XCTFail("Malformed candidate committed") }
    catch let error as PigeonError { XCTAssertEqual(error.code, "container.dash_dynamic_unsupported", "Accepted-session controls must not supersede a pending Load") }
    try fixture.host.pause(command: .init(sessionId: accepted.sessionId))
    try await fixture.host.play(command: .init(sessionId: accepted.sessionId))
    XCTAssertTrue(fixture.av.currentItem === item)
    XCTAssertEqual(server.requests.filter { $0.path == goodPath }.count, 1)
    fixture.host.suspend(); fixture.host.resume()
    try await AppleHostCharacterizations.waitFor { fixture.host.isActive && fixture.av.currentItem != nil && fixture.av.currentItem !== item }
    let restored = try XCTUnwrap((fixture.av.currentItem?.asset as? AVURLAsset)?.resourceLoader.delegate as? YlHlsResourceLoader)
    XCTAssertFalse(originalLoader === restored)
    XCTAssertTrue(originalLoader.credentialContext === restored.credentialContext)
    XCTAssertEqual(server.requests.filter { $0.path == goodPath }.count, format == .dash ? 1 : 2, "DASH restores its accepted snapshot; HLS rebuilds its remote manifest")
    XCTAssertEqual(fixture.host.sessionId, accepted.sessionId)
  }

  @MainActor
  func testStopDuringMPDPreflightAllowsNewLoadAndIgnoresLateResponse() async throws {
    let data = mpd
    let held = expectation(description: "MPD response held")
    let release = DispatchSemaphore(value: 0)
    defer { release.signal() }
    let server = try DashHTTPServer(); defer { server.close() }
    server.handler = { request in
      if request.path == "/held.mpd" { held.fulfill(); _ = release.wait(timeout: .now() + 6) }
      let response = request.path == "/held.mpd" ? Data(String(data: data, encoding: .utf8)!
        .replacingOccurrences(of: "width=\"320\" height=\"180\"", with: "width=\"640\" height=\"360\"").utf8) : data
      return (200, [:], response)
    }
    let fixture = AppleHostFixture(); defer { fixture.host.close() }
    try fixture.host.attach()
    let pending = Task { try await fixture.host.load(request: AppleHostFixture.request("held", url: server.url("/held.mpd").absoluteString, format: .dash)) }
    await fulfillment(of: [held], timeout: 3)
    try await fixture.host.stop()
    do { _ = try await pending.value; XCTFail("Stopped MPD committed") }
    catch let error as PigeonError { XCTAssertEqual(error.code, "network.cancelled") }
    XCTAssertNil(fixture.host.sessionId)
    await fixture.settle()
    XCTAssertEqual(fixture.callbacks.states.last?.videoTracks.count, 0)
    let fresh = try await fixture.host.load(request: AppleHostFixture.request("fresh", url: server.url("/fresh.mpd").absoluteString, format: .dash))
    let current = fixture.av.currentItem
    release.signal()
    try await Task.sleep(nanoseconds: 100_000_000)
    XCTAssertEqual(fixture.host.sessionId, fresh.sessionId)
    XCTAssertTrue(fixture.av.currentItem === current)
    await fixture.settle()
    XCTAssertEqual(fixture.callbacks.states.last?.videoTracks.map(\.id), ["dash-video-w320-h180-b1000"])
    XCTAssertFalse(fixture.callbacks.states.contains { $0.videoTracks.contains { $0.width == 640 } })
  }

  @MainActor
  func testCoordinatorKeepsDashSessionOnInvalidReplacementAndRebuildsPrivateAssetOnResume() async throws {
    let data = mpd
    let server = try DashHTTPServer(); defer { server.close() }
    server.handler = { request in
      if request.path == "/good.mpd" { return (200, [:], data) }
      if request.path == "/bad.mpd" { return (200, [:], Data("<MPD type=\"dynamic\"/>".utf8)) }
      return (404, [:], Data())
    }
    let fixture = AppleHostFixture(); defer { fixture.host.close() }
    try fixture.host.attach()
    let accepted = try await fixture.host.load(request: AppleHostFixture.request("dash", url: server.url("/good.mpd").absoluteString, format: .dash))
    let expectedRevision0 = fixture.host.initialState.revision
    let expectedSession0 = fixture.host.initialState.sessionId
    try await AppleHostCharacterizations.waitFor {
      let state = fixture.callbacks.states.last
      let delta = fixture.callbacks.deltas.last
      let deliveredRevision = max(state?.revision ?? -1,
        delta?.sessionId == expectedSession0 ? delta?.revision ?? -1 : -1)
      return state?.sessionId == expectedSession0 && deliveredRevision >= expectedRevision0
    }
    XCTAssertEqual(fixture.callbacks.states.last?.videoTracks.map(\.id), ["dash-video-w320-h180-b1000"])
    let item = try XCTUnwrap(fixture.av.currentItem)
    let originalPrivateURL = try XCTUnwrap((item.asset as? AVURLAsset)?.url)
    XCTAssertNotEqual(try YlHlsURLCodec.decode(originalPrivateURL), server.url("/good.mpd"))
    do { _ = try await fixture.host.load(request: AppleHostFixture.request("bad", url: server.url("/bad.mpd").absoluteString, format: .dash)); XCTFail("Invalid DASH committed") }
    catch let error as PigeonError { XCTAssertEqual(error.code, "container.dash_dynamic_unsupported") }
    XCTAssertEqual(fixture.host.sessionId, accepted.sessionId)
    XCTAssertTrue(fixture.av.currentItem === item)
    let expectedRevision1 = fixture.host.initialState.revision
    let expectedSession1 = fixture.host.initialState.sessionId
    try await AppleHostCharacterizations.waitFor {
      let state = fixture.callbacks.states.last
      let delta = fixture.callbacks.deltas.last
      let deliveredRevision = max(state?.revision ?? -1,
        delta?.sessionId == expectedSession1 ? delta?.revision ?? -1 : -1)
      return state?.sessionId == expectedSession1 && deliveredRevision >= expectedRevision1
    }
    XCTAssertEqual(fixture.callbacks.states.last?.videoTracks.map(\.id), ["dash-video-w320-h180-b1000"])
    fixture.host.suspend(); fixture.host.resume()
    try await AppleHostCharacterizations.waitFor { fixture.av.currentItem != nil && fixture.av.currentItem !== item }
    let restoredURL = try XCTUnwrap((fixture.av.currentItem?.asset as? AVURLAsset)?.url)
    XCTAssertNotEqual(originalPrivateURL, restoredURL)
    XCTAssertEqual(try YlHlsURLCodec.resourceKind(restoredURL), .manifest)
    XCTAssertEqual(fixture.host.sessionId, accepted.sessionId)
    XCTAssertEqual(server.requests.filter { $0.path == "/good.mpd" }.count, 1)
    let expectedRevision2 = fixture.host.initialState.revision
    let expectedSession2 = fixture.host.initialState.sessionId
    try await AppleHostCharacterizations.waitFor {
      let state = fixture.callbacks.states.last
      let delta = fixture.callbacks.deltas.last
      let deliveredRevision = max(state?.revision ?? -1,
        delta?.sessionId == expectedSession2 ? delta?.revision ?? -1 : -1)
      return state?.sessionId == expectedSession2 && deliveredRevision >= expectedRevision2
    }
    XCTAssertEqual(fixture.callbacks.states.last?.videoTracks.map(\.id), ["dash-video-w320-h180-b1000"])
    try await fixture.host.stop()
    let expectedRevision3 = fixture.host.initialState.revision
    let expectedSession3 = fixture.host.initialState.sessionId
    try await AppleHostCharacterizations.waitFor {
      let state = fixture.callbacks.states.last
      let delta = fixture.callbacks.deltas.last
      let deliveredRevision = max(state?.revision ?? -1,
        delta?.sessionId == expectedSession3 ? delta?.revision ?? -1 : -1)
      return state?.sessionId == expectedSession3 && deliveredRevision >= expectedRevision3
    }
    XCTAssertEqual(fixture.callbacks.states.last?.videoTracks.count, 0)
    XCTAssertNil(fixture.av.currentItem); XCTAssertNil(fixture.host.sessionId)
  }

  func testCrossOriginBaseURLReturnSeedsStickyContext() throws {
    let data = Data("""
      <MPD type="static" mediaPresentationDuration="PT4S"><BaseURL>https://foreign.test/</BaseURL><Period><BaseURL>https://origin.test/returned/</BaseURL><AdaptationSet mimeType="video/mp4"><Representation id="v" bandwidth="1000" codecs="avc1.64001f" width="320" height="180"><SegmentTemplate initialization="init.mp4" media="seg-$Number$.m4s" duration="2"/></Representation></AdaptationSet></Period></MPD>
      """.utf8)
    let context = YlHlsCredentialContext()
    let prepared = try prepare(DashLoaderProtocol.configuration { $0.respond(data) }, context: context, headers: ["Authorization": "secret", "X-Client": "ordinary"])
    defer { prepared.discard() }
    XCTAssertTrue(context.isStripped("https://origin.test/returned/init.mp4"))
    XCTAssertTrue(context.isStripped("https://origin.test/returned/seg-1.m4s"))
    XCTAssertEqual(DashLoaderProtocol.captured.first?.value(forHTTPHeaderField: "Authorization"), "secret")
    XCTAssertEqual(DashLoaderProtocol.captured.first?.value(forHTTPHeaderField: "X-Client"), "ordinary")
    XCTAssertFalse(context.isStripped(try YlHlsURLCodec.decode(prepared.asset.url).absoluteString))
  }
}

private final class DashHTTPServer {
  struct Request { let path: String; let headers: [String: String]; let connectionToken: String? }
  typealias Response = (Int, [String: String], Data)
  private let listener: NWListener
  private let lock = NSLock()
  private var log: [Request] = []
  private var acceptedTokens: [String?] = []
  var connectionTokens: [String?] { lock.withLock { acceptedTokens } }
  private static func token(_ connection: NWConnection, key: Data) -> String? {
    guard case let .hostPort(client, clientPort)? = connection.currentPath?.remoteEndpoint,
      case let .hostPort(server, serverPort)? = connection.currentPath?.localEndpoint else { return nil }
    return YlHlsProxyConnectionCapture.token(key: key, localAddress: client.debugDescription,
      localPort: Int(clientPort.rawValue), remoteAddress: server.debugDescription,
      remotePort: Int(serverPort.rawValue))
  }
  private var responseHandler: ((Request) -> Response)?
  var handler: ((Request) -> Response)? {
    get { lock.lock(); defer { lock.unlock() }; return responseHandler }
    set { lock.lock(); responseHandler = newValue; lock.unlock() }
  }
  var requests: [Request] { lock.lock(); defer { lock.unlock() }; return log }
  func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(listener.port!.rawValue)\(path)")! }
  init(connectionKey: Data? = nil, beforeTruncation: (() -> Void)? = nil) throws {
    listener = try NWListener(using: .tcp, on: .any)
    let ready = DispatchSemaphore(value: 0)
    listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
    listener.newConnectionHandler = { [weak self] connection in
      connection.stateUpdateHandler = { [weak self, weak connection] state in
        if case .ready = state, let self, let connection, let connectionKey {
          let token = Self.token(connection, key: connectionKey)
          self.lock.withLock { self.acceptedTokens.append(token) }
        }
      }
      connection.start(queue: DispatchQueue.global())
      connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, _, _ in
        guard let self, let data, !data.isEmpty else { connection.cancel(); return }
        let lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\r\n")
        let path = lines[0].split(separator: " ").dropFirst().first.map(String.init) ?? ""
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
          guard let colon = line.firstIndex(of: ":") else { continue }
          headers[String(line[..<colon]).lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let request = Request(path: path, headers: headers,
          connectionToken: connectionKey.flatMap { Self.token(connection, key: $0) })
        self.lock.lock(); self.log.append(request); let handler = self.responseHandler; self.lock.unlock()
        let (status, extra, body) = handler?(request) ?? (404, [:], Data())
        if status == 0 { connection.cancel(); return }
        var header = "HTTP/1.1 \(status) Response\r\nConnection: close\r\n"
        if extra["Content-Length"] == nil { header += "Content-Length: \(body.count)\r\n" }
        for (key, value) in extra { header += "\(key): \(value)\r\n" }
        connection.send(content: Data((header + "\r\n").utf8) + body, completion: .contentProcessed { _ in
          if let size = extra["Content-Length"].flatMap(Int.init), size > body.count { beforeTruncation?() }
          connection.cancel()
        })
      }
    }
    listener.start(queue: DispatchQueue(label: "yl.test.dash.http"))
    guard ready.wait(timeout: .now() + 3) == .success else { listener.cancel(); throw NSError(domain: "DashTestServer", code: 1) }
  }
  func close() { handler = nil; listener.cancel() }
  deinit { close() }
}

/// Records the URLSession admission/invalidation contract without triggering
/// Foundation's fatal Objective-C exception on the intentionally broken path.
private final class AdmissionRecordingSession: URLSession, @unchecked Sendable {
  let releaseCreation = DispatchSemaphore(value: 0)
  let cancellationRequested = DispatchSemaphore(value: 0)
  let invalidated = DispatchSemaphore(value: 0)
  private let entered: XCTestExpectation
  private let eventLock = NSLock()
  private var recorded: [String] = []
  private lazy var recordedTask = AdmissionRecordingTask { [weak self] in self?.record($0) }
  var events: [String] { eventLock.lock(); defer { eventLock.unlock() }; return recorded }
  init(entered: XCTestExpectation) { self.entered = entered; super.init() }
  private func record(_ event: String) { eventLock.lock(); recorded.append(event); eventLock.unlock() }
  func requestCancellation() { record("cancel.request"); cancellationRequested.signal() }
  override func dataTask(with request: URLRequest) -> URLSessionDataTask {
    record("create.enter"); entered.fulfill()
    if releaseCreation.wait(timeout: .now() + 4) != .success { record("gate.timeout") }
    record("create.return")
    return recordedTask
  }
  override func invalidateAndCancel() {
    record("invalidate"); recordedTask.cancel(); invalidated.signal()
  }
}

private final class AdmissionRecordingTask: URLSessionDataTask, @unchecked Sendable {
  private let record: (String) -> Void
  init(record: @escaping (String) -> Void) { self.record = record; super.init() }
  override var taskIdentifier: Int { 42 }
  override func resume() { record("resume") }
  override func cancel() { record("cancel") }
}

/// Native rate callbacks can lag the command that retired an item. Keep that
/// observation nonzero deterministically while exercising real backend state.
private final class ResidualRatePlayer: AVPlayer {
  private var observedRate: Float = 0
  override var rate: Float {
    get { observedRate }
    set { observedRate = newValue }
  }
  override func pause() {}
}

private final class DashPixelOutput: AVPlayerItemVideoOutput, @unchecked Sendable {
  let buffer: CVPixelBuffer
  var beforeCopy: (() -> Void)?
  var measuredItemTime = CMTime.zero
  override func itemTime(forHostTime hostTimeInSeconds: CFTimeInterval) -> CMTime { measuredItemTime }
  init(width: Int, height: Int) {
    var result: CVPixelBuffer?
    precondition(CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
      nil, &result) == kCVReturnSuccess)
    buffer = result!
    super.init(pixelBufferAttributes: nil)
  }
  override func hasNewPixelBuffer(forItemTime itemTime: CMTime) -> Bool { true }
  override func copyPixelBuffer(forItemTime itemTime: CMTime, itemTimeForDisplay outItemTimeForDisplay: UnsafeMutablePointer<CMTime>?) -> CVPixelBuffer? { beforeCopy?(); return buffer }
}

// The decoder allocation boundary is controlled; source preparation, FFmpeg
// demux, fallback construction, backend retention, and Load commit stay real.
private final class DashPassiveVTFactory: YlVTSessionFactory {
  func makeSession(formatDescription: CMVideoFormatDescription,
    output: @escaping (YlVTDecodedImage) -> Void) throws -> YlVTSession { DashPassiveVTSession() }
}
private final class DashPassiveVTSession: YlVTSession {
  // Explicit simulated evidence keeps this allocation-boundary test independent of hardware.
  let hardwareEvidence = YlHardwareDecoderEvidence(mode: .hardware)
  let usesHardwareDecoder = true
  func decode(_ sample: CMSampleBuffer, generation: UInt64, reservation: YlVideoDecodeReservation?) -> OSStatus {
    reservation?.release(); return noErr
  }
  func flush() {}
  func invalidate() {}
}

/// Model a render-ahead input node while the actual output timestamp stays
/// current. No native audio device or video decoder is needed for this gate.
private final class DashRenderAheadAudioOutput: YlAudioOutputDriving {
  private let lock = NSLock()
  private var playing = false
  private var callbacks: [() -> Void] = []
  private var inputReads = 0, outputReads = 0
  var volume: Float = 1
  var rate: Float = 1
  var aligned = false
  var clockInvalidation: (() -> Void)?
  var reads: (input: Int, output: Int) { lock.withLock { (inputReads, outputReads) } }
  func setClockInvalidationHandler(_ handler: (() -> Void)?) { clockInvalidation = handler }
  var renderedAudioTime: YlRenderedAudioTime? { read(input: true) }
  var presentationAudioTime: YlRenderedAudioTime? { read(input: false) }
  private func read(input: Bool) -> YlRenderedAudioTime {
    lock.withLock {
      if input { inputReads += 1 } else { outputReads += 1 }
      return .init(sampleTime: playing ? 960 : 0, sampleRate: 48_000,
        hostTimeUs: YlDashPeriodPlayback.now + (input ? 250_000 : 0))
    }
  }
  func configure(sampleRate: Double, channelCount: Int) throws {}
  func configure(format: AVAudioFormat, aligningClockDomains: Bool) throws { aligned = aligningClockDomains }
  func configure(sampleRate: Double, channelCount: Int, aligningClockDomains: Bool) throws { aligned = aligningClockDomains }
  func schedule(_ buffer: YlScheduledAudioBuffer, completion: @escaping () -> Void) { lock.withLock { callbacks.append(completion) } }
  func play() throws { lock.withLock { playing = true } }
  func pause() { lock.withLock { playing = false } }
  func reset() { lock.withLock { callbacks.removeAll() } }
  func dispose() { reset() }
}

private final class DashCatalogClockPlayer: AVPlayer {
  var measuredTime = CMTime.zero
  var resetClockOnReplacement = false
  var timelineDuration: CMTime?
  var timelineRanges: [NSValue] = []
  private var timelineItem: DashCatalogTimelineItem?
  override var currentItem: AVPlayerItem? { timelineItem ?? super.currentItem }
  override func replaceCurrentItem(with item: AVPlayerItem?) {
    if resetClockOnReplacement { measuredTime = .zero }
    timelineItem = item.flatMap { item in
      timelineDuration.map { DashCatalogTimelineItem(asset: item.asset, duration: $0, ranges: timelineRanges) }
    }
    super.replaceCurrentItem(with: item)
  }
  var tick: ((CMTime) -> Void)?
  var seekCompletion: ((Bool) -> Void)?
  var requestedSeek: CMTime?
  var landOnSeek = false
  override func seek(to time: CMTime, toleranceBefore: CMTime, toleranceAfter: CMTime) {
    requestedSeek = time
    if landOnSeek { measuredTime = time }
  }
  override func seek(to time: CMTime, toleranceBefore: CMTime, toleranceAfter: CMTime, completionHandler: @escaping (Bool) -> Void) {
    requestedSeek = time
    if landOnSeek { measuredTime = time }
    seekCompletion = completionHandler
  }
  override func currentTime() -> CMTime { measuredTime }
  override func addPeriodicTimeObserver(forInterval interval: CMTime, queue: DispatchQueue?, using block: @escaping (CMTime) -> Void) -> Any {
    tick = block
    return NSObject()
  }
  override func removeTimeObserver(_ observer: Any) {}
}

private final class DashCatalogTimelineItem: AVPlayerItem, @unchecked Sendable {
  private let measuredDuration: CMTime
  private let measuredRanges: [NSValue]
  init(asset: AVAsset, duration: CMTime, ranges: [NSValue]) {
    measuredDuration = duration; measuredRanges = ranges
    super.init(asset: asset, automaticallyLoadedAssetKeys: nil)
  }
  override var duration: CMTime { measuredDuration }
  override var seekableTimeRanges: [NSValue] { measuredRanges }
}

final class YlDashProgramNativeTests: XCTestCase {
  private final class FragmentHop: YlDashResourceHop {
    let send: () -> Void
    init(_ send: @escaping () -> Void) { self.send = send }
    func start() { send() }
    func cancel() {}
  }

  private func fragment(_ respond: @escaping (Int, URLRequest) -> [YlDashResourceEvent]) throws -> Data {
    let url = URL(string: "https://example.test/fragment.m4s")!
    var requests = 0
    let reader = YlDashProgramResources(source: url, headers: [:], credentials: [:],
      configuration: .init(map: ["maxRetries": 3, "baseRetryDelayMs": 0]),
      factory: { request, receive in
        requests += 1
        let events = respond(requests, request)
        return FragmentHop { events.forEach(receive) }
      })
    let resource = YlDashProgram.Resource(candidates: [.init(url: url, credentialsStripped: false)], range: nil)
    return try reader.read(resource, maximumBytes: 6, cancellation: .init(), resumeFragment: true).data
  }

  private func fragmentHeaders(_ request: URLRequest, tag: String, start: Int = 0) -> YlDashResourceEvent {
    var headers = ["Accept-Ranges": "bytes", "Content-Length": String(6 - start), "ETag": tag]
    if start > 0 { headers["Content-Range"] = "bytes \(start)-5/6" }
    return .headers(HTTPURLResponse(url: request.url!, statusCode: start > 0 ? 206 : 200,
      httpVersion: nil, headerFields: headers)!)
  }

  func testManagedFragmentResumesAfterTwoDropsAndFailedReconnect() throws {
    let lost = YlDashResourceEvent.complete(URLError(.networkConnectionLost))
    let bytes = try fragment { attempt, request in
      let start = [0, 2, 2, 4][attempt - 1]
      XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), start == 0 ? nil : "bytes=\(start)-5")
      XCTAssertEqual(request.value(forHTTPHeaderField: "If-Range"), start == 0 ? nil : "\"v1\"")
      if attempt == 2 { return [lost] }
      return [self.fragmentHeaders(request, tag: "\"v1\"", start: start),
        .body(Data([UInt8(start), UInt8(start + 1)])), attempt == 4 ? .complete(nil) : lost]
    }
    XCTAssertEqual(bytes, Data([0, 1, 2, 3, 4, 5]))
  }

  func testManagedFragmentNeverCombinesDifferentRepresentations() throws {
    for tag in ["\"v1\"", "W/\"v1\"", "unquoted", "\"bad\"tag\""] {
      let bytes = try fragment { attempt, request in
        if attempt == 1 {
          return [self.fragmentHeaders(request, tag: tag), .body(Data([9, 9])),
            .complete(URLError(.networkConnectionLost))]
        }
        XCTAssertEqual(request.value(forHTTPHeaderField: "If-Range"), tag == "\"v1\"" ? tag : nil)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), tag == "\"v1\"" ? "bytes=2-5" : nil)
        return [self.fragmentHeaders(request, tag: "\"v2\""), .body(Data(repeating: 2, count: 6)), .complete(nil)]
      }
      XCTAssertEqual(bytes, Data(repeating: 2, count: 6))
    }
    for (tag, start) in [("\"v2\"", 2), ("\"v1\"", 1)] {
      XCTAssertThrowsError(try fragment { attempt, request in
        if attempt == 1 {
          return [self.fragmentHeaders(request, tag: "\"v1\""), .body(Data([1, 2])),
            .complete(URLError(.networkConnectionLost))]
        }
        return [self.fragmentHeaders(request, tag: tag, start: start), .complete(nil)]
      }) { XCTAssertEqual(($0 as? NativePlayerError)?.code, "network.range_invalid") }
    }
  }

  func testExactProgramParserPreservesPTOAndOverlap() throws {
    let origin = URL(string: "https://origin.test/movie.mpd")!
    let xml = """
      <MPD mediaPresentationDuration="PT7S"><Period start="PT0S" duration="PT4S"><AdaptationSet mimeType="video/mp4"><Representation id="v" bandwidth="1000" width="320" height="180" codecs="avc1.42c01e"><SegmentTemplate initialization="init.mp4" media="$Time$.m4s" timescale="3" presentationTimeOffset="30"><SegmentTimeline><S t="30" d="3" r="3"/></SegmentTimeline></SegmentTemplate></Representation></AdaptationSet></Period><Period start="PT3S" duration="PT4S"><AdaptationSet mimeType="video/mp4"><Representation id="v" bandwidth="1000" width="320" height="180" codecs="avc1.42c01e"><SegmentTemplate initialization="init.mp4" media="$Number$.m4s" duration="1"/></Representation></AdaptationSet></Period></MPD>
      """
    let program = try YlDashProgramDocument.parse(Data(xml.utf8), source: origin, final: origin)
    XCTAssertEqual(try program.timeline.end(of: 0), try YlDashProgramTime(3))
    XCTAssertEqual(try program.timeline.map(sample: YlDashProgramTime(31, 3), offset: program.periods[0].tracks[0].offset, period: 0), try YlDashProgramTime(1, 3))
    XCTAssertEqual(program.timeline.duration, try YlDashProgramTime(7))
  }

  func testManagedTransportReadsExactRangeAndRetainsPayloadBudget() throws {
    let server = try DashHTTPServer(); defer { server.close() }
    server.handler = { request in
      guard request.headers["range"] == "bytes=10-12", request.headers["authorization"] == "fixture" else { return (403, [:], Data()) }
      return (206, ["Content-Range": "bytes 10-12/100"], Data([4, 5, 6]))
    }
    let url = server.url("/sample"), ledger = YlManagedBufferLedger()
    let scope = try ledger.makeScope(maxBytes: 1024 * 1024)
    let reader = YlDashProgramResources(source: url, headers: [:], credentials: ["Authorization": "fixture"], configuration: .init(map: ["maxRetries": 0]), scope: scope)
    let resource = YlDashProgram.Resource(candidates: [.init(url: url, credentialsStripped: false)], range: .init(start: 10, length: 3))
    let payload = try reader.read(resource, maximumBytes: 4, cancellation: .init())
    XCTAssertEqual(payload.data, Data([4, 5, 6])); XCTAssertEqual(payload.resourceLength, 100)
    XCTAssertEqual(server.requests.count, 1)
  }

  func testManagedTransportRejectsWholeResponseToRangeWithoutRetry() throws {
    let server = try DashHTTPServer(); defer { server.close() }
    server.handler = { _ in (200, [:], Data([1, 2, 3])) }
    let url = server.url("/sample"), ledger = YlManagedBufferLedger()
    let scope = try ledger.makeScope(maxBytes: 1024 * 1024)
    let reader = YlDashProgramResources(source: url, headers: [:], credentials: [:], configuration: .init(map: ["maxRetries": 2]), scope: scope)
    let resource = YlDashProgram.Resource(candidates: [.init(url: url, credentialsStripped: false)], range: .init(start: 10, length: 3))
    for _ in 0..<2 {
      XCTAssertThrowsError(try reader.read(resource, maximumBytes: 4, cancellation: .init())) {
        XCTAssertEqual(($0 as? NativePlayerError)?.code, "network.range_invalid")
      }
    }
    XCTAssertEqual(server.requests.count, 1)
  }
}

final class YlDashSampleSourceNativeTests: XCTestCase {
  private func source(_ name: String, kind: YlDashProgram.Track.Kind,
                      token: YlOpenCancellationToken = .init()) throws -> YlDashSampleSource {
    let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: "mp4"))
    let bytes = try Data(contentsOf: url)
    let scope = try YlManagedBufferLedger(maxBytes: 4 * 1024 * 1024).makeScope(maxBytes: nil)
    return try YlDashSampleSource(initialization: .init(data: Data(), finalURL: url, credentialsStripped: false, resourceLength: nil, reservation: nil),
      fragment: .init(data: bytes, finalURL: url, credentialsStripped: false, resourceLength: nil, reservation: nil),
      kind: kind, cancellation: token, scope: scope)
  }
  func testVideoFragmentKeepsOriginalTenSecondTicksAndPacketOwnership() throws {
    var demux: YlDashSampleSource? = try source("p01-video-fragment", kind: .video)
    let packet = try XCTUnwrap(demux?.next())
    XCTAssertEqual(packet.pts, try YlDashProgramTime(10))
    XCTAssertEqual(packet.duration, try YlDashProgramTime(1, 24))
    let format = try XCTUnwrap(demux?.videoFormat)
    demux = nil
    let sample = try packet.videoSample(format: format, pts: CMTime(value: 1, timescale: 3), dts: .invalid, duration: CMTime(value: 1, timescale: 24))
    XCTAssertEqual(CMSampleBufferGetPresentationTimeStamp(sample), CMTime(value: 1, timescale: 3))
    XCTAssertGreaterThan(CMSampleBufferGetTotalSampleSize(sample), 0)
  }
  func testAudioFragmentKeepsTwentySecondOffsetAndNegativePriming() throws {
    let demux = try source("p01-audio-fragment", kind: .audio)
    let converter = YlAppleCompressedAudioConverter()
    try converter.configure(stream: .init(codec: .aac, sampleRate: 48000, channelCount: 1, magicCookie: demux.codecConfiguration, generation: 1))
    let window = try YlDashProgramTimeline.Window(start: YlDashProgramTime(0), end: YlDashProgramTime(47104, 48000))
    var packets = 0, frames = 0, positiveCrossings = 0, previous: Float = 0
    while let packet = try demux.next() {
      let pts = try packet.pts.subtracting(YlDashProgramTime(20))
      if packets == 0 { XCTAssertEqual(pts, try YlDashProgramTime(-1024, 48000)) }
      let input = try YlCompressedAudioPacket(data: packet.audioBytes(), ptsUs: pts.converted(to: 1_000_000, rounding: .floor), durationUs: packet.duration.converted(to: 1_000_000, rounding: .floor), generation: 1)
      if let buffer = try converter.convert(packet: input), let pcm = buffer.payload as? AVAudioPCMBuffer {
        let trim = try YlDashSampleWindow.pcmFrames(pts: pts, sampleRate: 48000, count: Int(pcm.frameLength), window: window)
        let channel = try XCTUnwrap(pcm.floatChannelData?[0])
        for index in trim.skip..<(trim.skip + trim.count) {
          let value = channel[index]
          if previous <= 0 && value > 0 { positiveCrossings += 1 }; previous = value
        }
        frames += trim.count
      }
      packets += 1
    }
    XCTAssertEqual(packets, 47); XCTAssertEqual(frames, 47104)
    XCTAssertEqual(Double(positiveCrossings) * 48000 / Double(frames), 440, accuracy: 4)
  }
  func testMappedVideoActuallyDecodesRedFrameAtProgramZero() throws {
    let demux = try source("p01-video-fragment", kind: .video)
    let packet = try XCTUnwrap(demux.next()), format = try XCTUnwrap(demux.videoFormat)
    let done = expectation(description: "decoded original fragment")
    let decoder = try YlVideoToolboxDecoder(formatDescription: format,
      factory: YlHardwareVTSessionFactory(policy: .systemDefault),
      outputPixelFormat: kCVPixelFormatType_32BGRA, onFrame: { frame in
        XCTAssertEqual(frame.ptsUs, 0)
        CVPixelBufferLockBaseAddress(frame.pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(frame.pixelBuffer, .readOnly) }
        if let base = CVPixelBufferGetBaseAddress(frame.pixelBuffer) {
          let offset = CVPixelBufferGetHeight(frame.pixelBuffer)/2 * CVPixelBufferGetBytesPerRow(frame.pixelBuffer) + CVPixelBufferGetWidth(frame.pixelBuffer)/2 * 4
          let pixel = base.advanced(by: offset).assumingMemoryBound(to: UInt8.self)
          XCTAssertGreaterThan(pixel[2], 240); XCTAssertLessThan(pixel[1], 10); XCTAssertLessThan(pixel[0], 10)
        } else { XCTFail("missing actual decoded pixels") }
        done.fulfill()
      }, onError: { error in XCTFail(error.code + " " + (error.diagnostic ?? "no diagnostic")); done.fulfill() })
    defer { decoder.dispose() }
    let sample = try packet.videoSample(format: format, pts: .zero, dts: .zero, duration: CMTime(value: 1, timescale: 24))
    decoder.decode(sample: sample, generation: 1)
    decoder.drain()
    wait(for: [done], timeout: 3)
  }
  func testCancelledFragmentDoesNotYieldAnotherPacket() throws {
    let token = YlOpenCancellationToken()
    let demux = try source("p01-video-fragment", kind: .video, token: token)
    _ = try demux.next(); token.cancel()
    XCTAssertThrowsError(try demux.next()) { XCTAssertEqual(($0 as? NativePlayerError)?.code, "network.cancelled") }
  }
}

extension YlDashSampleSourceNativeTests {
  func testManagedProgramCursorLoadsIndependentPTOThroughActualTransport() throws {
    let server = try DashHTTPServer(); defer { server.close() }
    let video = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: "p01-video-fragment", withExtension: "mp4")))
    let audio = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: "p01-audio-fragment", withExtension: "mp4")))
    let mpd = Data("""
      <MPD mediaPresentationDuration="PT0.5S"><Period><AdaptationSet mimeType="video/mp4"><Representation id="v" codecs="avc1.42c01e" bandwidth="350000" width="320" height="180"><SegmentTemplate timescale="12288" presentationTimeOffset="122880" initialization="v-init" media="v-segment"><SegmentTimeline><S t="122880" d="12288"/></SegmentTimeline></SegmentTemplate></Representation></AdaptationSet><AdaptationSet mimeType="audio/mp4"><Representation id="a" codecs="mp4a.40.2" bandwidth="64000" audioSamplingRate="48000"><SegmentTemplate timescale="48000" presentationTimeOffset="960000" initialization="a-init" media="a-segment"><SegmentTimeline><S t="960000" d="47104"/></SegmentTimeline></SegmentTemplate></Representation></AdaptationSet></Period></MPD>
      """.utf8)
    func split(_ bytes: Data) -> Int {
      var offset = 0
      while offset + 8 <= bytes.count {
        let size = bytes[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
        if String(decoding: bytes[(offset + 4)..<(offset + 8)], as: UTF8.self) == "sidx" { return offset }
        if size < 8 { return 0 }; offset += size
      }
      return 0
    }
    let videoSplit = split(video), audioSplit = split(audio)
    XCTAssertGreaterThan(videoSplit, 0); XCTAssertGreaterThan(audioSplit, 0)
    server.handler = { request in
      guard request.headers["authorization"] == "owned" else { return (403, [:], Data()) }
      let bytes: Data
      switch request.path {
      case "/program.mpd": bytes = mpd
      case "/v-init": bytes = Data(video.prefix(videoSplit))
      case "/v-segment": bytes = Data(video.dropFirst(videoSplit))
      case "/a-init": bytes = Data(audio.prefix(audioSplit))
      case "/a-segment": bytes = Data(audio.dropFirst(audioSplit))
      default: return (404, [:], Data())
      }
      return (200, [:], bytes)
    }
    let url = server.url("/program.mpd"), token = YlOpenCancellationToken()
    let scope = try YlManagedBufferLedger(maxBytes: 32 * 1024 * 1024).makeScope(maxBytes: nil)
    let resources = YlDashProgramResources(source: url, headers: [:], credentials: ["Authorization": "owned"], configuration: .init(map: ["maxRetries": 0]), scope: scope)
    let program = try YlDashProgramLoader.load(url: url, resources: resources, cancellation: token)
    XCTAssertEqual(program.timeline.duration, try YlDashProgramTime(1, 2))
    for track in program.periods[0].tracks {
      let cursor = try YlDashTrackCursor(track: track, window: program.timeline.windows[0], position: YlDashProgramTime(0), resources: resources, cancellation: token, scope: scope)
      let first = try XCTUnwrap(cursor.next())
      XCTAssertEqual(first.pts, try YlDashProgramTime(track.kind == .video ? 0 : -1024, track.kind == .video ? 1 : 48000))
    }
    XCTAssertEqual(server.requests.count, 5)
  }
}

extension YlDashSampleSourceNativeTests {
  func testPCMClipPreservesSamplesAndAllocationAtFractionalBoundaries() throws {
    for interleaved in [false, true] {
      let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 2, interleaved: interleaved))
      let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024))
      pcm.frameLength = 1024
      let list = UnsafeMutableAudioBufferListPointer(pcm.mutableAudioBufferList)
      for channel in list {
        let samples = try XCTUnwrap(channel.mData).assumingMemoryBound(to: Float.self)
        for index in 0..<Int(channel.mDataByteSize)/4 { samples[index] = Float(index) }
      }
      let start = try YlDashProgramTime(167936, 48000)
      let window = try YlDashProgramTimeline.Window(start: start.adding(YlDashProgramTime(1, 96000)), end: YlDashProgramTime(7, 2))
      let source = YlScheduledAudioBuffer(payload: pcm, ptsUs: 0, durationUs: 0, byteCount: 8192, generation: 7)
      let clipped = try XCTUnwrap(YlDashPCMClipper.clip(source, pts: start, window: window))
      XCTAssertEqual(clipped.ptsUs + clipped.durationUs, 3_500_000, "Fractional start and duration end exactly at the window boundary")
      XCTAssertEqual(pcm.frameLength, 63); XCTAssertEqual(clipped.byteCount, 8192); XCTAssertEqual(clipped.generation, 7)
      XCTAssertEqual(try XCTUnwrap(pcm.floatChannelData?[0])[0], interleaved ? 2 : 1)
    }
  }
}

private final class DashProgramTexture: YlTextureOutput {
  let textureId: Int64 = 991
  var frames = 0, clears = 0
  var visible = false
  var rgb: [UInt8] = []
  private let context = CIContext(options: [.cacheIntermediates: false, .workingColorSpace: NSNull(), .outputColorSpace: NSNull()])
  func publish(_ pixelBuffer: CVPixelBuffer?) {
    guard let pixelBuffer else { return }
    frames += 1; visible = true
    var rgba = [UInt8](repeating: 0, count: 4)
    let image = CIImage(cvPixelBuffer: pixelBuffer)
    context.render(image, toBitmap: &rgba, rowBytes: 4,
      bounds: CGRect(x: image.extent.midX, y: image.extent.midY, width: 1, height: 1),
      format: .RGBA8, colorSpace: nil)
    rgb = Array(rgba.prefix(3))
  }
  func resize(width: Int, height: Int) {}
  func clear() { clears += 1; visible = false }
  func dispose() {}
}
private final class DashProgramDisplay: YlDisplayDriving {
  var isPaused = false
  let tick: () -> Void
  init(_ tick: @escaping () -> Void) { self.tick = tick }
  func invalidate() { isPaused = true }
  func fire() { if !isPaused { tick() } }
}

extension YlDashSampleSourceNativeTests {
  @MainActor func testProgramBackendPlaysAndClipsActualHalfSecond() async throws {
    let server = try DashHTTPServer(); defer { server.close() }
    let bundle = Bundle(for: Self.self)
    let video = try Data(contentsOf: XCTUnwrap(bundle.url(forResource: "p01-video-fragment", withExtension: "mp4")))
    let audio = try Data(contentsOf: XCTUnwrap(bundle.url(forResource: "p01-audio-fragment", withExtension: "mp4")))
    let xml = Data("""
      <MPD mediaPresentationDuration="PT0.5S"><Period duration="PT0.5S"><AdaptationSet mimeType="video/mp4"><Representation id="v" codecs="avc1.42c01e" bandwidth="350000" width="320" height="180"><SegmentTemplate timescale="12288" presentationTimeOffset="122880" initialization="vi" media="vs"><SegmentTimeline><S t="122880" d="12288"/></SegmentTimeline></SegmentTemplate></Representation></AdaptationSet><AdaptationSet mimeType="audio/mp4"><Representation id="a" codecs="mp4a.40.2" bandwidth="64000" audioSamplingRate="48000"><SegmentTemplate timescale="48000" presentationTimeOffset="960000" initialization="ai" media="as"><SegmentTimeline><S t="960000" d="47104"/></SegmentTimeline></SegmentTemplate></Representation></AdaptationSet></Period></MPD>
      """.utf8)
    server.handler = { request in
      let data: Data
      switch request.path {
      case "/vi": data = Data(video.prefix(806))
      case "/vs": data = Data(video.dropFirst(806))
      case "/ai": data = Data(audio.prefix(764))
      case "/as": data = Data(audio.dropFirst(764))
      default: return (404, [:], Data())
      }
      return (200, [:], data)
    }
    let url = server.url("/manifest.mpd"), token = YlOpenCancellationToken()
    let scope = try YlManagedBufferLedger(maxBytes: 32 * 1024 * 1024).makeScope(maxBytes: nil)
    let resources = YlDashProgramResources(source: url, headers: [:], credentials: [:], configuration: .init(map: [:]), scope: scope)
    let program = try YlDashProgramDocument.parse(xml, source: url, final: url)
    let prepared = try YlPreparedDashProgram(program: program, resources: resources, scope: scope, cancellation: token)
    let texture = DashProgramTexture(); var display: DashProgramDisplay?
    var states: [YlNativeState] = [], failures: [NativePlayerError] = [], observations: [YlDashPlaybackObservation] = []
    let services = YlPlatformServices(platform: .current, textureOutput: texture,
      makeDisplayDriver: { let driver = DashProgramDisplay($0); display = driver; return driver })
    let backend = try YlDashProgramBackend(prepared: prepared, services: services, generation: 1, loadRequestId: "fixture", observe: { observations.append($0) }, emit: { callback in
      if case .state(let state) = callback.event { states.append(state) }
      if case .failure(let error) = callback.event { failures.append(error) }
    })
    defer { backend.dispose() }
    try backend.activate()
    XCTAssertEqual(states.last?.status, "ready")
    XCTAssertNil(states.last?.audioTracks.first?.label)
    XCTAssertEqual(states.last?.geometry?.encodedSize, CGSize(width: 320, height: 180))
    try backend.play()
    for _ in 0..<250 {
      display?.fire()
      if states.last?.status == "completed" || !failures.isEmpty { break }
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertTrue(failures.isEmpty, failures.map(\.code).joined(separator: ","))
    XCTAssertEqual(states.last?.status, "completed"); XCTAssertEqual(states.last?.positionMs, 500)
    XCTAssertGreaterThan(texture.frames, 3)
    let times = observations.compactMap { event -> Int64? in if case .video(let time, _) = event { return time }; return nil }
    XCTAssertFalse(times.isEmpty); XCTAssertTrue(times.allSatisfy { $0 >= 0 && $0 < 500_000 })
    XCTAssertNil(backend.copyPixelBuffer())
    backend.stop(); backend.dispose(); backend.dispose()
  }
}

/// Uses the exact committed MPD/media bytes, served through the real managed transport.
@MainActor private final class DashProgramHarness {
  let server: DashHTTPServer
  let texture = DashProgramTexture()
  let scope: YlManagedBufferScope
  var display: DashProgramDisplay?
  var backend: YlDashProgramBackend!
  var states: [YlNativeState] = []
  var errors: [NativePlayerError] = []
  var video: [(Int64, UInt64, [UInt8])] = []
  var audio: [YlAudioClockSample] = []
  var periods: [(Int, Int64)] = []
  var joint: [[String: Any]] = []
  private var lastJointFrame: String?
  init(_ name: String, collectJoint: Bool = false, transform: ((String) -> String)? = nil, beforeRequest: ((String) -> Void)? = nil) throws {
    server = try DashHTTPServer()
    let data = try Data(contentsOf: XCTUnwrap(Bundle(for: YlDashSampleSourceNativeTests.self).url(forResource: "p01-program-fixtures", withExtension: "json")))
    let encoded = try JSONDecoder().decode([String: String].self, from: data)
    var files = encoded.compactMapValues { Data(base64Encoded: $0) }
    if let transform, let original = files[name + ".mpd"], let xml = String(data: original, encoding: .utf8) {
      files[name + ".mpd"] = Data(transform(xml).utf8)
    }
    let servedFiles = files
    server.handler = { request in
      beforeRequest?(request.path)
      guard let bytes = servedFiles[String(request.path.dropFirst())] else { return (404, [:], Data()) }
      if let range = request.headers["range"], range.hasPrefix("bytes=") {
        let pair = range.dropFirst(6).split(separator: "-")
        guard pair.count == 2, let start = Int(pair[0]), let end = Int(pair[1]), start >= 0, end >= start, end < bytes.count else { return (416, [:], Data()) }
        return (206, ["Content-Range": "bytes \(start)-\(end)/\(bytes.count)"], Data(bytes[start...end]))
      }
      return (200, [:], bytes)
    }
    let url = server.url("/" + name + ".mpd"), token = YlOpenCancellationToken()
    scope = try YlManagedBufferLedger(maxBytes: 64 * 1024 * 1024).makeScope(maxBytes: nil)
    let resources = YlDashProgramResources(source: url, headers: [:], credentials: [:], configuration: .init(map: [:]), scope: scope)
    let program = try YlDashProgramLoader.load(url: url, resources: resources, cancellation: token)
    let prepared = try YlPreparedDashProgram(program: program, resources: resources, scope: scope, cancellation: token)
    let services = YlPlatformServices(platform: .current, textureOutput: texture,
      makeDisplayDriver: { [weak self] in let value = DashProgramDisplay($0); self?.display = value; return value })
    backend = try YlDashProgramBackend(prepared: prepared, services: services, generation: 21, loadRequestId: "full-fixture", observe: { [weak self] event in
      guard let self else { return }
      switch event {
      case .video(let pts, let epoch): self.video.append((pts, epoch, self.texture.rgb))
      case .audio(let sample):
        self.audio.append(sample)
        if collectJoint, self.texture.visible, let frame = self.video.last,
           frame.1 == sample.generation {
          let key = "\(frame.1):\(frame.0)"
          let now = Int64(ProcessInfo.processInfo.systemUptime * 1_000_000)
          if key != self.lastJointFrame, let consumed = sample.position(atHostTimeUs: now) {
            self.lastJointFrame = key
            self.joint.append(["videoPtsUs": frame.0, "epoch": frame.1,
              "rgb": frame.2.map(Int.init), "audioPositionUs": sample.positionUs,
              "audioHostUs": sample.hostTimeUs, "observedHostUs": now,
              "audioProjectedUs": consumed, "deltaUs": frame.0 - consumed])
          }
        }
      case .period(let index, let wait): self.periods.append((index, wait))
      }
    }, emit: { [weak self] callback in
      if case .state(let state) = callback.event { self?.states.append(state) }
      if case .failure(let error) = callback.event { self?.errors.append(error) }
    })
    try backend.activate()
  }
  func advance(until condition: () -> Bool, seconds: Double = 7) async throws {
    let end = ProcessInfo.processInfo.systemUptime + seconds
    while !condition() && errors.isEmpty && ProcessInfo.processInfo.systemUptime < end {
      display?.fire(); try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertTrue(errors.isEmpty, errors.map { $0.code + ": " + $0.message }.joined(separator: ","))
    XCTAssertTrue(condition(), "timeout; state=\(states.last?.status ?? "none") position=\(states.last?.positionMs ?? -1) frames=\(video.count)")
  }
  func seek(_ milliseconds: Int64) async throws {
    let backend = backend!
    try await Task.detached { try backend.seek(toMs: milliseconds, cancellationToken: nil) }.value
  }
  func close() { backend.dispose(); server.close() }
}

extension YlDashSampleSourceNativeTests {
  @MainActor func testProgramBackendClipsThreePointFiveAndSeeksOriginalClock() async throws {
    let harness = try DashProgramHarness("clip-end"); defer { harness.close() }
    try harness.backend.play()
    try await harness.advance(until: { harness.states.last?.status == "completed" })
    XCTAssertEqual(harness.states.last?.positionMs, 3500)
    XCTAssertTrue(harness.video.allSatisfy { $0.0 >= 0 && $0.0 < 3_500_000 })
    for (target, rgb) in [(Int64(500_000), [255, 0, 0]), (Int64(3_450_000), [255, 255, 255])] {
      let marker = try XCTUnwrap(harness.video.last { $0.0 <= target })
      XCTAssertLessThan(target - marker.0, 100_000)
      XCTAssertEqual(marker.2.count, 3)
      for (a, b) in zip(marker.2, rgb) { XCTAssertLessThan(abs(Int(a) - b), 12, "marker \(target): \(marker.2)") }
    }
    XCTAssertFalse(harness.audio.isEmpty)
    XCTAssertNil(harness.backend.copyPixelBuffer())
    for target: Int64 in [3800, 500, 3450, 3500, 500] {
      let before = harness.video.count
      try await harness.seek(target)
      if target < 3500 {
        try await harness.advance(until: { harness.video.count > before })
        let first = harness.video[before]
        XCTAssertGreaterThanOrEqual(first.0, target * 1000)
        XCTAssertLessThan(first.0 - target * 1000, 100_000)
      } else { XCTAssertNil(harness.backend.copyPixelBuffer()); XCTAssertEqual(harness.states.last?.positionMs, 3500) }
    }
    harness.backend.stop(); XCTAssertNil(harness.backend.copyPixelBuffer())
  }
  @MainActor func testContinuousFramesAndDelayedPeriodDoNotClearTheSurface() async throws {
    let release = DispatchSemaphore(value: 0)
    let harness = try DashProgramHarness("manifest", beforeRequest: { path in
      if path == "/period1/init-0.m4s" { _ = release.wait(timeout: .now() + 8) }
    })
    defer { release.signal(); harness.close() }
    try harness.backend.setPlaybackSpeed(1.25)
    try harness.backend.play()
    try await harness.advance(until: {
      harness.server.requests.contains { $0.path == "/period1/init-0.m4s" }
    })
    let count = harness.texture.frames
    XCTAssertGreaterThan(count, 20)
    XCTAssertEqual(harness.texture.clears, 0, "Continuous frames must replace one another directly")
    for _ in 0..<10 { harness.display?.fire(); try await Task.sleep(nanoseconds: 10_000_000) }
    XCTAssertTrue(harness.texture.visible)
    XCTAssertEqual(harness.texture.frames, count, "Holding a surface is not a new frame")
    XCTAssertNil(harness.backend.copyPixelBuffer()?.takeRetainedValue())
    release.signal()
    try await harness.advance(until: { harness.video.contains { $0.0 >= 4_000_000 } })
    XCTAssertEqual(harness.texture.clears, 0)
    harness.backend.stop()
    XCTAssertFalse(harness.texture.visible)
  }

  @MainActor func testProgramBackendIndependentPTOAndNaturalPeriods() async throws {
    for name in ["independent-pto", "manifest", "gap", "overlap"] {
      let harness = try DashProgramHarness(name)
      defer { harness.close() }
      try harness.backend.setPlaybackSpeed(2)
      try harness.backend.play()
      try await harness.advance(until: { harness.states.last?.status == "completed" }, seconds: 10)
      let duration: Int64 = name == "gap" ? 9000 : name == "overlap" ? 7000 : name == "manifest" ? 8000 : 4000
      XCTAssertEqual(harness.states.last?.positionMs, duration, name)
      XCTAssertTrue(harness.video.allSatisfy { $0.0 >= 0 && $0.0 < duration * 1000 }, name)
      if name != "independent-pto" {
        let boundary: Int64 = name == "gap" ? 5_000_000 : name == "overlap" ? 3_000_000 : 4_000_000
        XCTAssertTrue(harness.video.contains { $0.0 >= boundary && $0.2.count == 3 && $0.2[0] > 240 && $0.2[1] > 240 && $0.2[2] < 12 }, name)
        XCTAssertEqual(harness.periods.map(\.0), [1], name)
        if name == "gap" { XCTAssertFalse(harness.video.contains { (4_000_000..<5_000_000).contains($0.0) }) }
        if name == "overlap" { XCTAssertFalse(harness.video.contains { $0.1 == 1 && $0.0 >= 3_000_000 }) }
      }
      harness.close()
      try await Task.sleep(nanoseconds: 100_000_000)
      XCTAssertEqual(harness.scope.ledger.snapshot.currentBytes, 0, name)
    }
  }
}

extension YlDashSampleSourceNativeTests {
  @MainActor func testPublicProgramLoadCommandsAndManagedPolicy() async throws {
    let server = try DashHTTPServer(); defer { server.close() }
    let data = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: "p01-program-fixtures", withExtension: "json")))
    let files = try JSONDecoder().decode([String: String].self, from: data).compactMapValues { Data(base64Encoded: $0) }
    server.handler = { request in
      let path = request.path.replacingOccurrences(of: "/proxy/mpd/", with: "/")
      let name = path == "/.bin" ? "independent-pto.mpd" : String(path.dropFirst())
      guard request.headers["authorization"] == "owned-program", let bytes = files[name] else { return (403, [:], Data()) }
      if name.hasSuffix(".mpd") {
        let xml = String(decoding: bytes, as: UTF8.self).replacingOccurrences(of: "<MPD ",
          with: "<MPD xmlns:xsi=\"http://www.w3.org/2001/XMLSchema-instance\" xsi:schemaLocation=\"urn:mpeg:dash:schema:mpd:2011 DASH-MPD.xsd\" ")
        return (200, ["Content-Type": "application/dash+xml"], Data(xml.utf8))
      }
      return (200, [:], bytes)
    }
    for mode in 0..<3 {
      let texture = DashProgramTexture(); var display: DashProgramDisplay?
      var states: [YlNativeState] = [], errors: [NativePlayerError] = []
      let services = YlPlatformServices(platform: .current, textureOutput: texture,
        makeDisplayDriver: { let value = DashProgramDisplay($0); display = value; return value })
      let coordinator = YlAppleSessionCoordinator(playerId: 99, services: services,
        configuration: .init(map: ["audioPolicy": "appManaged"]),
        textureOwner: .init(output: texture, onFrame: { _ in }), emit: { identity, event in
          XCTAssertEqual(identity.sessionId, "program-public")
          if case .state(let state) = event.event { states.append(state) }
          if case .failure(let error) = event.event { errors.append(error) }
        })
      defer { coordinator.dispose() }
      let source = YlAppleSourceDescriptor(uri: server.url(mode == 0 ? "/proxy/mpd/.bin" : "/independent-pto.mpd").absoluteString,
        kind: .network, formatHint: mode == 0 ? .automatic : .dash, credentials: ["Authorization": "owned-program"],
        networkPolicy: mode == 1 ? .managed : .platformDefault,
        loadOptions: .init(autoplay: true, startPositionMs: 500, decoderPolicy: mode == 2 ? .hardwareRequired : .systemDefault))
      do { try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
        coordinator.load(.init(source: source), identity: .init(sessionId: "program-public", loadRequestId: "load"),
          willCommit: { XCTAssertTrue($0) }, didCommit: {}, didRollback: {},
          completion: { continuation.resume(with: $0.mapError { $0 as Error }) })
      }
      } catch let error as NativePlayerError {
        #if targetEnvironment(simulator)
        if mode == 2 {
          // This is strict-policy denial coverage, never hardware playback evidence.
          XCTAssertEqual(error.code, "decoder.unavailable")
          XCTAssertNil(coordinator.identity); XCTAssertEqual(texture.frames, 0)
          continue
        }
        #endif
        XCTFail("Load mode \(mode): \(error.code)"); throw error
      }
      func command(_ value: YlApplePlaybackCommand) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
          coordinator.execute(value) { continuation.resume(with: $0.mapError { $0 as Error }) }
        }
      }
      func frames(after count: Int) async throws {
        for _ in 0..<250 {
          display?.fire()
          if texture.frames > count || !errors.isEmpty { break }
          try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertGreaterThan(texture.frames, count)
        XCTAssertTrue(errors.isEmpty, errors.map(\.code).joined(separator: ","))
      }
      try await frames(after: 0)
      let current = try XCTUnwrap(states.last)
      XCTAssertEqual(current.engine, .managedFallback)
      if mode == 2 { XCTAssertTrue(current.isHardwareDecoding); XCTAssertEqual(current.decoderEvidence?.mode, .hardware) }
      XCTAssertGreaterThanOrEqual(current.positionMs, 500)
      XCTAssertEqual(current.durationMs, 4000)
      let audio = try XCTUnwrap(current.audioTracks.first?.id), video = try XCTUnwrap(current.videoTracks.first?.id)
      try await command(.pause)
      try await command(.seek(2500))
      try await command(.constraints(.init(maxWidth: 320, maxHeight: 180, maxBitrate: 350000)))
      try await command(.videoTrack(video))
      try await command(.track(audio))
      let count = texture.frames
      try await command(.play); try await frames(after: count)
      do { try await command(.track("absent-content")); XCTFail("missing audio silently substituted") }
      catch { XCTAssertEqual((error as? NativePlayerError)?.code, "track.not_found") }
      XCTAssertEqual(coordinator.identity?.sessionId, "program-public")
      coordinator.deactivate()
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
        coordinator.beginActivation(forcePlay: true, willCommit: { XCTAssertTrue($0) }, didCommit: {}, didRollback: {},
          completion: { continuation.resume(with: $0.mapError { $0 as Error }) })
      }
      let restored = texture.frames
      try await command(.play); try await frames(after: restored)
      try await command(.seek(4000))
      let completedFrames = texture.frames
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
        coordinator.beginActivation(forcePlay: true, willCommit: { _ in }, didCommit: {}, didRollback: {},
          completion: { continuation.resume(with: $0.mapError { $0 as Error }) })
      }
      try await frames(after: completedFrames)
      XCTAssertLessThan(states.last?.positionMs ?? 4000, 4000)
      coordinator.stop(); coordinator.dispose()
    }
  }
}

extension YlDashSampleSourceNativeTests {
  func testActualDecodedPCMClipsExactlyThreePointFiveSecondsAndKeepsBothToneMarkers() throws {
    let bundle = Bundle(for: Self.self)
    let encoded = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: XCTUnwrap(bundle.url(forResource: "p01-program-fixtures", withExtension: "json"))))
    let files = encoded.compactMapValues { Data(base64Encoded: $0) }
    let url = URL(string: "https://owned.example/clip")!
    let scope = try YlManagedBufferLedger(maxBytes: 32 * 1024 * 1024).makeScope(maxBytes: nil)
    let window = try YlDashProgramTimeline.Window(start: YlDashProgramTime(0), end: YlDashProgramTime(7, 2))
    let converter = YlDashAudioConverter(window: window, scope: scope)
    var configured = false, frames = 0
    let windows = [12000..<36000, 156000..<167520]
    var counts = [0, 0], crossings = [0, 0], previous: [Float] = [0, 0]
    for number in 1...5 {
      let initialization = try XCTUnwrap(files["period0/init-1.m4s"])
      let fragment = try XCTUnwrap(files[String(format: "period0/chunk-1-%05d.m4s", number)])
      let source = try YlDashSampleSource(initialization: .init(data: initialization, finalURL: url, credentialsStripped: false, resourceLength: nil, reservation: nil),
        fragment: .init(data: fragment, finalURL: url, credentialsStripped: false, resourceLength: nil, reservation: nil), kind: .audio, cancellation: .init(), scope: scope)
      if !configured {
        try converter.configure(stream: .init(codec: .aac, sampleRate: 48000, channelCount: 1, magicCookie: source.codecConfiguration, generation: 1))
        configured = true
      }
      while let packet = try source.next() {
        let key = try packet.pts.converted(to: 1_000_000, rounding: .floor)
        try converter.register(packet.pts, forMicroseconds: key)
        let input = try YlCompressedAudioPacket(data: packet.audioBytes(), ptsUs: key,
          durationUs: packet.duration.converted(to: 1_000_000, rounding: .ceil), generation: 1)
        guard let decoded = try converter.convert(packet: input), let pcm = decoded.payload as? AVAudioPCMBuffer else { continue }
        let samples = try XCTUnwrap(pcm.floatChannelData?[0])
        let start = Int((Double(decoded.ptsUs) * 48000 / 1_000_000).rounded())
        frames += Int(pcm.frameLength)
        XCTAssertGreaterThanOrEqual(start, 0)
        XCTAssertLessThanOrEqual(start + Int(pcm.frameLength), 168000)
        for index in 0..<Int(pcm.frameLength) {
          for marker in 0..<2 where windows[marker].contains(start + index) {
            if previous[marker] <= 0 && samples[index] > 0 { crossings[marker] += 1 }
            previous[marker] = samples[index]; counts[marker] += 1
          }
        }
      }
    }
    XCTAssertEqual(frames, 168000)
    XCTAssertEqual(counts, windows.map(\.count))
    for marker in 0..<2 {
      XCTAssertEqual(Double(crossings[marker]) * 48000 / Double(counts[marker]), marker == 0 ? 440 : 1760, accuracy: 8)
    }
    converter.reset()
  }
}


extension YlDashSampleSourceNativeTests {
  @MainActor func testProgramSeekIntoDeclaredEmptyTailCompletesWithoutInventingSamples() async throws {
    let harness = try DashProgramHarness("independent-pto", transform: { $0.replacingOccurrences(of: "PT4S", with: "PT5S") })
    defer { harness.close() }
    try await harness.seek(4500)
    try harness.backend.play()
    try await harness.advance(until: { harness.states.last?.status == "completed" }, seconds: 2)
    XCTAssertEqual(harness.states.last?.positionMs, 5000)
    XCTAssertTrue(harness.video.isEmpty)
    XCTAssertTrue(harness.audio.isEmpty)
    XCTAssertNil(harness.backend.copyPixelBuffer())
  }

  @MainActor func testProgramCrossCodecResolutionAndBackwardSeekPublishRealHEVCPixels() async throws {
    let harness = try DashProgramHarness("cross-codec"); defer { harness.close() }
    harness.backend.emitState()
    let fixed = try XCTUnwrap(harness.states.last?.videoTracks.first?.id), backend = harness.backend!
    try await Task.detached {
      try backend.updateVideoConstraints(.init(maxWidth: 640, maxHeight: 360, maxBitrate: 650000), cancellationToken: nil)
      try backend.selectVideoTrack(fixed, cancellationToken: nil)
    }.value
    try harness.backend.play()
    try await harness.advance(until: { harness.states.last?.status == "completed" }, seconds: 6)
    XCTAssertTrue(harness.states.contains { $0.videoWidth == 640 && $0.videoHeight == 360 })
    XCTAssertNil(harness.backend.videoSelection.fixedTrackId)
    XCTAssertEqual(harness.backend.videoSelection.reason, "trackUnavailable")
    XCTAssertTrue(harness.video.contains { $0.0 >= 1_500_000 && $0.0 < 2_500_000 && $0.2.count == 3 && $0.2[0] > 240 && $0.2[1] > 240 && $0.2[2] < 12 })
    XCTAssertTrue(harness.video.contains { $0.0 >= 2_500_000 && $0.2.count == 3 && $0.2[0] < 12 && $0.2[1] > 240 && $0.2[2] > 240 })
    for target: Int64 in [500, 2000, 750] {
      let before = harness.video.count
      try await harness.seek(target)
      try await harness.advance(until: { harness.video.count > before })
      XCTAssertEqual(harness.states.last?.videoWidth, target < 1500 ? 320 : 640)
      XCTAssertGreaterThanOrEqual(harness.video[before].0, target * 1000)
    }
  }

  @MainActor func testProgramAudioIdentitySurvivesCatalogAddition() async throws {
    let harness = try DashProgramHarness("audio-added"); defer { harness.close() }
    harness.backend.emitState()
    let first = try XCTUnwrap(harness.states.last)
    let audio = try XCTUnwrap(first.audioTracks.first?.id)
    let video = try XCTUnwrap(first.videoTracks.first?.id)
    let backend = harness.backend!
    try await Task.detached { try backend.selectAudioTrack(audio, cancellationToken: nil); try backend.selectVideoTrack(video, cancellationToken: nil) }.value
    try harness.backend.play()
    try await harness.advance(until: { harness.states.last?.status == "completed" })
    XCTAssertEqual(harness.states.last?.audioTracks.count, 2)
    XCTAssertEqual(harness.states.last?.audioTracks.first(where: \.isSelected)?.id, audio)
    XCTAssertTrue(harness.errors.isEmpty)
  }

  @MainActor func testProgramMissingExplicitAudioRejectsCandidateWithoutReplacingAcceptedTrack() async throws {
    let harness = try DashProgramHarness("audio-removed"); defer { harness.close() }
    harness.backend.emitState()
    let audio = try XCTUnwrap(harness.states.last?.audioTracks.first?.id)
    let backend = harness.backend!
    try await Task.detached { try backend.selectAudioTrack(audio, cancellationToken: nil) }.value
    let requestedCandidateMedia = { harness.server.requests.filter { $0.path.hasPrefix("/period1/") }.count }
    let initialRequests = requestedCandidateMedia()
    do { try await harness.seek(2000); XCTFail("missing explicit audio must reject") }
    catch { XCTAssertEqual((error as? NativePlayerError)?.code, "track.not_found") }
    harness.backend.emitState()
    XCTAssertEqual(harness.states.last?.audioTracks.first(where: \.isSelected)?.id, audio)
    XCTAssertLessThan(harness.states.last?.positionMs ?? 3000, 1500)
    try harness.backend.play()
    try await harness.advance(until: { !harness.video.isEmpty }, seconds: 2)
    XCTAssertTrue(harness.periods.isEmpty, "Pinning the active audio must preserve the accepted playback pipeline")
    for _ in 0..<400 {
      harness.display?.fire()
      if !harness.errors.isEmpty { break }
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertEqual(harness.errors.last?.code, "track.not_found",
      "state=\(harness.states.last?.status ?? "none") positionMs=\(harness.states.last?.positionMs ?? -1) videoFrames=\(harness.video.count) audioSamples=\(harness.audio.count) lastAudioUs=\(harness.audio.last?.positionUs ?? -1) \(backend.playbackDiagnostics)")
    XCTAssertEqual(requestedCandidateMedia(), initialRequests, "The manifest already rules out this audio selection")
    XCTAssertEqual(harness.states.last?.audioTracks.first(where: \.isSelected)?.id, audio)
  }
}


extension YlDashSampleSourceNativeTests {
  @MainActor func testProgramVideoOnlyWaitsForActualCoverageAndResumesAfterDelayedFragment() async throws {
    let held = expectation(description: "video fragment pending"), release = DispatchSemaphore(value: 0)
    let harness = try DashProgramHarness("independent-pto", transform: { xml in
      var xml = xml
      let start = xml.range(of: "<AdaptationSet contentType=\"audio\"")!.lowerBound
      let end = xml.range(of: "</AdaptationSet>", range: start..<xml.endIndex)!.upperBound
      xml.removeSubrange(start..<end); return xml
    }, beforeRequest: { path in
      if path == "/independent/chunk-0-00002.m4s" { held.fulfill(); _ = release.wait(timeout: .now() + 6) }
    })
    defer { release.signal(); harness.close() }
    try harness.backend.play()
    try await harness.advance(until: { harness.server.requests.contains { $0.path == "/independent/chunk-0-00002.m4s" } }, seconds: 2)
    await fulfillment(of: [held], timeout: 2)
    for _ in 0..<150 { harness.display?.fire(); try await Task.sleep(nanoseconds: 10_000_000) }
    harness.backend.emitState()
    XCTAssertLessThanOrEqual(harness.states.last?.positionMs ?? .max, 1000)
    XCTAssertEqual(harness.states.last?.status, "buffering")
    XCTAssertNil(harness.backend.copyPixelBuffer(), "expired frame must not cover missing media")
    XCTAssertTrue(harness.texture.visible, "Keep the last image while waiting for the next fragment")
    release.signal()
    try await harness.advance(until: { harness.states.last?.status == "completed" }, seconds: 5)
    XCTAssertFalse(harness.texture.visible)
    XCTAssertTrue(harness.video.contains { $0.0 >= 1_000_000 && $0.0 < 1_100_000 }, "resume cannot skip the delayed fragment")
  }

  @MainActor func testProgramCancelledCandidateCannotChangeCatalogOrAcceptedOutput() async throws {
    let held = expectation(description: "candidate pending"), release = DispatchSemaphore(value: 0)
    let harness = try DashProgramHarness("cross-codec", beforeRequest: { path in
      if path == "/hevc/init-0.m4s" { held.fulfill(); _ = release.wait(timeout: .now() + 5) }
    })
    defer { release.signal(); harness.close() }
    let backend = harness.backend!, token = YlOpenCancellationToken()
    let pending = Task.detached { try backend.seek(toMs: 2000, cancellationToken: token) }
    await fulfillment(of: [held], timeout: 2)
    token.cancel()
    do { try await pending.value; XCTFail("cancelled seek committed") }
    catch { XCTAssertTrue(token.isCancelled) }
    release.signal()
    harness.backend.emitState()
    XCTAssertEqual(harness.states.last?.videoWidth, 320)
    XCTAssertEqual(harness.states.last?.positionMs, 0)
    XCTAssertTrue(harness.periods.isEmpty)
    try harness.backend.play()
    try await harness.advance(until: { !harness.video.isEmpty }, seconds: 2)
    XCTAssertTrue(harness.video.allSatisfy { $0.1 == 1 })
  }
}


extension YlDashSampleSourceNativeTests {
  @MainActor func testProgramCompletedPlayHonorsCommandCancellationDuringReload() async throws {
    let harness = try DashProgramHarness("independent-pto", transform: { $0.replacingOccurrences(of: "PT4S", with: "PT0.5S") })
    let release = DispatchSemaphore(value: 0)
    defer { release.signal(); harness.close() }
    try harness.backend.play()
    try await harness.advance(until: { harness.states.last?.status == "completed" }, seconds: 2)
    let held = expectation(description: "restart pending"), original = harness.server.handler!
    harness.server.handler = { request in
      if request.path == "/independent/init-0.m4s" { held.fulfill(); _ = release.wait(timeout: .now() + 4) }
      return original(request)
    }
    let backend = harness.backend!, token = YlOpenCancellationToken()
    let pending = Task.detached { try YlApplePlaybackCommand.play.apply(to: backend, cancellationToken: token) }
    await fulfillment(of: [held], timeout: 2)
    token.cancel(); release.signal()
    do { try await pending.value; XCTFail("restart ignored command cancellation") }
    catch { XCTAssertTrue(token.isCancelled) }
    harness.backend.emitState()
    XCTAssertEqual(harness.states.last?.status, "completed")
    XCTAssertEqual(harness.states.last?.positionMs, 500)
  }
}


extension YlDashSampleSourceNativeTests {
  @MainActor func testProgramAbsoluteFragmentOffsetsSurviveManagedSegmentBaseAndListRanges() async throws {
    for name in ["absolute-base", "absolute-list"] {
      let harness: DashProgramHarness
      do { harness = try DashProgramHarness(name) }
      catch let error as NativePlayerError { XCTFail("\(name): \(error.code): \(error.message)"); throw error }
      defer { harness.close() }
      try harness.backend.play()
      try await harness.advance(until: { harness.states.last?.status == "completed" }, seconds: 6)
      XCTAssertEqual(harness.states.last?.positionMs, 4000)
      XCTAssertTrue(harness.video.contains { $0.0 < 1_000_000 && $0.2.count == 3 && $0.2[0] > 240 && $0.2[1] < 12 })
      for target: Int64 in [500, 2500] {
        let before = harness.video.count
        try await harness.seek(target)
        try await harness.advance(until: { harness.video.count > before })
        XCTAssertGreaterThanOrEqual(harness.video[before].0, target * 1000)
      }
      XCTAssertTrue(harness.server.requests.filter { $0.path == "/absolute-range.m4s" }.allSatisfy { $0.headers["range"] != nil })
    }
  }
}


extension YlDashSampleSourceNativeTests {
  func testSparseFragmentKeepsAbsoluteOffsetsAboveFourGiBWithoutAllocatingHole() throws {
    let encoded = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: "p01-program-fixtures", withExtension: "json"))))
    let files = encoded.compactMapValues { Data(base64Encoded: $0) }
    let initialization = try XCTUnwrap(files["period0/init-0.m4s"]), packed = try XCTUnwrap(files["absolute-range.m4s"])
    func word(_ start: Int) -> Int { packed[start..<(start + 4)].reduce(0) { ($0 << 8) | Int($1) } }
    let start = initialization.count + 80 + 4096, length = word(initialization.count + 32)
    var fragment = Data(packed[start..<(start + length)])
    let field = try XCTUnwrap(fragment.range(of: Data("tfhd".utf8))).lowerBound + 12
    let original = fragment[field..<(field + 8)].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    let delta: UInt64 = 1 << 33
    var absolute = (original + delta).bigEndian
    fragment.replaceSubrange(field..<(field + 8), with: withUnsafeBytes(of: &absolute) { Data($0) })
    let scope = try YlManagedBufferLedger(maxBytes: 4 * 1024 * 1024).makeScope(maxBytes: nil)
    let url = URL(string: "https://owned.example/sparse")!
    let source = try YlDashSampleSource(initialization: .init(data: initialization, finalURL: url, credentialsStripped: false, resourceLength: nil, reservation: nil),
      fragment: .init(data: fragment, finalURL: url, credentialsStripped: false, resourceLength: nil, reservation: nil, sourceOffset: Int64(start) + Int64(delta)),
      kind: .video, cancellation: .init(), scope: scope)
    var clocks: [Int64] = []
    while let packet = try source.next() { clocks.append(try packet.pts.converted(to: 12288, rounding: .floor)) }
    XCTAssertEqual(clocks, (0..<24).map { Int64($0 * 512) })
    XCTAssertLessThan(scope.ledger.snapshot.currentBytes, 1024 * 1024)
  }
}


extension YlDashSampleSourceNativeTests {
  @MainActor func testProgramSameCodecResolutionChangeAndCapsRemainAuthoritative() async throws {
    for width in [640, 320] {
      let harness = try DashProgramHarness("resolution"); defer { harness.close() }
      harness.backend.emitState()
      let fixed = try XCTUnwrap(harness.states.last?.videoTracks.first?.id), backend = harness.backend!
      try await Task.detached {
        try backend.updateVideoConstraints(.init(maxWidth: width, maxHeight: nil, maxBitrate: nil), cancellationToken: nil)
        try backend.selectVideoTrack(fixed, cancellationToken: nil)
      }.value
      try harness.backend.play()
      if width == 640 {
        try await harness.advance(until: { harness.states.last?.status == "completed" })
        XCTAssertEqual(harness.states.last?.videoWidth, 640)
        XCTAssertNil(harness.backend.videoSelection.fixedTrackId)
        XCTAssertEqual(harness.backend.videoSelection.reason, "trackUnavailable")
        XCTAssertTrue(harness.video.contains { $0.0 >= 1_500_000 && $0.2.count == 3 && $0.2[0] > 240 && $0.2[1] > 240 && $0.2[2] < 12 })
      } else {
        for _ in 0..<400 {
          harness.display?.fire()
          if !harness.errors.isEmpty { break }
          try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(harness.errors.last?.code, YlAppleVideoConstraints.unsupportedOutput.code)
        XCTAssertFalse(harness.states.contains { ($0.videoWidth ?? 0) > width })
        XCTAssertFalse(harness.video.contains { $0.0 >= 1_500_000 })
      }
    }
  }
}


extension YlDashSampleSourceNativeTests {
  @MainActor func testProgramAudioLeadingAndInternalGapsDoNotCompressVideoTime() async throws {
    for leading in [true, false] {
      let harness = try DashProgramHarness("independent-pto", transform: { xml in
        if leading { return xml.replacingOccurrences(of: "presentationTimeOffset=\"960000\"", with: "presentationTimeOffset=\"936000\"") }
        var xml = xml
        let adaptation = xml.range(of: "<AdaptationSet contentType=\"audio\"")!.lowerBound
        let start = xml.range(of: "<SegmentTemplate", range: adaptation..<xml.endIndex)!.lowerBound
        let end = xml.range(of: "</SegmentTemplate>", range: start..<xml.endIndex)!.upperBound
        let replacement = """
        <SegmentList timescale="48000" presentationTimeOffset="960000"><Initialization sourceURL="init-1.m4s"/><SegmentTimeline><S t="960000" d="47104"/><S t="1055232" d="48128"/><S t="1103360" d="48128"/><S t="1151488" d="512"/></SegmentTimeline><SegmentURL media="chunk-1-00001.m4s"/><SegmentURL media="chunk-1-00003.m4s"/><SegmentURL media="chunk-1-00004.m4s"/><SegmentURL media="chunk-1-00005.m4s"/></SegmentList>
        """
        xml.replaceSubrange(start..<end, with: replacement); return xml
      })
      defer { harness.close() }
      let started = ProcessInfo.processInfo.systemUptime
      try harness.backend.play()
      try await harness.advance(until: { harness.states.last?.status == "completed" }, seconds: 7)
      XCTAssertGreaterThanOrEqual(ProcessInfo.processInfo.systemUptime - started, 3.85)
      XCTAssertTrue(harness.video.contains { $0.0 >= 250_000 && $0.0 <= 350_000 }, "leading audio cannot skip early video")
      XCTAssertTrue(harness.video.contains { $0.0 >= 1_450_000 && $0.0 <= 1_550_000 }, "internal gap keeps programme time; leading=\(leading) published=\(harness.video.filter { $0.0 >= 1_000_000 && $0.0 < 2_000_000 }.map { $0.0 })")
      XCTAssertEqual(harness.states.last?.positionMs, 4000)
    }
  }
}

extension YlDashSampleSourceNativeTests {
  func testAudioTimelineSchedulesExactBoundedSilenceAndOriginalPCM() throws {
    let encoded = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: "p01-program-fixtures", withExtension: "json"))))
    let files = encoded.compactMapValues { Data(base64Encoded: $0) }
    for leading in [true, false] {
      let scope = try YlManagedBufferLedger(maxBytes: 4 * 1024 * 1024).makeScope(maxBytes: nil)
      let url = URL(string: "https://owned.example/audio-gap")!
      let window = try YlDashProgramTimeline.Window(start: .init(0), end: .init(4))
      let timeline = YlDashAudioTimeline(window: window, scope: scope)
      var configured = false, frames = 0, silenceFrames = 0, silencePeak: Float = 0
      var crossings = 0, toneFrames = 0, previous: Float = 0
      let silenceWindow = leading ? 0..<20000 : 52800..<86400
      let toneWindow = leading ? 30000..<42000 : 12000..<36000
      for number in 1...5 where leading || number != 2 {
        let source = try YlDashSampleSource(initialization: .init(data: XCTUnwrap(files["period0/init-1.m4s"]), finalURL: url, credentialsStripped: false, resourceLength: nil, reservation: nil),
          fragment: .init(data: XCTUnwrap(files[String(format: "period0/chunk-1-%05d.m4s", number)]), finalURL: url, credentialsStripped: false, resourceLength: nil, reservation: nil),
          kind: .audio, cancellation: .init(), scope: scope)
        if !configured {
          try timeline.configure(stream: .init(codec: .aac, sampleRate: 48000, channelCount: 1, magicCookie: source.codecConfiguration, generation: 1))
          configured = true
        }
        while let packet = try source.next() {
          let pts = try packet.pts.adding(leading ? .init(1, 2) : .init(0))
          let input = try YlCompressedAudioPacket(data: packet.audioBytes(), ptsUs: pts.converted(to: 1_000_000, rounding: .floor),
            durationUs: packet.duration.converted(to: 1_000_000, rounding: .ceil), generation: 1)
          try timeline.decode(input, pts: pts)
          let framesBeforeSubmission = frames
          while let submission = try timeline.nextSubmission() {
            let output = try XCTUnwrap(timeline.convert(packet: submission))
            if framesBeforeSubmission == 0 && !timeline.hasPendingOutput {
              let reservation = try XCTUnwrap(output.reservation)
              XCTAssertGreaterThan(reservation.bytes, 0)
              XCTAssertEqual(scope.ledger.snapshot.categories[.scheduledAudio], reservation.bytes)
            }
            let pcm = try XCTUnwrap(output.payload as? AVAudioPCMBuffer), samples = try XCTUnwrap(pcm.floatChannelData?[0])
            let start = Int((Double(output.ptsUs) * 48000 / 1_000_000).rounded())
            XCTAssertEqual(start, frames, "No unrepresented gap or overlap")
            XCTAssertEqual(output.ptsUs + output.durationUs, Int64(frames + Int(pcm.frameLength)) * 1_000_000 / 48_000)
            XCTAssertLessThanOrEqual(output.durationUs, 100000)
            XCTAssertLessThan(scope.ledger.snapshot.currentBytes, 2 * 1024 * 1024)
            for index in 0..<Int(pcm.frameLength) {
              if silenceWindow.contains(start + index) { silencePeak = max(silencePeak, abs(samples[index])); silenceFrames += 1 }
              if toneWindow.contains(start + index) {
                if previous <= 0 && samples[index] > 0 { crossings += 1 }
                previous = samples[index]; toneFrames += 1
              }
            }
            frames += Int(pcm.frameLength)
          }
          if framesBeforeSubmission == 0 && frames > 0 {
            XCTAssertEqual(scope.ledger.snapshot.categories[.scheduledAudio, default: 0], 0,
              "After the caller releases the submitted PCM, the live timeline must return its byte budget")
          }
        }
      }
      XCTAssertEqual(frames, 192000)
      XCTAssertEqual(silenceFrames, silenceWindow.count); XCTAssertEqual(silencePeak, 0)
      XCTAssertEqual(toneFrames, toneWindow.count)
      XCTAssertEqual(Double(crossings) * 48000 / Double(toneFrames), 440, accuracy: 8)
      timeline.reset()
    }
  }
}


extension YlDashSampleSourceNativeTests {
  /// Three fresh resource scopes per fixture. Audio pairs come from native
  /// rendered output time, not submitted PCM or the public state projection.
  @MainActor func testProgramNativeJointBaseline() async throws {
    for name in ["manifest", "independent-pto", "clip-end", "cross-codec", "resolution"] {
      for run in 0..<3 {
        let started = ProcessInfo.processInfo.systemUptime
        let harness = try DashProgramHarness(name, collectJoint: true)
        defer { harness.close() }
        let readyMs = (ProcessInfo.processInfo.systemUptime - started) * 1000
        try harness.backend.play()
        try await harness.advance(until: { harness.states.last?.status == "completed" }, seconds: 14)
        XCTAssertGreaterThan(harness.joint.count, 12, name)
        let boundary: Int64? = name == "manifest" ? 4_000_000 :
          (name == "cross-codec" || name == "resolution") ? 1_500_000 : nil
        if let boundary {
          XCTAssertTrue(harness.joint.contains { ($0["videoPtsUs"] as! Int64) >= boundary }, name)
          XCTAssertTrue(harness.audio.contains { $0.positionUs >= boundary }, name)
        }
        for row in harness.joint {
          let pts = row["videoPtsUs"] as! Int64
          let second = boundary.map { pts >= $0 } ?? false
          let local = pts - (second ? boundary! : 0)
          let colors = second ? [[255,255,0],[0,255,255],[255,0,255],[0,0,0]] :
            [[255,0,0],[0,255,0],[0,0,255],[255,255,255]]
          let expected = colors[min(3, Int(local / 1_000_000))]
          let rgb = row["rgb"] as! [Int]
          XCTAssertEqual(rgb.count, 3)
          for (value, reference) in zip(rgb, expected) {
            XCTAssertLessThan(abs(value - reference), 24, "\(name) pts=\(pts) RGB=\(rgb)")
          }
        }
        let peak = harness.scope.ledger.snapshot.peakBytes
        let waits = harness.periods.map { ["period": Int64($0.0), "waitMs": $0.1] }
        let rows = harness.joint
        let elapsedMs = (ProcessInfo.processInfo.systemUptime - started) * 1000
        harness.close()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(harness.scope.ledger.snapshot.currentBytes, 0)
        let record: [String: Any] = ["fixture": name, "run": run,
          "readyMs": readyMs, "elapsedMs": elapsedMs, "peakBytes": peak,
          "releasedBytes": harness.scope.ledger.snapshot.currentBytes,
          "periodWaits": waits, "rows": rows]
        let json = try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys])
        print("YL_P01_JOINT " + String(decoding: json, as: UTF8.self))
      }
    }
  }
}

extension YlDashSampleSourceNativeTests {
  /// The high-bitrate alternative carries real PQ metadata in its sample
  /// configuration. Its coded color is only an identity fixture, not HDR QA.
  private func verifyPQFamilyFixture() throws {
    let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "p01-program-fixtures", withExtension: "json"))
    let files = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: url))
    let initialization = try XCTUnwrap(Data(base64Encoded: XCTUnwrap(files["family-pq/init-0.m4s"])))
    let fragment = try XCTUnwrap(Data(base64Encoded: XCTUnwrap(files["family-pq/chunk-0-00001.m4s"])))
    let scope = try YlManagedBufferLedger(maxBytes: 4 * 1024 * 1024).makeScope(maxBytes: nil)
    let source = try YlDashSampleSource(
      initialization: .init(data: initialization, finalURL: url, credentialsStripped: false, resourceLength: nil, reservation: nil),
      fragment: .init(data: fragment, finalURL: url, credentialsStripped: false, resourceLength: nil, reservation: nil),
      kind: .video, cancellation: .init(), scope: scope)
    let format = try XCTUnwrap(source.videoFormat)
    let transfer = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String
    XCTAssertEqual(transfer, kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String)
    guard transfer == kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String else {
      throw NSError(domain: "OwnedPQFixtureMissingTransfer", code: 1)
    }
  }

  private func mixedVideoFamilies(_ xml: String) -> String {
    let period = xml.range(of: "<Period id=\"period1\"")!
    let start = xml.range(of: "<Representation", range: period.lowerBound..<xml.endIndex)!
    let end = xml.range(of: "</Representation>", range: start.lowerBound..<xml.endIndex)!
    let sdr = String(xml[start.lowerBound..<end.upperBound])
    let pq = sdr.replacingOccurrences(of: "id=\"0\"", with: "id=\"pq\"")
      .replacingOccurrences(of: "bandwidth=\"650000\"", with: "bandwidth=\"900000\"")
      .replacingOccurrences(of: "initialization=\"init-0.m4s\"", with: "initialization=\"../family-pq/init-0.m4s\"")
      .replacingOccurrences(of: "media=\"chunk-0-", with: "media=\"../family-pq/chunk-0-")
    return xml.replacingCharacters(in: end.upperBound..<end.upperBound, with: pq)
  }

  @MainActor func testProgramAcceptedVideoFamilySurvivesDeactivationAndEndSeek() async throws {
    try verifyPQFamilyFixture()
    let harness = try DashProgramHarness("resolution", transform: mixedVideoFamilies)
    defer { harness.close() }
    try await harness.seek(2000)
    harness.backend.emitState()
    XCTAssertEqual(harness.states.last?.videoTracks.first(where: \.isSelected)?.bitrate, 650000)
    for retirement in 0..<2 {
      if retirement == 0 {
        harness.backend.deactivate()
        try harness.backend.activate()
        try await harness.advance(until: { harness.periods.count >= 2 })
      } else {
        try await harness.seek(3000)
        XCTAssertEqual(harness.states.last?.status, "completed")
        try await harness.seek(2000)
      }
      harness.backend.emitState()
      XCTAssertEqual(harness.states.last?.videoTracks.first(where: \.isSelected)?.bitrate, 650000,
        "Pipeline retirement must retain the accepted SDR family")
    }
    // Prove the alternative is admitted and selectable; an unavailable PQ
    // fixture must not let the automatic-selection assertions pass vacuously.
    let pq = try XCTUnwrap(harness.states.last?.videoTracks.first { $0.bitrate == 900000 }?.id)
    let backend = harness.backend!
    try await Task.detached { try backend.selectVideoTrack(pq, cancellationToken: nil) }.value
    backend.emitState()
    XCTAssertEqual(harness.states.last?.videoTracks.first(where: \.isSelected)?.bitrate, 900000)
    // A successful explicit selection becomes the new accepted family. SDR-only
    // Period zero must then fail, without replacing the accepted PQ pipeline.
    do { try await harness.seek(500); XCTFail("automatic seek crossed the accepted PQ family") }
    catch { XCTAssertEqual((error as? NativePlayerError)?.code, YlAppleVideoConstraints.unsupportedOutput.code) }
    backend.emitState()
    XCTAssertEqual(harness.states.last?.videoTracks.first(where: \.isSelected)?.bitrate, 900000)
  }

  @MainActor func testProgramFailedCandidatePreservesVideoFamilyForRestoration() async throws {
    try verifyPQFamilyFixture()
    let harness = try DashProgramHarness("resolution", transform: mixedVideoFamilies)
    defer { harness.close() }
    try await harness.seek(2000)
    let backend = harness.backend!
    do {
      try await Task.detached { try backend.selectAudioTrack("absent-content", cancellationToken: nil) }.value
      XCTFail("missing audio candidate must fail after video preparation")
    } catch { XCTAssertEqual((error as? NativePlayerError)?.code, "track.not_found") }
    backend.deactivate()
    try backend.activate()
    try await harness.advance(until: { harness.periods.count >= 2 })
    backend.emitState()
    XCTAssertEqual(harness.states.last?.videoTracks.first(where: \.isSelected)?.bitrate, 650000)
    XCTAssertEqual(harness.states.last?.audioTracks.filter(\.isSelected).count, 1)
  }
}

// Test-only timestamps from AVPlayerItemVideoOutput, bound to buffers actually
// published by the backend. Player.currentTime() is not frame presentation time.
private final class AbrPublishedFrameTimes: @unchecked Sendable {
  private let lock = NSLock()
  private var values: [ObjectIdentifier: (CVPixelBuffer, Double)] = [:]
  func record(_ buffer: CVPixelBuffer, time: CMTime) {
    lock.lock(); defer { lock.unlock() }
    if values.count >= 64 { values.removeAll(keepingCapacity: true) }
    let key = ObjectIdentifier(buffer)
    let seconds = CMTimeGetSeconds(time)
    values.removeValue(forKey: key)
    if time.isValid && seconds.isFinite && seconds >= 0 { values[key] = (buffer, seconds) }
  }
  func take(_ buffer: CVPixelBuffer) -> Double? {
    lock.lock(); defer { lock.unlock() }
    return values.removeValue(forKey: ObjectIdentifier(buffer))?.1
  }
}

private final class AbrTimestampVideoOutput: AVPlayerItemVideoOutput, @unchecked Sendable {
  private let times: AbrPublishedFrameTimes
  init(attributes: [String: Any], times: AbrPublishedFrameTimes) {
    self.times = times
    super.init(pixelBufferAttributes: attributes)
  }
  override func copyPixelBuffer(forItemTime itemTime: CMTime,
    itemTimeForDisplay outItemTimeForDisplay: UnsafeMutablePointer<CMTime>?) -> CVPixelBuffer? {
    var displayTime = CMTime.invalid
    let buffer = super.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: &displayTime)
    outItemTimeForDisplay?.pointee = displayTime
    if let buffer { times.record(buffer, time: displayTime) }
    return buffer
  }
}

private final class DashHeldBodyServer {
  private let listener: NWListener
  private let lock = NSLock()
  private var connections: [ObjectIdentifier:NWConnection] = [:]
  private var heldConnections = Set<ObjectIdentifier>()
  private var stopped = false, closed = 0, held = 0
  private let manifest: Data, body: Data, redirect: URL, normalBodies: [String:Data]
  var heldCount: Int { lock.lock(); defer { lock.unlock() }; return held }
  var peerClosed: Int { lock.lock(); defer { lock.unlock() }; return closed }
  func url(_ path:String) -> URL { URL(string:"http://127.0.0.1:\(listener.port!.rawValue)\(path)")! }
  init(manifest:Data,body:Data,redirect:URL,normalBodies:[String:Data] = [:]) throws {
    self.manifest = manifest; self.body = body; self.redirect = redirect; self.normalBodies = normalBodies
    listener = try NWListener(using:.tcp,on:.any)
    let ready = DispatchSemaphore(value:0)
    listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
    listener.newConnectionHandler = { [weak self] connection in
      guard let self else { connection.cancel(); return }
      self.lock.lock()
      guard !self.stopped else { self.lock.unlock(); connection.cancel(); return }
      self.connections[ObjectIdentifier(connection)] = connection
      connection.start(queue:DispatchQueue.global())
      self.lock.unlock()
      self.receiveHeader(connection,buffer:Data())
    }
    listener.start(queue:DispatchQueue(label:"yl.test.held-body"))
    guard ready.wait(timeout:.now()+3) == .success else { listener.cancel(); throw NSError(domain:"HeldBody",code:1) }
  }
  private func finish(_ connection:NWConnection,peer:Bool = false) {
    lock.lock(); let id = ObjectIdentifier(connection)
    connections.removeValue(forKey:id)
    if heldConnections.remove(id) != nil && peer { closed += 1 }
    lock.unlock(); connection.cancel()
  }
  private func receiveHeader(_ connection:NWConnection,buffer:Data) {
    connection.receive(minimumIncompleteLength:1,maximumLength:4096) { [weak self] bytes,_,complete,error in
      guard let self else { connection.cancel(); return }
      var data = buffer; if let bytes { data.append(bytes) }
      guard data.count<=16384 else { self.finish(connection); return }
      if let end = data.range(of:Data([13,10,13,10])) {
        self.respond(connection,header:String(decoding:data[..<end.upperBound],as:UTF8.self))
      } else if complete || error != nil { self.finish(connection) }
      else { self.receiveHeader(connection,buffer:data) }
    }
  }
  private func observeEOF(_ connection:NWConnection) {
    connection.receive(minimumIncompleteLength:1,maximumLength:1024) { [weak self] _,_,complete,error in
      guard let self else { connection.cancel(); return }
      if complete || error != nil { self.finish(connection,peer:true) }
      else { self.observeEOF(connection) }
    }
  }
  private func respond(_ connection:NWConnection,header:String) {
    let lines = header.components(separatedBy:"\r\n")
    let path = lines[0].split(separator:" ").dropFirst().first.map(String.init) ?? ""
    var headers: [String:String] = [:]
    for line in lines.dropFirst() {
      if let colon = line.firstIndex(of:":") { headers[String(line[..<colon]).lowercased()] = line[line.index(after:colon)...].trimmingCharacters(in:.whitespaces) }
    }
    if path == "/revoke" {
      connection.send(content:Data("HTTP/1.1 302 Found\r\nContent-Length: 0\r\nLocation: \(redirect.absoluteString)\r\nConnection: close\r\n\r\n".utf8),completion:.contentProcessed { [weak self] _ in self?.finish(connection) })
      return
    }
    let payload = path == "/movie.mpd" ? manifest : (normalBodies[path] ?? body)
    let hold = path != "/movie.mpd" && (normalBodies.isEmpty || headers["x-fixture-hold"] == "1")
    lock.lock()
    guard !stopped, connections[ObjectIdentifier(connection)] != nil else { lock.unlock(); connection.cancel(); return }
    if hold { held += 1; heldConnections.insert(ObjectIdentifier(connection)) }
    lock.unlock()
    let contentType = path == "/movie.mpd" ? "application/dash+xml" : "video/mp4"
    let response = "HTTP/1.1 200 OK\r\nContent-Type: \(contentType)\r\nContent-Length: \(payload.count)\r\nConnection: close\r\n\r\n"
    if hold {
      connection.send(content:Data(response.utf8)+payload.prefix(64),completion:.contentProcessed { _ in })
      observeEOF(connection)
    } else {
      connection.send(content:Data(response.utf8)+payload,completion:.contentProcessed { [weak self] _ in self?.finish(connection) })
    }
  }
  func close() {
    lock.lock(); stopped = true; let pending = Array(connections.values); connections.removeAll(); lock.unlock()
    listener.cancel(); pending.forEach { $0.cancel() }
  }
  deinit { close() }
}

private enum AbrClientNetworkLog {
  static func write(since start: Date, to url: URL) throws {
    let store = try OSLogStore(scope: .currentProcessIdentifier)
    let entries = try store.getEntries(at: store.position(date: start),
      matching: NSPredicate(format: "subsystem IN %@", ["com.apple.CFNetwork", "com.apple.network"]))
    var data = Data()
    var count = 0
    for case let entry as OSLogEntryLog in entries {
      let row: [String: Any] = ["timestamp": entry.date.timeIntervalSince1970,
        "pid": entry.processIdentifier, "subsystem": entry.subsystem, "message": entry.composedMessage]
      let encoded = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]) + Data([10])
      guard count < 100000, data.count + encoded.count <= 16 * 1024 * 1024 else {
        throw CocoaError(.fileWriteOutOfSpace)
      }
      data.append(encoded); count += 1
    }
    try data.write(to: url, options: .atomic)
  }
}

private final class AbrProxyBoundaryFile: @unchecked Sendable {
  private let lock = NSLock()
  private var file: FileHandle?
  private var bytes = 0
  private var rows = 0
  private var writeFailed = false
  var failed: Bool { lock.withLock { writeFailed } }
  init(_ url: URL) throws {
    _ = FileManager.default.createFile(atPath: url.path, contents: nil)
    file = try FileHandle(forWritingTo: url)
  }
  func append(_ row: [String: Any]) {
    lock.withLock {
      guard let file else { writeFailed = true; return }
      do {
        let data = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]) + Data([10])
        guard rows < 10000, bytes + data.count <= 16 * 1024 * 1024 else {
          writeFailed = true; return
        }
        try file.write(contentsOf: data); rows += 1; bytes += data.count
      } catch { writeFailed = true }
    }
  }
  func close() {
    lock.withLock {
      do { try file?.close() } catch { writeFailed = true }
      file = nil
    }
  }
}


extension YlDashSampleSourceNativeTests {
  @MainActor func testPeriodUsesOutputClockAndRevokesItOnGraphInvalidation() async throws {
    let encoded = try JSONDecoder().decode([String: String].self, from: Data(contentsOf:
      XCTUnwrap(Bundle(for: Self.self).url(forResource: "p01-program-fixtures", withExtension: "json"))))
    let files = encoded.compactMapValues { Data(base64Encoded: $0) }
    let server = try DashHTTPServer(); defer { server.close() }
    server.handler = { request in
      guard let data = files[String(request.path.dropFirst())] else { return (404, [:], Data()) }
      return (200, [:], data)
    }
    let url = server.url("/audio-removed.mpd"), token = YlOpenCancellationToken()
    let scope = try YlManagedBufferLedger(maxBytes: 64 * 1024 * 1024).makeScope(maxBytes: nil)
    let resources = YlDashProgramResources(source: url, headers: [:], credentials: [:],
      configuration: .init(map: [:]), scope: scope)
    let program = try YlDashProgramLoader.load(url: url, resources: resources, cancellation: token)
    let prepared = try YlPreparedDashProgram(program: program, resources: resources, scope: scope, cancellation: token)
    defer { prepared.discard() }
    let output = DashRenderAheadAudioOutput()
    var errors: [String] = []
    let pipeline = try YlDashPeriodPlayback(prepared: XCTUnwrap(prepared.takeInitial()), generation: 1,
      scope: scope, policy: .hardwareRequired, videoFactory: DashPassiveVTFactory(), audioOutput: output,
      onError: { errors.append($0.code) })
    defer { pipeline.dispose() }
    try pipeline.pump(cancellation: token)
    try pipeline.play()
    for _ in 0..<50 where pipeline.clock.position(atHostTimeUs: YlDashPeriodPlayback.now) == 0 {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertTrue(output.aligned)
    XCTAssertGreaterThan(pipeline.clock.position(atHostTimeUs: YlDashPeriodPlayback.now), 0,
      "A future input-node timestamp must not freeze a valid output clock")
    XCTAssertEqual(output.reads.input, 0)
    XCTAssertGreaterThan(output.reads.output, 0)
    pipeline.pause()
    XCTAssertFalse(pipeline.clock.presentationSnapshot(atHostTimeUs: YlDashPeriodPlayback.now).playing)
    pipeline.setRate(2); try pipeline.play()
    for _ in 0..<50 where !pipeline.clock.presentationSnapshot(atHostTimeUs: YlDashPeriodPlayback.now).playing {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    let resumed = pipeline.clock.presentationSnapshot(atHostTimeUs: YlDashPeriodPlayback.now)
    XCTAssertTrue(resumed.playing); XCTAssertEqual(resumed.rate, 2)
    XCTAssertNotNil(output.clockInvalidation)
    output.clockInvalidation?()
    let invalidated = pipeline.clock.presentationSnapshot(atHostTimeUs: YlDashPeriodPlayback.now)
    XCTAssertFalse(invalidated.playing); XCTAssertTrue(invalidated.waitingForClock)
    for _ in 0..<50 where errors.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
    XCTAssertEqual(errors, ["render.audio_engine_failed"])
  }
}

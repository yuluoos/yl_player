import yl_player_media_core
import AVFoundation
import Foundation
import UniformTypeIdentifiers
#if os(iOS)
import MobileCoreServices
#endif

protocol YlHlsLoadingRequest: AnyObject {
  var url: URL { get }
  var requestedOffset: Int64 { get }
  var currentOffset: Int64 { get }
  var requestedLength: Int { get }
  var requestsAllDataToEnd: Bool { get }

  func setContentInformation(
    contentType: String?,
    contentLength: Int64,
    byteRangeAccessSupported: Bool
  )
  func redirect(to request: URLRequest)
  func respond(with data: Data)
  func finishLoading()
  func finishLoading(with error: NativePlayerError)
}

private final class YlAVAssetLoadingRequestAdapter: YlHlsLoadingRequest {
  let loadingRequest: AVAssetResourceLoadingRequest
  let url: URL

  init?(_ loadingRequest: AVAssetResourceLoadingRequest) {
    guard let url = loadingRequest.request.url else { return nil }
    self.loadingRequest = loadingRequest
    self.url = url
  }

  var requestedOffset: Int64 {
    loadingRequest.dataRequest?.requestedOffset ?? 0
  }

  var currentOffset: Int64 {
    loadingRequest.dataRequest?.currentOffset ?? requestedOffset
  }

  var requestedLength: Int {
    loadingRequest.dataRequest?.requestedLength ?? 0
  }

  var requestsAllDataToEnd: Bool {
    loadingRequest.dataRequest?.requestsAllDataToEndOfResource ?? true
  }

  func setContentInformation(
    contentType: String?,
    contentLength: Int64,
    byteRangeAccessSupported: Bool
  ) {
    loadingRequest.contentInformationRequest?.contentType = contentType
    loadingRequest.contentInformationRequest?.contentLength = contentLength
    loadingRequest.contentInformationRequest?.isByteRangeAccessSupported =
      byteRangeAccessSupported
  }

  func respond(with data: Data) {
    loadingRequest.dataRequest?.respond(with: data)
  }

  func redirect(to request: URLRequest) {
    loadingRequest.redirect = request
    loadingRequest.response = HTTPURLResponse(
      url: request.url ?? url,
      statusCode: 302,
      httpVersion: "HTTP/1.1",
      headerFields: ["Location": request.url?.absoluteString ?? ""]
    )
  }

  func finishLoading() {
    loadingRequest.finishLoading()
  }

  func finishLoading(with error: NativePlayerError) {
    loadingRequest.finishLoading(with: error)
  }
}

final class YlHlsResourceLoader: NSObject, AVAssetResourceLoaderDelegate {
  static let manifestByteLimit = 2 * 1024 * 1024

  private struct CachedResponse {
    var opaqueRetention: YlManagedBufferLedger.OpaqueHlsRetention? = nil
    let data: Data
    let contentType: String?
    let contentLength: Int64
    let byteRangeAccessSupported: Bool
  }

  private final class TaskRecord {
    var opaqueRetention: YlManagedBufferLedger.OpaqueHlsRetention?
    let request: YlHlsLoadingRequest
    let sharedManifestKey: String?
    // Membership is protected by stateLock until the task is removed from records.
    var recipients: [YlHlsLoadingRequest]
    let cacheKey: String
    var diagnosticKey: String {
      guard !isManifest, indexRequest == nil else { return cacheKey }
      return YlHlsResourceLoader.keyIdentity(cacheKey, credentialsStripped: credentialsStripped)
    }
    let rangeHeader: String?
    let requestedStart: Int64
    let requestedLength: Int?
    var destinationURL: URL
    var isManifest: Bool
    var response: HTTPURLResponse?
    var indexRequest: PreflightRequest? {
      guard let preflight = request as? PreflightRequest, preflight.index != nil else { return nil }
      return preflight
    }
    var manifestData = Data()
    var playlistRetries = 0
    #if os(iOS)
    var resumePlaylistDeadline: TimeInterval = 0
    #endif
    var requestContext: YlManagedRequestContext?
    var redirectCount: Int { requestContext?.redirectsFollowed ?? 0 }
    var credentialsStripped: Bool { requestContext?.credentialsAllowed != true }
    var bytesToSkip: Int64 = 0
    var bytesDelivered = 0
    var task: URLSessionDataTask?

    init(
      request: YlHlsLoadingRequest,
      destinationURL: URL,
      rangeHeader: String?,
      isManifest: Bool,
      sharedManifestKey: String?
    ) {
      self.request = request
      self.sharedManifestKey = sharedManifestKey
      recipients = [request]
      self.destinationURL = destinationURL
      cacheKey = destinationURL.absoluteString
      self.rangeHeader = rangeHeader
      requestedStart = max(0, request.currentOffset == 0
        ? request.requestedOffset : request.currentOffset)
      requestedLength = request.requestsAllDataToEnd || request.requestedLength <= 0
        ? nil : request.requestedLength
      self.isManifest = isManifest
    }
  }

  private final class PreflightRequest: YlHlsLoadingRequest {
    let url: URL
    let index: YlDashIndexRequest?
    var requestedOffset: Int64 { index?.start ?? 0 }
    let currentOffset: Int64 = 0
    var requestedLength: Int { index?.length ?? 0 }
    var requestsAllDataToEnd: Bool { index == nil }
    var effectiveURL: URL
    var credentialsStripped = false
    var resourceLength: Int64 = 0
    let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private(set) var data = Data()
    private(set) var error: NativePlayerError?
    private var finished = false

    init(url: URL, index: YlDashIndexRequest? = nil) {
      self.url = url; self.effectiveURL = url; self.index = index
    }

    func setContentInformation(
      contentType: String?,
      contentLength: Int64,
      byteRangeAccessSupported: Bool
    ) {}

    func respond(with data: Data) {
      lock.withLock { self.data.append(data) }
    }

    func redirect(to request: URLRequest) {
      finish(error: NativePlayerError(
        category: "internal",
        code: "\(YlApplePlatform.current.rawValue).hls_loader_failed",
        message: "A manifest preflight unexpectedly requested a redirect."
      ))
    }

    func finishLoading() { finish(error: nil) }
    func finishLoading(with error: NativePlayerError) { finish(error: error) }

    private func finish(error: NativePlayerError?) {
      let shouldSignal = lock.withLock { () -> Bool in
        guard !finished else { return false }
        finished = true
        self.error = error
        return true
      }
      if shouldSignal { semaphore.signal() }
    }
  }

  let resourceLoaderQueue = DispatchQueue(
    label: "dev.ylplayer.hls.resource-loader",
    qos: .userInitiated
  )

  private let opaqueRetention: YlManagedBufferLedger.OpaqueHlsRetention?
  private let isDash: Bool
  let isDirectVod: Bool
  let videoConstraints: YlAppleVideoConstraints
  let fixedTrackId: String?
  private let virtualNamespace = UUID().uuidString.lowercased()
  // Immutable after one successful preflight; removed on cancellation. Synthetic
  // identities are never credential origins or upstream fetch destinations.
  private var dashPresentation: YlDashHlsPresentation?
  private var acceptedDashSnapshot: YlDashManifestSnapshot?
  private var preflightStarted = false
  private let originURL: URL
  let credentialContext: YlHlsCredentialContext
  private let hasExplicitCredentials: Bool
  private let headerPolicy: YlHlsHeaderPolicy
  private let configuration: YlNetworkConfiguration
  private let mediaProxy: YlHlsMediaProxy
  private let upstreamDiagnostics = YlHlsUpstreamDiagnostics()
  #if DEBUG
  var diagnosticProxySnapshot: [String: Double] { mediaProxy.diagnosticSnapshot }
  #endif
  private var alternateAudioPlaylists = Set<String>()
  private var lowestVideoPeak: Double?
  #if os(iOS)
  // Keep the high size after the first variant request clears the
  // opening hint. The refill policy follows the displayed picture.
  private var refillVideo: (url: URL, size: CGSize, low: URL, lowSize: CGSize)?
  var recoveringHigh: Bool { mediaProxy.recoveringHigh }
  func setHighPrefetchPaused(_ paused: Bool) {
    mediaProxy.setHighPrefetchPaused(paused)
  }
  func freezePlaybackBuffer(position: Double, ahead: Double) {
    mediaProxy.freezePlaybackBuffer(position: position, ahead: ahead)
  }
  func notePlayback(position: Double) { mediaProxy.notePlayback(position: position) }
  func discardPlaybackBuffer() { mediaProxy.discardPlaybackBuffer() }
  func fallbackNearPause(pausedFor: TimeInterval) -> Bool {
    mediaProxy.fallbackNearPause(pausedFor: pausedFor, now: ProcessInfo.processInfo.systemUptime)
  }
  var fallbackVideoSize: CGSize? { stateLock.withLock { refillVideo?.lowSize } }
  var refillVideoSize: CGSize? { stateLock.withLock { refillVideo?.size } }
  var canPaceHighVideo: Bool {
    mediaProxy.canPaceHighVideo(at: ProcessInfo.processInfo.systemUptime)
  }
  func refillingUpgrade(at now: TimeInterval) -> Bool {
    mediaProxy.refillingUpgrade(at: now)
  }
  var needsHighHeadroom: Bool {
    mediaProxy.needsHighHeadroom(now: ProcessInfo.processInfo.systemUptime)
  }
  func noteHighReserve(seconds: TimeInterval, leaving: Bool = false) -> Bool {
    mediaProxy.noteHighReserve(seconds: seconds, leaving: leaving)
  }

  private var highFirstMaster: CachedResponse?
  private var resumePlaylistDeadline: TimeInterval = 0

  // Background time alone cannot establish that throughput recovered.
  static func lossNearPause(lastLoss: TimeInterval?, now: TimeInterval, pausedFor: TimeInterval) -> Bool {
    guard let lastLoss else { return false }
    return now - lastLoss - pausedFor < YlHlsMediaProxy.videoRecoveryWindow
  }

  func canLimitFastRefill(coasting: Bool) -> Bool {
    mediaProxy.canLimitFastRefill(at: ProcessInfo.processInfo.systemUptime, coasting: coasting)
  }

  // Apply the preference only to the next timeline, never the initial
  // load. Keep both variants in the master so AVPlayer can still adapt.
  func prepareVodResume(preferHigh: Bool, pausedFor: TimeInterval, rebuildUntil: TimeInterval = 0) -> Bool {
    guard isDirectVod else { return false }
    let hadFastHigh = mediaProxy.retireVodTimeline(pausedFor: pausedFor, rebuildUntil: rebuildUntil)
    let now = ProcessInfo.processInfo.systemUptime
    let recentLoss = Self.lossNearPause(lastLoss: mediaProxy.videoRecoveryTime(for: originURL),
      now: now, pausedFor: pausedFor)
    return stateLock.withLock {
      highFirstMaster = nil
      let window = Double(configuration.readTimeoutMs) / 1_000
      resumePlaylistDeadline = pausedFor >= window ? now + window : 0
      guard preferHigh || hadFastHigh, !recentLoss, !cancelled, refillVideo != nil, openingVideo == nil,
            let master = cachedResponses["false:\(originURL.absoluteString)"],
            let high = Self.startupMaster(master.data) else { return false }
      highFirstMaster = Self.virtualResponse(high)
      return true
    }
  }

  private var openingVideo: (url: URL, size: CGSize)?
  var hasAlternateAudio: Bool { stateLock.withLock { !alternateAudioPlaylists.isEmpty } }
  var alternateAudioRecoveryTime: TimeInterval? {
    hasAlternateAudio ? mediaProxy.playbackRecoveryTime(for: originURL) : nil
  }
  func noteAudioReserve(seconds: TimeInterval) {
    mediaProxy.noteAudioReserve(seconds: seconds)
  }
  var openingVideoSize: CGSize? { stateLock.withLock { openingVideo?.size } }
  #endif
  // Set only while staging the asset, before AVPlayer can read its master.
  var prefersFirstVariant = false
  var recoveryPeak: Double? { stateLock.withLock { lowestVideoPeak } }
  var lossForPeak: TimeInterval? {
    #if os(iOS)
    return mediaProxy.lossForPeak
    #else
    return mediaProxy.lastVodLossTime
    #endif
  }
  var lastVodLossTime: TimeInterval? { mediaProxy.lastVodLossTime }
  var upstreamFailure: NativePlayerError? { upstreamDiagnostics.latestFailure }
  let trafficScope: YlManagedBufferScope?
  private let stateLock = NSLock()
  private var records: [Int: TaskRecord] = [:]
  private var cachedResponses: [String: CachedResponse] = [:]
  private var cancelled = false
  private var session: URLSession!

  init(
    originURL: URL,
    isDash: Bool = false,
    videoConstraints: YlAppleVideoConstraints = .unconstrained,
    fixedTrackId: String? = nil,
    headers: [String: String],
    credentials: [String: String] = [:],
    configuration: YlNetworkConfiguration,
    credentialContext: YlHlsCredentialContext = YlHlsCredentialContext(),
    sessionConfiguration: URLSessionConfiguration = .ephemeral,
    opaqueRetention: YlManagedBufferLedger.OpaqueHlsRetention? = nil,
    trafficScope: YlManagedBufferScope? = nil,
    resumeVod: Bool = false,
    sessionFactory: (URLSessionConfiguration, URLSessionDelegate, OperationQueue) -> URLSession = {
      URLSession(configuration: $0, delegate: $1, delegateQueue: $2)
    }
  ) throws {
    self.trafficScope = trafficScope
    trafficScope?.recordNetworkBytes(0)
    self.isDash = isDash
    self.isDirectVod = resumeVod
    self.videoConstraints = videoConstraints
    self.fixedTrackId = fixedTrackId
    self.opaqueRetention = opaqueRetention
    self.credentialContext = credentialContext
    self.originURL = originURL
    self.hasExplicitCredentials = !credentials.isEmpty || headers.keys.contains {
      ["authorization", "cookie", "proxy-authorization"].contains($0.lowercased())
    }
    self.headerPolicy = YlHlsHeaderPolicy(originURL: originURL, headers: headers, credentials: credentials)
    self.configuration = configuration
    guard !resumeVod || (!isDash && headers.isEmpty && credentials.isEmpty) else {
      throw Self.virtualResourceError()
    }
    self.mediaProxy = try YlHlsMediaProxy(
      originURL: originURL,
      upstreamDiagnostics: upstreamDiagnostics,
      headers: headers,
      credentials: credentials,
      configuration: configuration,
      credentialContext: credentialContext, opaqueRetention: opaqueRetention, trafficScope: trafficScope,
      resumeVod: resumeVod
    )
    super.init()

    let sessionConfiguration = sessionConfiguration.copy()
      as? URLSessionConfiguration ?? sessionConfiguration
    sessionConfiguration.httpShouldSetCookies = false
    sessionConfiguration.httpCookieStorage = nil
    sessionConfiguration.urlCredentialStorage = nil
    sessionConfiguration.timeoutIntervalForRequest = TimeInterval(
      max(1, configuration.readTimeoutMs)
    ) / 1_000
    // Native options may exceed the map's limits. Convert before summing so
    // valid Int64 inputs cannot trap before Foundation receives the interval.
    sessionConfiguration.timeoutIntervalForResource = max(1,
      TimeInterval(configuration.connectTimeoutMs) + TimeInterval(configuration.readTimeoutMs)
    ) / 1_000
    let delegateQueue = OperationQueue()
    delegateQueue.name = "dev.ylplayer.hls.url-session"
    delegateQueue.maxConcurrentOperationCount = 1
    delegateQueue.qualityOfService = .userInitiated
    session = sessionFactory(sessionConfiguration, self, delegateQueue)
  }

  var dashSnapshot: YlDashManifestSnapshot? {
    stateLock.withLock { acceptedDashSnapshot }
  }

  var audioCatalog: [YlNativeTrack]? {
    stateLock.withLock { dashPresentation?.audioCatalog }
  }
  var videoCatalog: YlDashVideoCatalog? {
    stateLock.withLock { dashPresentation?.videoCatalog }
  }

  func encodedAssetURL() throws -> URL {
    let root = try stateLock.withLock { () throws -> URL in
      guard !cancelled else { throw Self.cancelledError() }
      guard isDash else { return originURL }
      guard let root = dashPresentation?.rootURL else { throw Self.virtualResourceError() }
      return root
    }
    return try YlHlsURLCodec.encode(root, kind: .manifest)
  }

  @discardableResult
  func startLoading(_ loadingRequest: YlHlsLoadingRequest) -> Bool {
    let destination: URL
    let resourceKind: YlHlsResourceKind
    do {
      destination = try YlHlsURLCodec.decode(loadingRequest.url)
      resourceKind = try YlHlsURLCodec.resourceKind(loadingRequest.url)
    } catch let error as NativePlayerError {
      loadingRequest.finishLoading(with: error)
      return true
    } catch {
      loadingRequest.finishLoading(with: Self.internalError(error))
      return true
    }

    if isDash {
      let state = stateLock.withLock {
        (cancelled, resourceKind == .manifest ? dashPresentation?.manifests[destination] : nil)
      }
      if state.0 { loadingRequest.finishLoading(with: Self.cancelledError()) }
      else if let data = state.1 { respond(Self.virtualResponse(data), to: loadingRequest) }
      else { loadingRequest.finishLoading(with: Self.virtualResourceError()) }
      return true
    }
    let cacheKey = destination.absoluteString
    let credentialsStripped = YlHlsURLCodec.credentialsStripped(loadingRequest.url) || !headerPolicy.isSourceOrigin(destination) || credentialContext.isStripped(cacheKey)
    let loaderState = stateLock.withLock { () -> (cancelled: Bool, cached: CachedResponse?) in
      #if os(iOS)
      if !credentialsStripped, destination == originURL, let highFirstMaster {
        return (cancelled, highFirstMaster)
      }
      #endif
      return (cancelled, cachedResponses["\(credentialsStripped):\(cacheKey)"])
    }
    if loaderState.cancelled {
      loadingRequest.finishLoading(with: Self.cancelledError())
      return true
    }
    if credentialsStripped { credentialContext.strip(cacheKey) }
    if let cached = loaderState.cached {
      respond(cached, to: loadingRequest)
      return true
    }

    return startUpstreamLoading(loadingRequest, destination: destination,
      resourceKind: resourceKind, credentialsStripped: credentialsStripped)
  }

  // DASH calls this only for its original MPD preflight. Public loading requests
  // in virtual mode cannot enter this network path, even before publication.
  private func startUpstreamLoading(_ loadingRequest: YlHlsLoadingRequest,
    destination: URL, resourceKind: YlHlsResourceKind, credentialsStripped: Bool) -> Bool {
    let isManifest = resourceKind == .manifest
    let rangeHeader = isManifest ? nil : Self.rangeHeader(for: loadingRequest)
    if resourceKind == .media {
      do {
        if hasExplicitCredentials {
          var proxyRequest = URLRequest(url: try mediaProxy.proxyURL(for: destination, credentialsStripped: credentialsStripped))
          if let rangeHeader { proxyRequest.setValue(rangeHeader, forHTTPHeaderField: "Range") }
          loadingRequest.redirect(to: proxyRequest)
        } else {
          // Preserve the absent-metadata v1 route. V2 credential sources always
          // use the controlled proxy so AVFoundation cannot restore credentials.
          loadingRequest.redirect(to: makeRequest(url: destination, rangeHeader: rangeHeader, credentialsStripped: credentialsStripped))
        }
      } catch {
        loadingRequest.finishLoading(with: Self.internalError(error))
        return true
      }
      loadingRequest.finishLoading()
      return true
    }
    // AVFoundation may reopen a rejected AES key while it tries other renditions.
    // Reuse this loader's refusal only for the same URI and credential lineage.
    if resourceKind == .key, !isDash,
       let denied = upstreamDiagnostics.failure(for: Self.keyIdentity(destination.absoluteString,
         credentialsStripped: credentialsStripped)), denied.code == "network.http_forbidden" {
      loadingRequest.finishLoading(with: denied)
      return true
    }
    var request = makeRequest(url: destination, rangeHeader: rangeHeader, credentialsStripped: credentialsStripped)
    if (loadingRequest as? PreflightRequest)?.index != nil {
      request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    }
    // Each manifest is fetched in full and sliced for each AVFoundation reader.
    // Only overlap within this credential lineage shares the wire request.
    let sharedManifestKey = isManifest && !isDash ? "\(credentialsStripped):\(destination.absoluteString)" : nil
    let record = TaskRecord(
      request: loadingRequest,
      destinationURL: destination,
      rangeHeader: rangeHeader,
      isManifest: isManifest,
      sharedManifestKey: sharedManifestKey
    )
    record.requestContext = headerPolicy.requestContext(for: destination, credentialsStripped: credentialsStripped)
    record.opaqueRetention = opaqueRetention
    let accepted = stateLock.withLock { () -> Bool in
      // Session invalidation follows cancellation under this lock. Never call
      // its task factory, publish a record, or resume after that ownership ends.
      guard !cancelled else { return false }
      #if os(iOS)
      if isManifest, !credentialsStripped, destination != originURL,
         resumePlaylistDeadline > 0, (alternateAudioPlaylists.contains(record.cacheKey) ||
           destination == refillVideo?.url || destination == refillVideo?.low) {
        record.resumePlaylistDeadline = resumePlaylistDeadline
      }
      // Once another rendition is being loaded, never interfere with the
      // switch, even if the last rendered frame still has the lower size.
      if isManifest, let openingVideo, destination != openingVideo.url,
         !alternateAudioPlaylists.contains(destination.absoluteString) {
        self.openingVideo = nil
      }
      #endif
      if let sharedManifestKey,
         let pending = records.values.first(where: { $0.sharedManifestKey == sharedManifestKey }) {
        pending.recipients.append(loadingRequest)
        return true
      }
      let task = session.dataTask(with: request)
      record.task = task
      records[task.taskIdentifier] = record
      task.resume()
      return true
    }
    guard accepted else {
      loadingRequest.finishLoading(with: Self.cancelledError())
      return true
    }
    return true
  }

  private func compile(_ snapshot: YlDashManifestSnapshot) throws -> YlDashHlsPresentation {
    try YlDashHlsCompiler.compile(data: snapshot.data,
      finalManifestURL: snapshot.effectiveURL, sourceURL: originURL,
      credentialsStripped: snapshot.credentialsStripped, indexes: snapshot.indexes,
      videoConstraints: videoConstraints, fixedTrackId: fixedTrackId,
      manifestURL: { [virtualNamespace] name in
        URL(string: "http://yl-dash.invalid/\(virtualNamespace)/\(name).m3u8")!
      },
      mediaURL: { [mediaProxy, credentialContext] url, stripped in
        try mediaProxy.proxyURL(for: url,
          credentialsStripped: stripped || credentialContext.isStripped(url.absoluteString))
      })
  }

  // HLS quoted strings can include commas, but never embedded quotes.
  private static func attributes(_ list: Substring) -> [Substring]? {
    var quoted = false
    let fields = list.split { character in
      if character == "\"" { quoted.toggle() }
      return !quoted && character == ","
    }
    return quoted ? nil : fields
  }

  // Match the original playlist URL, including its query, before following
  // redirects. A shared audio track is independent of the video ladder.
  static func alternateAudioURLs(_ data: Data, baseURL: URL) -> Set<String> {
    guard let text = String(data: data, encoding: .utf8) else { return [] }
    let prefix = "#EXT-X-MEDIA:"
    var urls = Set<String>()
    for line in text.split(whereSeparator: { $0.isNewline }) where line.hasPrefix(prefix) {
      guard let fields = attributes(line.dropFirst(prefix.count)), fields.contains("TYPE=AUDIO"),
            let uri = fields.first(where: { $0.hasPrefix("URI=\"") && $0.hasSuffix("\"") }),
            uri.count > 6, let url = URL(string: String(uri.dropFirst(5).dropLast()), relativeTo: baseURL)
        else { continue }
      urls.insert(url.absoluteURL.absoluteString)
    }
    return urls
  }

  // Restrict temporary quality advice to masters with multiple declared video rates.
  static func lowestVideoBandwidth(_ data: Data) -> Double? {
    guard let text = String(data: data, encoding: .utf8) else { return nil }
    let prefix = "#EXT-X-STREAM-INF:"
    var rates = Set<Int>()
    for line in text.split(whereSeparator: { $0.isNewline }) where line.hasPrefix(prefix) {
      guard let fields = attributes(line.dropFirst(prefix.count)) else { return nil }
      let values = fields.filter { $0.hasPrefix("BANDWIDTH=") }
      guard let resolution = fields.first(where: { $0.hasPrefix("RESOLUTION=") }) else { return nil }
      let size = resolution.dropFirst("RESOLUTION=".count).split(separator: "x", omittingEmptySubsequences: false)
      guard size.count == 2, size.allSatisfy({ (Int($0) ?? 0) > 0 }),
            values.count == 1, let value = values.first,
            let rate = Int(value.dropFirst("BANDWIDTH=".count)), rate > 0 else { return nil }
      rates.insert(rate)
    }
    guard rates.count > 1, let lowest = rates.min() else { return nil }
    return Double(lowest)
  }

  // Let a fast, unmetered connection start one rung higher only for small,
  // compatible VOD ladders. Keep both renditions available for normal ABR.
  static func startupMaster(_ data: Data) -> Data? {
    startupPair(data)?.ordered
  }

  private static func startupPair(_ data: Data) -> (ordered: Data, lowURI: String, highURI: String, lowSize: CGSize, highSize: CGSize)? {
    guard data.count <= 16 * 1024, let text = String(data: data, encoding: .utf8) else { return nil }
    let prefix = "#EXT-X-STREAM-INF:"
    let separator = text.contains("\r\n") ? "\r\n" : "\n"
    var lines = text.components(separatedBy: separator)
    let indices = lines.indices.filter { lines[$0].hasPrefix(prefix) }
    guard indices.count == 2, let i = indices.first, indices[1] == i + 2, i + 3 < lines.count else { return nil }
    func variant(_ index: Int) -> (rate: Int, width: Int, height: Int, format: [String: String])? {
      let uri = lines[index + 1].trimmingCharacters(in: .whitespacesAndNewlines)
      let line = lines[index].trimmingCharacters(in: .newlines)
      guard !uri.isEmpty, !uri.hasPrefix("#"), let fields = attributes(line.dropFirst(prefix.count)) else { return nil }
      var values = [String: String]()
      for field in fields {
        let parts = field.split(separator: "=", maxSplits: 1)
        guard parts.count == 2, values.updateValue(String(parts[1]), forKey: String(parts[0])) == nil else { return nil }
      }
      guard let rate = Int(values.removeValue(forKey: "BANDWIDTH") ?? ""), rate > 0, rate <= 1_000_000,
            let size = values.removeValue(forKey: "RESOLUTION")?.split(separator: "x"), size.count == 2,
            let w = Int(size[0]), let h = Int(size[1]), (1...854).contains(w), (1...480).contains(h),
            values["CODECS"]?.hasPrefix("\"avc1.") == true else { return nil }
      values.removeValue(forKey: "AVERAGE-BANDWIDTH")
      return (rate, w, h, values)
    }
    guard let low = variant(i), let high = variant(i + 2), low.format == high.format,
          low.width < high.width, low.height < high.height,
          low.rate < high.rate, high.rate <= 2 * low.rate else { return nil }
    lines.swapAt(i, i + 2)
    lines.swapAt(i + 1, i + 3)
    return (Data(lines.joined(separator: separator).utf8), lines[i + 3].trimmingCharacters(in: .whitespacesAndNewlines),
      lines[i + 1].trimmingCharacters(in: .whitespacesAndNewlines),
      CGSize(width: low.width, height: low.height), CGSize(width: high.width, height: high.height))
  }

  static func canReuseMaster(_ data: Data) -> Bool {
    guard let text = String(data: data, encoding: .utf8), text.hasPrefix("#EXTM3U") else { return false }
    var variant = false
    for line in text.split(whereSeparator: { $0.isNewline }) {
      if line.hasPrefix("#EXT-X-STREAM-INF:") { variant = true }
      else if line.hasPrefix("#EXT-X-") && !line.hasPrefix("#EXT-X-VERSION:")
        && !line.hasPrefix("#EXT-X-MEDIA:") && line != "#EXT-X-INDEPENDENT-SEGMENTS" { return false }
    }
    return variant
  }

  func preflight(cancellationToken: YlOpenCancellationToken, snapshot: YlDashManifestSnapshot? = nil,
                 directMaster: Data? = nil, allowProgramFallback: Bool = false) throws {
    try cancellationToken.throwIfCancelled()
    cancellationToken.onCancel { [weak self] in self?.cancelAll() }
    let maximumWaitSeconds = max(1,
      (TimeInterval(configuration.connectTimeoutMs) + TimeInterval(configuration.readTimeoutMs)) / 1_000 + 1)
    let deadline = DispatchTime.now() + maximumWaitSeconds
    func wait(_ request: PreflightRequest) throws {
      if request.semaphore.wait(timeout: deadline) == .timedOut {
        cancelAll()
        throw NativePlayerError(category: "network", code: "network.read_timeout",
          message: "The manifest and segment index preparation timed out.")
      }
      try cancellationToken.throwIfCancelled()
      if let error = request.error { throw error }
    }
    do {
      if isDash {
        try stateLock.withLock {
          guard !cancelled else { throw Self.cancelledError() }
          guard !preflightStarted else { throw Self.virtualResourceError() }
          preflightStarted = true
        }
        let accepted: YlDashManifestSnapshot
        if let snapshot { accepted = snapshot }
        else {
          let request = PreflightRequest(url: originURL)
          _ = startUpstreamLoading(request, destination: originURL, resourceKind: .manifest,
            credentialsStripped: credentialContext.isStripped(originURL.absoluteString))
          try wait(request)
          let requests = try YlDashDocument(source: originURL).indexRequests(request.data,
            final: request.effectiveURL, credentialsStripped: request.credentialsStripped)
          var indexes: [YlDashIndexRequest: YlDashResolvedIndex] = [:]
          var remaining = YlDashBounds.maxSegments
          for index in requests {
            try cancellationToken.throwIfCancelled()
            guard DispatchTime.now() < deadline else {
              throw NativePlayerError(category: "network", code: "network.read_timeout",
                message: "The segment index preparation timed out.")
            }
            let fetch = PreflightRequest(url: index.url, index: index)
            _ = startUpstreamLoading(fetch, destination: index.url, resourceKind: .key,
              credentialsStripped: index.credentialsStripped || credentialContext.isStripped(index.url.absoluteString))
            try wait(fetch)
            let parsed = try YlDashSidx.parse(fetch.data,
              boxEndOffset: UInt64(index.start) + UInt64(index.length), maxReferences: remaining)
            remaining -= parsed.references.count
            indexes[index] = YlDashResolvedIndex(index: parsed, effectiveURL: fetch.effectiveURL,
              credentialsStripped: fetch.credentialsStripped, resourceLength: fetch.resourceLength)
          }
          accepted = YlDashManifestSnapshot(data: request.data, effectiveURL: request.effectiveURL,
            credentialsStripped: request.credentialsStripped, indexes: indexes)
        }
        let presentation: YlDashHlsPresentation
        do { presentation = try compile(accepted) }
        catch where allowProgramFallback { throw YlDashProjectionUnavailable() }
        try cancellationToken.throwIfCancelled()
        guard DispatchTime.now() < deadline else {
          throw NativePlayerError(category: "network", code: "network.read_timeout",
            message: "The DASH presentation preparation timed out.")
        }
        try stateLock.withLock {
          guard !cancelled else { throw Self.cancelledError() }
          for resource in presentation.strippedResources { credentialContext.strip(resource) }
          dashPresentation = presentation
          acceptedDashSnapshot = accepted
        }
      } else if let master = directMaster {
        let rewritten = try YlHlsManifestRewriter.rewrite(data: master, baseURL: originURL)
        let lowest = Self.lowestVideoBandwidth(master)
        let audio = Self.alternateAudioURLs(master, baseURL: originURL)
        try stateLock.withLock {
          guard !cancelled else { throw Self.cancelledError() }
          lowestVideoPeak = lowest
          #if os(iOS)
          if let pair = Self.startupPair(master),
             let url = URL(string: pair.lowURI, relativeTo: originURL)?.absoluteURL {
            openingVideo = (url, pair.lowSize)
            if !audio.isEmpty, let high = URL(string: pair.highURI, relativeTo: originURL)?.absoluteURL, high != url {
              refillVideo = (high, pair.highSize, url, pair.lowSize)
            }
          }
          #endif
          alternateAudioPlaylists = audio
          cachedResponses["false:\(originURL.absoluteString)"] = Self.virtualResponse(rewritten)
        }
      } else {
        let request = PreflightRequest(url: try encodedAssetURL())
        _ = startLoading(request)
        try wait(request)
      }
    } catch {
      cancelAll()
      if let admission = error as? YlDashAdmissionError { throw admission.nativeError }
      if let index = error as? YlDashSidxError { throw index.nativeError }
      throw error
    }
  }

  func cancelAll() {
    let pending = stateLock.withLock { () -> [TaskRecord] in
      guard !cancelled else { return [] }
      cancelled = true
      let pending = Array(records.values)
      records.removeAll()
      cachedResponses.removeAll()
      #if os(iOS)
      highFirstMaster = nil
      #endif
      dashPresentation = nil
      acceptedDashSnapshot = nil
      return pending
    }
    for record in pending {
      record.task?.cancel()
      for recipient in record.recipients { recipient.finishLoading(with: Self.cancelledError()) }
    }
    session.invalidateAndCancel()
    mediaProxy.cancelAll()
  }

  func resourceLoader(
    _ resourceLoader: AVAssetResourceLoader,
    shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
  ) -> Bool {
    guard let adapter = YlAVAssetLoadingRequestAdapter(loadingRequest) else {
      loadingRequest.finishLoading(with: NativePlayerError(
        category: "container",
        code: "container.hls_url_invalid",
        message: "The HLS resource request URL is missing."
      ))
      return true
    }
    return startLoading(adapter)
  }

  func resourceLoader(
    _ resourceLoader: AVAssetResourceLoader,
    didCancel loadingRequest: AVAssetResourceLoadingRequest
  ) {
    func matches(_ request: YlHlsLoadingRequest) -> Bool {
      (request as? YlAVAssetLoadingRequestAdapter)?.loadingRequest === loadingRequest
    }
    let matching = stateLock.withLock { () -> TaskRecord? in
      guard let pair = records.first(where: { $0.value.recipients.contains(where: matches) }) else { return nil }
      pair.value.recipients.removeAll(where: matches)
      guard pair.value.recipients.isEmpty else { return nil }
      return records.removeValue(forKey: pair.key)
    }
    matching?.task?.cancel()
  }

  deinit {
    cancelAll()
  }

  // A same-origin fallback can fail during the first backoff interval
  // of a lost video. Count time already spent switching, preserving at
  // least half of the interval and every subsequent retry in full.
  static func playlistBackoff(delayMs: Int64, retries: Int, loss: TimeInterval?, now: TimeInterval) -> TimeInterval {
    let delay = Double(delayMs) / 1_000
    guard retries == 0, let loss, now >= loss, now - loss < delay else { return delay }
    return max(delay / 2, delay - (now - loss))
  }

  // An outage can also break the playlist request for a fallback rendition.
  // If we fail that immediately, AVPlayer can reopen the previous rendition
  // from the start of the discontinuity, including successfully read segments.
  private func retryVodPlaylist(_ task: URLSessionTask, record: TaskRecord, error: Error) -> Bool {
    guard record.sharedManifestKey != nil, record.redirectCount == 0,
          record.playlistRetries < configuration.maxRetries,
          YlManagedRequestPolicy.isTransient(error), let request = task.originalRequest,
          let delay = YlManagedRequestPolicy().retryDelay(attempt: record.playlistRetries + 1,
            configuration: configuration, retryAfter: nil) else { return false }

    let interval = Self.playlistBackoff(delayMs: delay, retries: record.playlistRetries,
      loss: mediaProxy.lastVideoLoss(for: record.destinationURL), now: ProcessInfo.processInfo.systemUptime)
    return stateLock.withLock {
      guard !cancelled, records[task.taskIdentifier] === record, lowestVideoPeak != nil else { return false }
      // Both playlists must arrive before the replacement can seek.
      // A manifest remains private until the entire rewrite succeeds.
      if record.response != nil || !record.manifestData.isEmpty || alternateAudioPlaylists.contains(record.cacheKey) {
        #if os(iOS)
        guard record.resumePlaylistDeadline == resumePlaylistDeadline,
              ProcessInfo.processInfo.systemUptime + interval < record.resumePlaylistDeadline,
              record.response == nil || record.response?.statusCode == 200 else { return false }
        if !record.manifestData.isEmpty {
          // A truncated 200 can arrive just as the app returns. Restart
          // the same full GET within the shared budget. Never splice a
          // new response onto unvalidated, unpublished playlist bytes.
          guard isDirectVod, record.isManifest, record.rangeHeader == nil,
                !record.credentialsStripped, record.bytesDelivered == 0,
                let response = record.response, response.url == record.destinationURL,
                response.expectedContentLength > Int64(record.manifestData.count),
                response.value(forHTTPHeaderField: "Content-Encoding") == nil,
                response.value(forHTTPHeaderField: "Content-Range") == nil,
                record.manifestData.starts(with: "#EXTM3U".utf8) else { return false }
          record.manifestData.removeAll()
        }
        record.response = nil
        #else
        return false
        #endif
      }
      let next = session.dataTask(with: request)
      records.removeValue(forKey: task.taskIdentifier)
      record.task = next
      record.playlistRetries += 1
      records[next.taskIdentifier] = record
      resourceLoaderQueue.asyncAfter(deadline: .now() + interval) { [weak self, weak next] in
        guard let self, let next else { return }
        self.stateLock.withLock {
          guard !self.cancelled, self.records[next.taskIdentifier]?.task === next else { return }
          next.resume()
        }
      }
      return true
    }
  }

  private func makeRequest(url: URL, rangeHeader: String?, credentialsStripped: Bool = false) -> URLRequest {
    var request = URLRequest(url: url)
    request.timeoutInterval = TimeInterval(max(1, configuration.readTimeoutMs)) / 1_000
    let ownedHeaders = Set(["range", "if-range", "host", "content-length"])
    for (name, value) in headerPolicy.headers(for: url, credentialsStripped: credentialsStripped)
      where !ownedHeaders.contains(name.lowercased()) {
      request.setValue(value, forHTTPHeaderField: name)
    }
    if let rangeHeader {
      request.setValue(rangeHeader, forHTTPHeaderField: "Range")
    }
    return request
  }

  private func respond(_ cached: CachedResponse, to request: YlHlsLoadingRequest) {
    request.setContentInformation(
      contentType: cached.contentType,
      contentLength: cached.contentLength,
      byteRangeAccessSupported: cached.byteRangeAccessSupported
    )
    request.respond(with: Self.requestedSlice(of: cached.data, for: request))
    request.finishLoading()
  }

  private func finish(
    task: URLSessionTask,
    result: Result<CachedResponse?, NativePlayerError>
  ) {
    let record = stateLock.withLock { () -> TaskRecord? in
      guard let record = records.removeValue(forKey: task.taskIdentifier) else {
        return nil
      }
      if !cancelled, !isDash,
         case let .success(cached?) = result,
         record.cacheKey == originURL.absoluteString {
        cachedResponses["\(record.credentialsStripped):\(record.cacheKey)"] = cached
      }
      return record
    }
    guard let record else { return }
    switch result {
    case let .success(cached):
      upstreamDiagnostics.succeeded(resource: record.diagnosticKey)
      for recipient in record.recipients {
        if let preflight = recipient as? PreflightRequest {
          preflight.effectiveURL = record.destinationURL
          preflight.credentialsStripped = record.credentialsStripped
        }
        if let cached {
          if record.indexRequest != nil {
            // These bytes already represent the absolute requested range.
            recipient.respond(with: cached.data)
            recipient.finishLoading()
          } else { respond(cached, to: recipient) }
        } else {
          recipient.finishLoading()
        }
      }
    case let .failure(error):
      upstreamDiagnostics.record(error, resource: record.diagnosticKey, httpStatus: record.response?.statusCode)
      task.cancel()
      for recipient in record.recipients { recipient.finishLoading(with: error) }
    }
  }

  private func record(for task: URLSessionTask) -> TaskRecord? {
    stateLock.withLock { records[task.taskIdentifier] }
  }

  private func isCurrent(_ record: TaskRecord, task: URLSessionTask) -> Bool {
    stateLock.withLock { records[task.taskIdentifier] === record }
  }

  private static func keyIdentity(_ url: String, credentialsStripped: Bool) -> String {
    "key:\(credentialsStripped):\(url)"
  }

  private static func requestedSlice(
    of data: Data,
    for request: YlHlsLoadingRequest
  ) -> Data {
    let offset = max(0, request.currentOffset == 0
      ? request.requestedOffset : request.currentOffset)
    guard offset < data.count else { return Data() }
    let start = Int(offset)
    let end: Int
    if request.requestsAllDataToEnd || request.requestedLength <= 0 {
      end = data.count
    } else {
      end = start + min(data.count - start, request.requestedLength)
    }
    return data.subdata(in: start..<end)
  }

  private static func rangeHeader(for request: YlHlsLoadingRequest) -> String? {
    let offset = max(0, request.currentOffset == 0
      ? request.requestedOffset : request.currentOffset)
    if request.requestsAllDataToEnd {
      return offset > 0 ? "bytes=\(offset)-" : nil
    }
    guard request.requestedLength > 0 else { return nil }
    let addition = Int64(request.requestedLength - 1)
    let end = offset.addingReportingOverflow(addition)
    guard !end.overflow else { return "bytes=\(offset)-" }
    return "bytes=\(offset)-\(end.partialValue)"
  }

  private static func isManifestResponse(_ response: HTTPURLResponse) -> Bool {
    guard let mime = response.mimeType?.lowercased() else { return false }
    return mime.contains("mpegurl") || mime.contains("m3u")
  }

  private static func contentType(_ response: HTTPURLResponse) -> String? {
    guard let mime = response.mimeType else { return nil }
    if #available(iOS 14.0, macOS 14.0, *) {
      return UTType(mimeType: mime)?.identifier ?? mime
    }
    return UTTypeCreatePreferredIdentifierForTag(
      kUTTagClassMIMEType,
      mime as CFString,
      nil
    )?.takeRetainedValue() as String? ?? mime
  }

  private static func responseContentLength(_ response: HTTPURLResponse) -> Int64 {
    if response.statusCode == 206,
       let range = parsedContentRange(response) {
      return range.total
    }
    return max(0, response.expectedContentLength)
  }

  private static func parsedContentRange(
    _ response: HTTPURLResponse
  ) -> (start: Int64, total: Int64)? {
    guard let value = response.value(forHTTPHeaderField: "Content-Range"),
          value.lowercased().hasPrefix("bytes "),
          let space = value.firstIndex(of: " "),
          let dash = value[value.index(after: space)...].firstIndex(of: "-"),
          let slash = value[dash...].firstIndex(of: "/"),
          let start = Int64(value[value.index(after: space)..<dash]),
          let total = Int64(value[value.index(after: slash)...]) else { return nil }
    return (start, total)
  }

  private static func supportsByteRanges(_ response: HTTPURLResponse) -> Bool {
    response.statusCode == 206
      || response.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased() == "bytes"
  }

  private static func transportError(_ error: Error) -> NativePlayerError {
    YlNetworkByteSource.transportError(error)
  }

  private static func indexRangeError() -> NativePlayerError {
    NativePlayerError(category: "network", code: "network.range_invalid",
      message: "The DASH index server did not return the exact requested byte range. Use a source with byte-range support.")
  }

  private static func virtualResourceError() -> NativePlayerError {
    NativePlayerError(category: "container", code: "container.hls_url_invalid",
      message: "The private manifest resource is unavailable.")
  }

  private static func virtualResponse(_ data: Data) -> CachedResponse {
    CachedResponse(data: data, contentType: "com.apple.m3u-playlist",
      contentLength: Int64(data.count), byteRangeAccessSupported: true)
  }

  private var manifestLimitError: NativePlayerError {
    NativePlayerError(category: "resource",
      code: isDash ? "resource.dash_manifest_too_large" : "resource.hls_manifest_too_large",
      message: "The manifest exceeds the 2 MiB limit.")
  }

  private static func cancelledError() -> NativePlayerError {
    NativePlayerError(
      category: "cancelled",
      code: "network.cancelled",
      message: "The HLS resource request was cancelled."
    )
  }

  private static func internalError(_ error: Error) -> NativePlayerError {
    NativePlayerError(
      category: "internal",
      code: "\(YlApplePlatform.current.rawValue).hls_loader_failed",
      message: "The HLS resource loader failed.",
      diagnostic: YlAppleSafeDiagnostics.diagnostic(error)
    )
  }
}

extension YlHlsResourceLoader: URLSessionDataDelegate, URLSessionTaskDelegate {
  func urlSession(
    _ session: URLSession,
    dataTask: URLSessionDataTask,
    didReceive response: URLResponse,
    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
  ) {
    guard let record = record(for: dataTask),
          let response = response as? HTTPURLResponse else {
      completionHandler(.cancel)
      if record(for: dataTask) != nil {
        finish(task: dataTask, result: .failure(NativePlayerError(
          category: "network",
          code: "network.http_status",
          message: "The HLS server returned an invalid response."
        )))
      }
      return
    }
    guard (200...299).contains(response.statusCode) else {
      completionHandler(.cancel)
      finish(task: dataTask, result: .failure(YlHTTPFailure.error(status: response.statusCode)))
      return
    }
    record.response = response
    record.destinationURL = response.url ?? record.destinationURL
    if let fetch = record.indexRequest, let index = fetch.index {
      let expectedEnd = index.start + Int64(index.length - 1)
      let value = response.value(forHTTPHeaderField: "Content-Range") ?? ""
      let parts = value.components(separatedBy: "/")
      let total = parts.count == 2 ? Int64(parts[1]) : nil
      guard response.statusCode == 206, parts.first == "bytes \(index.start)-\(expectedEnd)",
        let total, total > expectedEnd,
        response.expectedContentLength == -1 || response.expectedContentLength == index.length,
        response.value(forHTTPHeaderField: "Content-Encoding") == nil || response.value(forHTTPHeaderField: "Content-Encoding") == "identity" else {
        completionHandler(.cancel)
        finish(task: dataTask, result: .failure(Self.indexRangeError()))
        return
      }
      fetch.resourceLength = total
      completionHandler(.allow)
      return
    }
    record.isManifest = record.isManifest || Self.isManifestResponse(response)
    if response.statusCode == 206 {
      guard let range = Self.parsedContentRange(response),
            range.start == record.requestedStart else {
        completionHandler(.cancel)
        finish(task: dataTask, result: .failure(NativePlayerError(
          category: "network",
          code: "network.range_invalid",
          message: "The HLS byte-range response is invalid."
        )))
        return
      }
    } else if !record.isManifest {
      record.bytesToSkip = record.requestedStart
    }
    if record.isManifest,
       response.expectedContentLength > Self.manifestByteLimit {
      completionHandler(.cancel)
      finish(task: dataTask, result: .failure(manifestLimitError))
      return
    }
    if !record.isManifest {
      record.request.setContentInformation(
        contentType: Self.contentType(response),
        contentLength: Self.responseContentLength(response),
        byteRangeAccessSupported: Self.supportsByteRanges(response)
      )
    }
    completionHandler(.allow)
  }

  func urlSession(
    _ session: URLSession,
    dataTask: URLSessionDataTask,
    didReceive data: Data
  ) {
    guard let record = record(for: dataTask), isCurrent(record, task: dataTask)
    else { return }
    trafficScope?.recordNetworkBytes(data.count)
    if let fetch = record.indexRequest {
      guard data.count <= fetch.requestedLength - record.manifestData.count else {
        finish(task: dataTask, result: .failure(Self.indexRangeError()))
        return
      }
      record.manifestData.append(data)
    } else if record.isManifest {
      guard data.count <= Self.manifestByteLimit - record.manifestData.count else {
        finish(task: dataTask, result: .failure(manifestLimitError))
        return
      }
      record.manifestData.append(data)
    } else {
      var payload = data
      if record.bytesToSkip > 0 {
        let skipped = min(Int64(payload.count), record.bytesToSkip)
        payload.removeFirst(Int(skipped))
        record.bytesToSkip -= skipped
      }
      if let requestedLength = record.requestedLength {
        let remaining = max(0, requestedLength - record.bytesDelivered)
        if payload.count > remaining { payload = Data(payload.prefix(remaining)) }
      }
      guard !payload.isEmpty else { return }
      record.bytesDelivered += payload.count
      record.request.respond(with: payload)
    }
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    didCompleteWithError error: Error?
  ) {
    guard let record = record(for: task) else { return }
    if let error {
      if retryVodPlaylist(task, record: record, error: error) { return }
      finish(task: task, result: .failure(Self.transportError(error)))
      return
    }
    if let fetch = record.indexRequest {
      guard record.manifestData.count == fetch.requestedLength else {
        finish(task: task, result: .failure(Self.indexRangeError()))
        return
      }
      finish(task: task, result: .success(Self.virtualResponse(record.manifestData)))
      return
    }
    guard record.isManifest else {
      finish(task: task, result: .success(nil))
      return
    }
    do {
      if isDash {
        finish(task: task, result: .success(Self.virtualResponse(record.manifestData)))
        return
      }
      let audio = stateLock.withLock { alternateAudioPlaylists.contains(record.cacheKey) }
      #if os(iOS)
      let pair = stateLock.withLock { refillVideo }
      let high = !audio && pair?.url.absoluteString == record.cacheKey
      let low = !audio && pair?.low.absoluteString == record.cacheKey
      if isDirectVod, pair != nil, high || audio, !record.credentialsStripped, record.redirectCount == 0 {
        mediaProxy.indexPlaybackMedia(record.manifestData, playlist: record.destinationURL, audio: audio)
      }
      #else
      let high = false, low = false
      #endif
      // A map can have the same extension as the media and arrive in
      // parallel. Keep the audio retry rules, but only media adds reserve.
      let audioMap: ((URL) throws -> URL)?
      #if os(iOS)
      if audio && isDirectVod {
        audioMap = { [mediaProxy] in
          try mediaProxy.proxyURL(for: $0, credentialsStripped: record.credentialsStripped,
            alternateAudio: true, audioInitialization: true)
        }
      } else { audioMap = nil }
      #else
      audioMap = nil
      #endif
      let rewritten = try YlHlsManifestRewriter.rewrite(
        data: record.manifestData,
        baseURL: record.destinationURL,
        credentialsStripped: record.credentialsStripped,
        initializationURL: audioMap,
        mediaURL: { [mediaProxy] in
          try mediaProxy.proxyURL(for: $0, credentialsStripped: record.credentialsStripped,
            alternateAudio: audio, highVideo: high, lowVideo: low)
        }
      )
      let response = record.response
      finish(task: task, result: .success(CachedResponse(
        opaqueRetention: opaqueRetention,
        data: rewritten,
        contentType: response.flatMap(Self.contentType),
        contentLength: Int64(rewritten.count),
        byteRangeAccessSupported: false
      )))
    } catch let error as NativePlayerError {
      finish(task: task, result: .failure(error))
    } catch {
      finish(task: task, result: .failure(Self.internalError(error)))
    }
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    guard let record = record(for: task), let destination = request.url else {
      completionHandler(nil)
      return
    }
    record.requestContext = record.requestContext?.child(at: destination, redirect: true)
    if record.credentialsStripped { credentialContext.strip(record.cacheKey) }
    guard record.redirectCount <= configuration.maxRedirects else {
      completionHandler(nil)
      finish(task: task, result: .failure(NativePlayerError(
        category: "network",
        code: "network.redirect_limit",
        message: "The HLS redirect limit was exceeded."
      )))
      return
    }
    do {
      _ = try YlHlsURLCodec.encode(destination)
    } catch {
      completionHandler(nil)
      finish(task: task, result: .failure(NativePlayerError(
        category: "network",
        code: "network.redirect_invalid",
        message: "The HLS redirect target is invalid."
      )))
      return
    }
    record.destinationURL = destination
    var redirected = makeRequest(url: destination, rangeHeader: record.rangeHeader, credentialsStripped: record.credentialsStripped)
    if record.indexRequest != nil { redirected.setValue("identity", forHTTPHeaderField: "Accept-Encoding") }
    completionHandler(redirected)
  }
}

/// Accepted, bounded original MPD input. Value semantics preserve the unfiltered
/// bytes and effective redirect origin across projections and restoration.
struct YlDashManifestSnapshot {
  let data: Data
  let effectiveURL: URL
  let credentialsStripped: Bool
  let indexes: [YlDashIndexRequest: YlDashResolvedIndex]
  init(data: Data, effectiveURL: URL, credentialsStripped: Bool,
    indexes: [YlDashIndexRequest: YlDashResolvedIndex] = [:]) {
    self.data = data; self.effectiveURL = effectiveURL
    self.credentialsStripped = credentialsStripped; self.indexes = indexes
  }
}

struct YlDashProjectionUnavailable: Error {}

final class YlPreparedHlsAsset {
  let asset: AVURLAsset
  let loader: YlHlsResourceLoader
  private let ownershipLock = NSLock()
  private var ownsLoader = true
  var automaticCandidate: YlPreparedHlsAsset?

  func takeAutomaticCandidate() -> YlPreparedHlsAsset? {
    let candidate = automaticCandidate; automaticCandidate = nil; return candidate
  }

  init(
    originURL: URL,
    isDash: Bool = false,
    videoConstraints: YlAppleVideoConstraints = .unconstrained,
    fixedTrackId: String? = nil,
    headers: [String: String],
    credentials: [String: String] = [:],
    configuration: YlNetworkConfiguration,
    cancellationToken: YlOpenCancellationToken,
    dashSnapshot: YlDashManifestSnapshot? = nil,
    directMaster: Data? = nil, allowProgramFallback: Bool = false,
    credentialContext: YlHlsCredentialContext = YlHlsCredentialContext(),
    sessionConfiguration: URLSessionConfiguration = .ephemeral,
    opaqueRetention: YlManagedBufferLedger.OpaqueHlsRetention? = nil,
    trafficScope: YlManagedBufferScope? = nil
  ) throws {
    let loader = try YlHlsResourceLoader(
      originURL: originURL,
      isDash: isDash,
      videoConstraints: videoConstraints, fixedTrackId: fixedTrackId,
      headers: headers,
      credentials: credentials,
      configuration: configuration,
      credentialContext: credentialContext,
      sessionConfiguration: sessionConfiguration, opaqueRetention: opaqueRetention, trafficScope: trafficScope,
      resumeVod: directMaster != nil
    )
    self.loader = loader
    do {
      try loader.preflight(cancellationToken: cancellationToken, snapshot: dashSnapshot,
        directMaster: directMaster, allowProgramFallback: allowProgramFallback)
      let asset = AVURLAsset(url: try loader.encodedAssetURL())
      asset.resourceLoader.setDelegate(loader, queue: loader.resourceLoaderQueue)
      self.asset = asset
    } catch {
      loader.cancelAll()
      throw error
    }
  }

  func discard() {
    automaticCandidate?.discard(); automaticCandidate = nil
    let shouldCancel = ownershipLock.withLock { () -> Bool in
      guard ownsLoader else { return false }
      ownsLoader = false
      return true
    }
    if shouldCancel { loader.cancelAll() }
  }

  func takeLoader() throws -> YlHlsResourceLoader {
    try ownershipLock.withLock {
      guard ownsLoader else {
        throw NativePlayerError(
          category: "internal",
          code: "internal.fallback_invariant",
          message: "The prepared HLS asset was already consumed."
        )
      }
      ownsLoader = false
      return loader
    }
  }

  deinit {
    discard()
  }
}

private extension NSLock {
  func withLock<T>(_ body: () throws -> T) rethrows -> T {
    lock()
    defer { unlock() }
    return try body()
  }
}

import yl_player_media_core
import Foundation
import Network
#if DEBUG
import CryptoKit
#endif

/// Owned by one loader/session. Bounded unresolved failures are removed when the
/// same resource succeeds; cancellation never replaces an upstream cause.
final class YlHlsUpstreamDiagnostics {
  private let lock = NSLock()
  private var failures: [(String, NativePlayerError)] = []
  private var active = true
  var latestFailure: NativePlayerError? { lock.withLock { failures.last?.1 } }

  func failure(for resource: String) -> NativePlayerError? {
    lock.withLock { failures.first { $0.0 == resource }?.1 }
  }

  func record(_ error: NativePlayerError, resource: String, httpStatus: Int? = nil) {
    guard error.code != "network.cancelled" else { return }
    let recorded = lock.withLock { () -> Bool in
      guard active else { return false }
      failures.removeAll { $0.0 == resource }
      failures.append((resource, error))
      if failures.count > 16 { failures.removeFirst() }
      return true
    }
    guard recorded else { return }
    let failure = YlAppleSafeDiagnostics.failure(error, scope: .session)
    let status = httpStatus ?? YlHTTPFailure.status(from: failure.code)
    NSLog("YlPlayer upstream httpStatus=%@ code=%@ reason=%@ diagnosticId=%@",
      status.map(String.init) ?? "none", failure.code, failure.message, failure.diagnosticId)
  }

  func succeeded(resource: String) { lock.withLock { failures.removeAll { $0.0 == resource } } }
  func clear() { lock.withLock { active = false; failures.removeAll() } }
}

final class YlHlsMediaProxy: NSObject, URLSessionDataDelegate {
  enum CompletionAction: Equatable {
    case badGateway
    case finishChunked
    case close
  }

  // At most one small, unvalidated fragment per track during recovery.
  // It is private to this live GET, never retained as a completed response.
  private final class PendingFragment {
    let length: Int
    let headers: [String: String]
    let reservation: YlManagedBufferLedger.Token?
    var data: Data

    init?(response: HTTPURLResponse, audio: Bool, scope: YlManagedBufferScope?, immutableHigh: Bool = false) {
      let fragment = response.mimeType == "video/mp4" || (audio && response.mimeType == "audio/mp4") ||
        (response.mimeType == "application/octet-stream" && response.url?.pathExtension.lowercased() == "m4s")
      // One second at the upper end of the two-variant ladder (1 Mbps)
      // can exceed 64 KiB. Only immutable high video gets the larger
      // allowance, still subject to the same single reservation and ledger.
      let limit = (audio ? 16 : (immutableHigh ? 128 : 64)) * 1024
      guard fragment, response.statusCode == 200,
            response.value(forHTTPHeaderField: "Content-Encoding") == nil,
            response.value(forHTTPHeaderField: "Content-Range") == nil,
            let length = Int(response.value(forHTTPHeaderField: "Content-Length") ?? ""),
            (1...limit).contains(length) else { return nil }
      reservation = scope?.reserve(category: .networkCache, bytes: length)
      guard scope == nil || reservation != nil else { return nil }
      self.length = length
      var fields = ["Content-Length": String(length)]
      for name in ["Content-Type", "Accept-Ranges", "ETag"] {
        fields[name] = response.value(forHTTPHeaderField: name)
      }
      headers = fields
      data = Data(capacity: length)
    }
  }

  private final class TaskRecord {
    var pendingFragment: PendingFragment?
    var restartingVideo = false
    var reopeningAudio = false
    var opaqueRetention: YlManagedBufferLedger.OpaqueHlsRetention?
    // Mutate only under the proxy lock. Once detached, no new reader can
    // join and the remaining connections belong to finishProxyResponse.
    var readers: [NWConnection]
    var joinable = false
    // A second reader can only catch up while a bounded, immutable
    // prefix is still in flight. Called under the proxy lock.
    var canJoin: Bool {
      #if os(iOS)
      if responseStarted, !upstreamFinished, readers.count == 1, streamingPrefix != nil { return true }
      #endif
      return joinable
    }
    var strippedAtAdmission = false
    let method: String
    let range: String?
    var requestContext: YlManagedRequestContext?
    var redirectCount: Int { requestContext?.redirectsFollowed ?? 0 }
    var credentialsStripped: Bool { requestContext?.credentialsAllowed != true }
    var resourceKey = ""
    var alternateAudio = false
    var responseStarted = false
    var usesChunkedTransfer = false
    var pendingSends = 0
    var upstreamFinished = false
    var upstreamError: Error?
    #if os(iOS)
    var streamingPrefix: FragmentPrefix?
    var highTimeline: String?
    var highExpiry: Date?
    var playbackTicket: YlHlsPlaybackBuffer.Ticket?
    var completedFragment: PendingFragment?
    var awaitingReader = false
    var highVideo = false
    var lowVideo = false
    var continuingLowVideo = false
    var highStarted: TimeInterval?
    var pacedRefill = false
    var yieldedAudio = false
    var lastMediaByte: TimeInterval?
    var recoveringHighStarted: TimeInterval?
    var fillingHighSuffix = false
    var audioInitialization = false
    var audioRefilled = false
    var multipleAudioRefills = false
    var yieldingDuringRebuild = false
    var refilledAudioKey: String?
    var handedOff = false

    var canAwaitLowVideoReader: Bool {
      guard lowVideo, attempts == 2, readers.count == 1, canJoin else { return false }
      if responseStarted { return continuingLowVideo && streamingPrefix != nil }
      return httpStatus == nil && resume == nil && pendingFragment == nil && redirectCount == 0
    }

    // Only suspend an unpublished retry with a single downstream reader.
    // A reopened, immutable audio fragment still has its prefix reserved
    // while the suffix retries, so a second full GET can join it too.
    var canAwaitAudioReader: Bool {
      guard alternateAudio, joinable, readers.count == 1, attempts == 2,
            httpStatus == nil, !responseStarted else { return false }
      if let resume {
        return reopeningAudio && resume.ifRange == nil && pendingFragment != nil
      }
      return !reopeningAudio
    }
    #endif
    var resume: YlFragmentResume?
    // An unpublished body can be continued without exposing the truncation.
    var resumeOffset: Int64 { pendingFragment.map { Int64($0.data.count) } ?? delivered }
    var delivered: Int64 = 0
    var attempts = 0
    var reportedFailure: NativePlayerError?
    var httpStatus: Int?
    #if DEBUG
    var trace: YlHlsProxyRequestTrace?
    #endif

    init(connection: NWConnection, method: String, range: String?, opaqueRetention: YlManagedBufferLedger.OpaqueHlsRetention? = nil) {
      self.opaqueRetention = opaqueRetention
      readers = [connection]
      self.method = method
      self.range = range
    }
  }

  #if DEBUG
  private static let diagnosticObserverLock = NSLock()
  private static var diagnosticCapture: YlHlsProxyRequestCapture?
  static var diagnosticRequestCapture: YlHlsProxyRequestCapture? {
    diagnosticObserverLock.withLock { diagnosticCapture }
  }
  static var diagnosticRequestObserver: (([String: Any]) -> Void)? {
    get { diagnosticObserverLock.withLock { diagnosticCapture?.observer } }
    set { diagnosticObserverLock.withLock { diagnosticCapture = newValue.map { YlHlsProxyRequestCapture(observer: $0) } } }
  }
  static func beginDiagnosticConnectionCapture(key: Data,
    connections: @escaping ([String: Any]) -> Void, requests: @escaping ([String: Any]) -> Void) {
    diagnosticObserverLock.withLock {
      diagnosticCapture = YlHlsProxyRequestCapture(observer: requests,
        connections: YlHlsProxyConnectionCapture(key: key, observer: connections))
    }
  }
  private let diagnosticProxyID = UUID().uuidString
  // Per-proxy secret is never emitted; no URL map or cross-proxy identity.
  private let diagnosticResourceKey = SymmetricKey(size: .bits256)
  private var diagnosticSequence = 0
  // Retain the closed connection object until delivery so its ObjectIdentifier
  // cannot be reused by a fresh request while task settlement is pending.
  private var diagnosticActiveTraces: [ObjectIdentifier: (connection: NWConnection, trace: YlHlsProxyRequestTrace)] = [:]
  private var diagnosticTaskTraces: [Int: YlHlsProxyRequestTrace] = [:]

  // Numeric, per-proxy debug observations only. No resource/credential identity,
  // no retained event history and no change to transport or admission decisions.
  private var diagnosticCounters: [String: Double] = [
    "acceptedConnections": 0, "admittedRequests": 0,
    "upstreamCompletions": 0, "receivedBodyBytes": 0, "closedWithActiveTask": 0,
    "cancelledCompletions": 0, "failedCompletions": 0,
    "lastAdmissionUptime": 0, "lastCompletionUptime": 0]
  var diagnosticSnapshot: [String: Double] {
    lock.withLock {
      var result = diagnosticCounters
      result["activeRequestTraces"] = Double(diagnosticActiveTraces.count)
      result["activeConnections"] = Double(connections.count)
      result["connectionDeadlines"] = Double(connectionDeadlines.count)
      result["activeTasks"] = Double(taskRecords.count)
      result["pendingSends"] = Double(taskRecords.values.reduce(0) { $0 + $1.pendingSends })
      result["suspendedTasks"] = Double(connectionTasks.values.filter { $0.state == .suspended }.count)
      result["cancelled"] = cancelled ? 1 : 0
      return result
    }
  }
  #endif

  let upstreamDiagnostics: YlHlsUpstreamDiagnostics

  private let queue = DispatchQueue(
    label: "dev.ylplayer.hls.media-proxy",
    qos: .userInitiated
  )
  private let lock = NSLock()
  private let opaqueRetention: YlManagedBufferLedger.OpaqueHlsRetention?
  private let headerPolicy: YlHlsHeaderPolicy
  private let configuration: YlNetworkConfiguration
  private let resumeVod: Bool
  #if os(iOS)
  private typealias Track = YlFragmentResume.ImmutableTrack
  private let immutableVideo: Bool
  private let immutableAudio: Bool
  private let playbackBuffer: YlHlsPlaybackBuffer?

  func indexPlaybackMedia(_ data: Data, playlist: URL, audio: Bool) {
    guard let playbackBuffer, audio ? immutableAudio : immutableVideo,
          headerPolicy.isSourceOrigin(playlist) else { return }
    let token = lock.withLock { accessToken }
    let index = YlHlsPlaybackBuffer.index(data, playlist: playlist)
    lock.withLock {
      guard !cancelled, token == accessToken else { return }
      playbackBuffer.install(index, track: audio ? .audio : .video)
    }
  }

  func freezePlaybackBuffer(position: Double, ahead: Double) {
    guard let playbackBuffer else { return }
    lock.withLock { playbackBuffer.freeze(position: position, ahead: ahead) }
  }

  func notePlayback(position: Double) {
    guard let playbackBuffer else { return }
    lock.withLock { playbackBuffer.advance(to: position) }
  }

  func discardPlaybackBuffer() {
    guard let playbackBuffer else { return }
    lock.withLock { playbackBuffer.discard() }
  }

  // The app, never the playlist, may guarantee that a segment URL always
  // denotes the same bytes. Match exact origins, including the port.
  static func trustsImmutableOrigin(origin: URL, entries: [String]) -> Bool {
    guard let source = YlRequestOrigin(url: origin), origin.user == nil, origin.password == nil,
          source.scheme == "https" || source.host == "127.0.0.1" || source.host == "::1" else { return false }
    return entries.contains { entry in
      guard let url = URL(string: entry), url.user == nil, url.password == nil,
            url.query == nil, url.fragment == nil, url.path.isEmpty || url.path == "/" else { return false }
      return YlRequestOrigin(url: url) == source
    }
  }
  #endif
  // Audio retry timing is independent of video loss and rendition changes.
  private var audioRetry: (key: String, deadline: TimeInterval)?
  private weak var pendingAudioTransfer: TaskRecord?
  private weak var pendingVideoTransfer: TaskRecord?

  // Called under lock. A streaming prefix and a staged retry share the
  // same per-track reservation limit.
  private func claimTransfer(_ record: TaskRecord) -> Bool {
    #if os(iOS)
    guard interrupted[record.alternateAudio ? .audio : .video] == nil else { return false }
    #endif
    if record.alternateAudio {
      guard pendingAudioTransfer == nil else { return false }
      pendingAudioTransfer = record
    } else {
      guard pendingVideoTransfer == nil else { return false }
      pendingVideoTransfer = record
    }
    return true
  }

  private func releaseTransfer(_ record: TaskRecord) {
    if pendingAudioTransfer === record { pendingAudioTransfer = nil }
    if pendingVideoTransfer === record { pendingVideoTransfer = nil }
  }

  // A lost connection before the headers needs prompt retry as well, but
  // does not establish a failed rendition or warrant a bitrate ceiling.
  private var unansweredVideo: (origin: YlRequestOrigin, time: TimeInterval)?

  func videoRecoveryTime(for url: URL) -> TimeInterval? {
    guard let origin = YlRequestOrigin(url: url) else { return nil }
    return lock.withLock { videoRecoveryTimeLocked(for: origin) }
  }

  private func videoRecoveryTimeLocked(for origin: YlRequestOrigin) -> TimeInterval? {
    let partial = origin == lossOrigin ? lastVodLoss : nil
    guard let unansweredVideo, unansweredVideo.origin == origin else { return partial }
    return max(partial ?? 0, unansweredVideo.time)
  }

  #if os(iOS)
  // One incomplete fragment per track. Only a matching full reopen can
  // consume it. An explicit client offset always takes precedence.
  private struct FragmentPrefix {
    let key: String
    let fragment: PendingFragment
    let resume: YlFragmentResume
    let range: String?
    let high: Bool
  }
  // A short, private handoff to the next timeline of this loader.
  // The bytes already have a managed reservation for prefix recovery.
  // Never promote an unfinished read, a suffix, or a no-store response.
  private struct BufferedHigh {
    let key: String
    let fragment: PendingFragment
    let expiry: Date
    let timeline: String
  }
  private var bufferedHigh: [BufferedHigh] = []

  static func highExpiry(_ response: HTTPURLResponse, now: Date) -> Date? {
    guard let policy = response.value(forHTTPHeaderField: "Cache-Control"),
          policy.utf8.count <= 256,
          response.value(forHTTPHeaderField: "Vary") == nil,
          response.value(forHTTPHeaderField: "Set-Cookie") == nil,
          response.value(forHTTPHeaderField: "Pragma") == nil,
          response.value(forHTTPHeaderField: "Transfer-Encoding") == nil,
          let date = response.value(forHTTPHeaderField: "Date"), date.utf8.count == 29 else { return nil }
    // Only an explicit, unambiguous freshness lifetime permits reuse.
    var lifetime: Int?
    var visibilitySpecified = false
    for part in policy.lowercased().split(separator: ",", omittingEmptySubsequences: false) {
      let field = part.trimmingCharacters(in: .whitespaces)
      if field == "immutable" { continue }
      if field == "private" || field == "public" {
        guard !visibilitySpecified else { return nil }
        visibilitySpecified = true
        continue
      }
      guard field.hasPrefix("max-age="), lifetime == nil else { return nil }
      let digits = field.dropFirst(8)
      guard digits.utf8.allSatisfy({ (48...57).contains($0) }),
            let seconds = Int(digits), seconds > 0 else { return nil }
      lifetime = seconds
    }
    guard let lifetime, (response.value(forHTTPHeaderField: "Age") ?? "0") == "0" else { return nil }
    let format = DateFormatter()
    format.locale = Locale(identifier: "en_US_POSIX")
    format.timeZone = TimeZone(secondsFromGMT: 0)
    format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
    guard let sent = format.date(from: date), format.string(from: sent) == date, sent <= now else { return nil }
    let expiry = sent.addingTimeInterval(Double(min(lifetime, 120)))
    return expiry > now ? expiry : nil
  }

  // Called under lock. Bound the retained payload to 16 × 128 KiB
  // across both generations and release the reservation on eviction.
  private func retainHigh(_ record: TaskRecord, fragment: PendingFragment, expiry: Date) {
    let now = Date()
    guard record.highTimeline == accessToken, expiry > now, !cancelled else { return }
    bufferedHigh.removeAll { $0.expiry <= now || $0.key == record.resourceKey }
    if bufferedHigh.count == 16 { bufferedHigh.removeFirst() }
    bufferedHigh.append(BufferedHigh(key: record.resourceKey,
      fragment: fragment, expiry: expiry, timeline: accessToken))
    queue.asyncAfter(deadline: .now() + expiry.timeIntervalSince(now)) { [weak self, weak fragment] in
      guard let self, let fragment else { return }
      self.lock.withLock { self.bufferedHigh.removeAll { $0.fragment === fragment } }
    }
  }

  private var interrupted: [Track: (prefix: FragmentPrefix, deadline: TimeInterval, disposable: Bool)] = [:]

  // A reader can leave just after a headerless retry starts sending
  // bytes. Keep at most one live transfer per track across the socket
  // change. A completed response is never eligible for handoff.
  private var handoffs: [Track: (task: URLSessionDataTask, deadline: TimeInterval)] = [:]

  static func canHandOffTail(received: Int, length: Int, idle: TimeInterval) -> Bool {
    guard length > 0, received > 0, received < length, (0..<0.25).contains(idle) else { return false }
    return length - received <= min(length / 4, 16 * 1024)
  }

  // Called under lock only when the last reader has left.
  private func holdForReopen(_ task: URLSessionDataTask, record: TaskRecord, now: TimeInterval) -> Bool {
    let track: Track = record.alternateAudio ? .audio : .video
    guard handoffs[track] == nil, !record.handedOff, !record.upstreamFinished,
          record.responseStarted, let fragment = record.streamingPrefix?.fragment,
          let last = record.lastMediaByte, (0..<0.25).contains(now - last),
          !fragment.data.isEmpty, fragment.data.count < fragment.length else { return false }
    if record.attempts == 0 {
      guard record.highVideo, Self.canHandOffTail(received: fragment.data.count,
        length: fragment.length, idle: now - last) else { return false }
    } else {
      // Only an unanswered full GET retried before downstream headers.
      // Never borrow a low rendition or a continuing Range response.
      guard record.highVideo || record.alternateAudio, record.resume == nil else { return false }
    }
    // Alternate audio can reopen a retry interval later than video.
    // Never make a new request wait for this deadline.
    let window = min(record.alternateAudio ? 0.6 : 0.125, Double(configuration.readTimeoutMs) / 10_000)
    guard window > 0 else { return false }
    task.suspend()
    record.handedOff = true
    handoffs[track] = (task, now + window)
    queue.asyncAfter(deadline: .now() + window) { [weak self, weak task] in
      guard let self, let task else { return }
      self.lock.withLock {
        if self.handoffs[track]?.task === task { self.expireHandoff(track) }
      }
    }
    return true
  }

  // Fall back to the exact suffix. A different segment on this track
  // immediately releases the disposable prefix during admission.
  private func expireHandoff(_ track: Track) {
    guard let task = handoffs.removeValue(forKey: track)?.task else { return }
    if let record = taskRecords.removeValue(forKey: task.taskIdentifier) {
      savePrefix(record, now: ProcessInfo.processInfo.systemUptime, disposable: true)
    }
    task.cancel()
  }

  // Called under lock before the downstream connection is closed.
  private func savePrefix(_ record: TaskRecord, now: TimeInterval, disposable: Bool = false) {
    guard let prefix = record.streamingPrefix, !prefix.fragment.data.isEmpty,
          prefix.fragment.data.count < prefix.fragment.length else { return }
    let track: Track = record.alternateAudio ? .audio : .video
    // AVPlayer can wait almost six seconds before reopening alternate
    // audio across a rendition switch. This bounds retention, not retries.
    let lifetime: TimeInterval = record.alternateAudio ? 8 : 6
    interrupted[track] = (prefix, now + lifetime, disposable)
    record.streamingPrefix = nil
    releaseTransfer(record)
    queue.asyncAfter(deadline: .now() + lifetime) { [weak self, weak fragment = prefix.fragment] in
      guard let self, let fragment else { return }
      self.lock.withLock {
        if self.interrupted[track]?.prefix.fragment === fragment { self.interrupted[track] = nil }
      }
    }
  }

  private weak var resumePrefix: PendingFragment?
  private var interruptedVideoKey: String?

  private var slowLowRecoveryAt: TimeInterval?

  // If two suffix retries already failed on the preceding outage, give
  // the second retry of a nearby interruption one more base interval.
  // Keep this independent of the loss signals used for rendition choice.
  static func lowSuffixGrace(configuration: YlNetworkConfiguration, delay: Int64,
                             lastRecovery: TimeInterval?, now: TimeInterval) -> Int64 {
    guard let lastRecovery, (0..<audioRecoveryWindow).contains(now - lastRecovery) else { return 0 }
    return min(500, configuration.baseRetryDelayMs, max(0, configuration.maxRetryDelayMs - delay))
  }

  // Keep recording the outage for playlist and audio recovery. Adding
  // a bitrate ceiling as well can make AVPlayer reread earlier segments
  // instead of opening the interrupted immutable URL for its suffix.
  private var highLossWithReserve = false
  var recoveringHigh: Bool {
    lock.withLock {
      highLossWithReserve && Self.recoveringVideo(lastLoss: lastVodLoss,
        now: ProcessInfo.processInfo.systemUptime)
    }
  }
  // A timed-out GET on the retired item can report failure as the
  // suspended process wakes up. Keep its transport history for suffix
  // validation and pacing, without capping the replacement's bitrate.
  private var lastVideoTimedOut = false
  private var retiredTimeout: TimeInterval?
  var lossForPeak: TimeInterval? {
    lock.withLock { highLossWithReserve || lastVodLoss == retiredTimeout ? nil : lastVodLoss }
  }

  func playbackRecoveryTime(for url: URL) -> TimeInterval? {
    guard let origin = YlRequestOrigin(url: url) else { return nil }
    return lock.withLock {
      guard let retiredTimeout, retiredTimeout == lastVodLoss, origin == lossOrigin else {
        return videoRecoveryTimeLocked(for: origin)
      }
      return unansweredVideo?.origin == origin ? unansweredVideo?.time : nil
    }
  }

  static func canReopenHigh(configuration: YlNetworkConfiguration, reserve: TimeInterval,
                            age: TimeInterval) -> Bool {
    guard reserve.isFinite, (0..<0.6).contains(age), configuration.maxRetries >= 2 else { return false }
    let policy = YlManagedRequestPolicy()
    guard let first = policy.retryDelay(attempt: 1, configuration: configuration, retryAfter: nil),
          let second = policy.retryDelay(attempt: 2, configuration: configuration, retryAfter: nil) else { return false }
    // Leave two seconds for a segment and half a second for observation lag.
    return reserve - age >= 2.5 + (Double(first) + Double(second)) / 1_000
  }

  // AVPlayer can wait for the next audio response before reopening a
  // truncated high segment. Waiting for an extra audio reader in turn
  // consumes the reserve needed to finish the next video before a switch.
  // Keep both backoffs and the short reopen grace. Check at the end
  // of that grace so a video that reopened independently still allows
  // a replacement audio reader to join the unpublished retry.
  private func audioBlocksHighReopen(_ record: TaskRecord, now: TimeInterval) -> Bool {
    guard record.canAwaitAudioReader, immutableAudio, !record.strippedAtAdmission,
          record.resume == nil, highLossWithReserve,
          let saved = interrupted[.video], !saved.disposable, now < saved.deadline,
          let loss = lastVodLoss, (0..<3).contains(now - loss),
          let url = URL(string: record.resourceKey), let origin = YlRequestOrigin(url: url),
          origin == lossOrigin, headerPolicy.isSourceOrigin(url) else { return false }
    return true
  }

  private var highReserve: (time: TimeInterval, seconds: TimeInterval)?
  private var rebuildHighUntil: TimeInterval = 0
  struct RebuildAudio {
    let key: String
    let end: TimeInterval

    func precedesRefill(_ next: String, videoStart: TimeInterval) -> Bool {
      guard end >= videoStart - 0.25, key != next, let first = URL(string: key),
            let second = URL(string: next), let origin = YlRequestOrigin(url: first) else { return false }
      return origin == YlRequestOrigin(url: second)
    }
  }
  private var lastRebuildAudio: RebuildAudio?
  private var leavingForeground = false
  private var fallbackRead: TimeInterval?

  // Near the end of an immutable audio segment, tearing down the
  // downstream response forces a second GET during the fallback's
  // own backoff. Finish the same response with a checked range.
  static func continueAudioTail(length: Int, delivered: Int, fallback: TimeInterval?,
                                loss: TimeInterval?, now: TimeInterval) -> Bool {
    guard let fallback, let loss, (0..<audioRecoveryWindow).contains(now - loss),
          (0..<2).contains(now - fallback), length > 0,
          delivered > 0, delivered < length else { return false }
    return length - delivered <= min(1024, length / 8)
  }

  // A high GET can lose its reader to the fallback before any network
  // error arrives. Do not count that as loss or change the bitrate cap.
  func fallbackNearPause(pausedFor: TimeInterval, now: TimeInterval) -> Bool {
    lock.withLock {
      guard let fallbackRead, pausedFor >= Self.videoRecoveryWindow else { return false }
      return (0..<(pausedFor + 1)).contains(now - fallbackRead)
    }
  }
  private var highPrefetchPaused = false
  private var pausedPrefetch: [Track: URLSessionDataTask] = [:]

  // Once the host confirms a background pause with enough high media,
  // the departure timer must not start another GET on the frozen item.
  // Only a play or seek on this timeline can release the queued request.
  func setHighPrefetchPaused(_ paused: Bool) {
    lock.withLock {
      highPrefetchPaused = paused
      guard !paused else { return }
      playbackBuffer?.thaw()
      leavingForeground = false
      defer { pausedPrefetch.removeAll() }
      guard !cancelled else { return }
      for (track, task) in pausedPrefetch {
        guard let record = taskRecords[task.taskIdentifier], !record.readers.isEmpty else { continue }
        if track == .video { record.recoveringHighStarted = ProcessInfo.processInfo.systemUptime }
        task.resume()
      }
    }
  }

  private func holdPausedPrefetch(_ task: URLSessionDataTask, audio: Bool) -> Bool {
    let track: Track = audio ? .audio : .video
    guard highPrefetchPaused, pausedPrefetch[track] == nil else { return false }
    pausedPrefetch[track] = task
    return true
  }

  // A validated suffix can hide a dropped connection from the bitrate
  // policy. It still rules out shrinking the buffer on the next fast GET.
  private var retriedHighSuffix = false
  private var lastHighRead: (end: TimeInterval, duration: TimeInterval)?

  // The picture can still be low while AVPlayer is already loading
  // contiguous high segments. A recent fast high completion can lift
  // the low-only cap until the next low request, retry or timeout.
  func refillingUpgrade(at now: TimeInterval) -> Bool {
    lock.withLock {
      guard immutableVideo, fallbackRead == nil, let read = lastHighRead,
            read.duration < 0.5, (0..<1).contains(now - read.end) else { return false }
      return canPaceHighVideoLocked(at: now)
    }
  }

  // While coasting, allow enough time to refill if the last segment
  // slowed down. A long idle interval invalidates the observation.
  func needsHighHeadroom(now: TimeInterval) -> Bool {
    lock.withLock {
      guard let lastHighRead else { return false }
      return lastHighRead.duration >= 0.5 && (0..<2).contains(now - lastHighRead.end)
    }
  }

  // An old high read from before a fallback says nothing about the
  // selection at suspension. Exclude only the actual pause from its age.
  static func recentFastHigh(duration: TimeInterval, age: TimeInterval, pausedFor: TimeInterval) -> Bool {
    (0..<0.5).contains(duration) && pausedFor.isFinite && pausedFor >= 0 &&
      age >= 0 && age - pausedFor < 2
  }

  // Only trim speculative reads after a fast, successful high segment.
  // Once this session encounters loss, keep the normal reserve for
  // subsequent interruptions, even between recovery windows.
  func canLimitFastRefill(at now: TimeInterval, coasting: Bool = false) -> Bool {
    lock.withLock {
      guard !retriedHighSuffix, lastVodLoss == nil, unansweredVideo == nil, let read = lastHighRead,
            canPaceHighVideoLocked(at: now) else { return false }
      // An intentional gap between GETs is not evidence of slowdown.
      // Keep the current limit while its entire reserve is playable.
      guard Self.recentFastHigh(duration: read.duration, age: now - read.end, pausedFor: 0) ||
            (coasting && read.duration < 0.5 && now >= read.end) else { return false }
      return !taskRecords.values.contains {
        !$0.upstreamFinished && $0.highStarted.map { now - $0 >= 0.5 } == true
      }
    }
  }

  // A new AVPlayerItem gets new media URLs. The old item can still issue
  // full reads while its decoder is being released. Fence those reads at
  // admission, including sockets opened before the timeline was replaced.
  func retireVodTimeline(pausedFor: TimeInterval, rebuildUntil: TimeInterval = 0) -> Bool {
    let (old, fast) = lock.withLock { () -> ([NWConnection], Bool) in
      guard resumeVod, !cancelled else { return ([], false) }
      let now = ProcessInfo.processInfo.systemUptime
      let fast = lastHighRead.map {
        Self.recentFastHigh(duration: $0.duration, age: now - $0.end, pausedFor: pausedFor)
      } ?? false
      let window = Double(configuration.readTimeoutMs) / 1_000
      if lastVideoTimedOut, let loss = lastVodLoss,
         pausedFor >= window, now >= loss, now - loss <= pausedFor {
        retiredTimeout = loss
      }
      // The buffer follows the long-pause manifest window independently
      // of whether the opening batch also needs special refill pacing.
      playbackBuffer?.retire(until: pausedFor >= window ? now + window : 0, now: now)
      bufferedHigh.removeAll { $0.timeline != accessToken || $0.expiry <= Date() }
      accessToken = UUID().uuidString.lowercased()
      highReserve = nil
      rebuildHighUntil = rebuildUntil
      lastRebuildAudio = nil
      fallbackRead = nil
      leavingForeground = false
      highPrefetchPaused = false
      pausedPrefetch.removeAll()
      audioReserve = nil
      lastHighRead = nil
      return (Array(connections.values), fast)
    }
    old.forEach { close($0) }
    lock.withLock {
      // The seek can reopen earlier segments first. Keep the same
      // single reservation and deadline even if AVPlayer first picks
      // the fallback for the seek. Normal switches retain no such prefix.
      expireHandoff(.video)
      resumePrefix = interrupted[.video]?.prefix.fragment
    }
    return fast
  }

  private var lastAudioEnd: TimeInterval?

  func canPaceHighVideo(at now: TimeInterval) -> Bool {
    lock.withLock { canPaceHighVideoLocked(at: now) }
  }

  // Retain the loss timestamps for resume and playlist policy, but only
  // suspend speculative-read pacing for the recovery window. A video
  // retry can outlive that window and must still be allowed to finish.
  private func canPaceHighVideoLocked(at now: TimeInterval) -> Bool {
    guard !cancelled else { return false }
    if let lastVodLoss, now - lastVodLoss < Self.audioRecoveryWindow { return false }
    if let unansweredVideo, now - unansweredVideo.time < Self.audioRecoveryWindow { return false }
    return !taskRecords.values.contains {
      !$0.alternateAudio && $0.attempts > 0 && !$0.upstreamFinished
    }
  }

  // Sample both tracks under the same lock as admission. A headerless
  // video request may already be offline and must retain its normal refill.
  @discardableResult
  func noteHighReserve(seconds: TimeInterval, leaving: Bool = false) -> Bool {
    lock.withLock {
      let now = ProcessInfo.processInfo.systemUptime
      highReserve = (now, seconds)
      leavingForeground = leaving
      guard Self.videoYield(configuration: configuration, reserve: seconds, age: 0) > 0,
            canPaceHighVideoLocked(at: now) else { return false }
      guard let read = taskRecords.values.first(where: { record in
        guard !record.pacedRefill, let start = record.highStarted else { return false }
        // Allow one position update beyond the one-second slow-read
        // threshold before changing the player's buffer target.
        return now - start >= 1.25 && record.attempts == 0 && !record.upstreamFinished &&
          record.responseStarted && record.httpStatus == 200 && record.redirectCount == 0
      }), audioBusy(now) else { return false }
      // A second reduced target can also defer the next audio request,
      // causing both tracks to restart together. Use just one update.
      read.pacedRefill = true
      return true
    }
  }

  // Bound the extra wait independently of new samples. Leave at least
  // five seconds of playback for the next video read.
  static func videoYield(configuration: YlNetworkConfiguration, reserve: TimeInterval, age: TimeInterval) -> TimeInterval {
    guard reserve.isFinite, (0..<0.6).contains(age), reserve - age >= 6 else { return 0 }
    return Double(trackYieldMs(configuration: configuration)) / 1_000
  }

  // At admission the next audio GET may follow the video GET in the
  // same position update. Give it one queue check to arrive. Subsequent
  // checks use the shorter gap so an idle audio track can't prolong it.
  private func audioBusy(_ now: TimeInterval, admittingVideo: Bool = false) -> Bool {
    if let lastAudioEnd, now - lastAudioEnd < (admittingVideo ? 0.25 : 0.1) { return true }
    return taskRecords.values.contains {
      $0.alternateAudio && !$0.strippedAtAdmission && $0.attempts == 0 && !$0.upstreamFinished
    }
  }

  // AVPlayer can abandon a slow GET at about two seconds and stay on
  // the lower rendition. Estimate a full transfer from its first bytes
  // and leave room for the normal transport backoffs before holding it.
  static func canContinueHigh(elapsed: TimeInterval, delivered: Int64, length: Int,
                              configuration: YlNetworkConfiguration) -> Bool {
    guard (0..<2).contains(elapsed), delivered > 0, delivered < length,
          configuration.maxRetries > 0 else { return false }
    var projected = elapsed * Double(length) / Double(delivered)
    let policy = YlManagedRequestPolicy()
    for attempt in 1...min(2, configuration.maxRetries) {
      guard let delay = policy.retryDelay(attempt: attempt, configuration: configuration,
                                         retryAfter: nil) else { return false }
      projected += Double(delay) / 1_000
    }
    return projected < 2
  }

  // Two position updates into a slow transfer, let one speculative
  // audio GET give the high read a chance to finish. A silent socket
  // must never block audio, even if its response headers arrived.
  static func canYieldToHigh(elapsed: TimeInterval, lastByte: TimeInterval?, now: TimeInterval) -> Bool {
    guard let lastByte else { return false }
    return (0.5..<1.75).contains(elapsed) && (0..<0.25).contains(now - lastByte)
  }

  // The next audio GET can consume the last of a slow video's
  // two-second read window just before the usual 500 ms check. In
  // steady playback normally bridge the final 100 ms. With an extra
  // two seconds in hand and a completed audio segment on this same
  // transfer, one full observation is sufficient to detect a slow GET.
  static func earlyHighYield(elapsed: TimeInterval, received: Int, length: Int,
                             reserve: TimeInterval, age: TimeInterval, refilled: Bool = false,
                             recovering: Bool = true) -> Bool {
    // A short audio fragment at a group boundary can complete in
    // the very first position update. Its successor competes for the
    // same link before the normal recovery check.
    let deepRefill = refilled && reserve - age >= 8
    let earliest = recovering ? 0.125 : (deepRefill ? 0.25 : 0.4)
    guard (earliest..<0.5).contains(elapsed), received > 0, received < length,
          (0..<0.6).contains(age), reserve.isFinite else { return false }
    // Once audio has progressed during this read, a second speculative
    // audio request can push the video past AVPlayer's two-second window.
    if recovering && refilled {
      // A second audio GET often arrives just before the normal
      // 500 ms check. In its last 100 ms, budget the maximum yield
      // (1.25 s) plus two playable seconds.
      let minimum = elapsed >= 0.4 ? 3.25 : 4
      return reserve - age >= minimum && elapsed * Double(length) >= 2 * Double(received)
    }
    // Without a confirmed audio refill, require both a deep buffer
    // and a projection of at least twice the usual two-second window
    // before acting on less than one position update of data.
    let projection = elapsed < 0.25 ? 4.0 : 1.75
    return reserve - age >= 6 && elapsed * Double(length) >= projection * Double(received)
  }

  private func canPrioritizeHigh(_ video: TaskRecord, start: TimeInterval, now: TimeInterval) -> Bool {
    guard !video.readers.isEmpty else { return false }
    if Self.canYieldToHigh(elapsed: now - start, lastByte: video.lastMediaByte, now: now) { return true }
    let recovering = video.recoveringHighStarted != nil
    guard let sample = recovering ? audioReserve : highReserve,
          let fragment = video.streamingPrefix?.fragment, let last = video.lastMediaByte,
          (0..<0.25).contains(now - last) else { return false }
    // A late second audio GET can race the final few packets. Only
    // protect a small, live tail after audio has already made progress.
    if recovering, video.audioRefilled, (1.75..<2).contains(now - start) {
      return Self.canHandOffTail(received: fragment.data.count, length: fragment.length, idle: now - last)
    }
    return Self.earlyHighYield(elapsed: now - start, received: fragment.data.count, length: fragment.length,
                               reserve: sample.seconds, age: now - sample.time,
                               refilled: video.audioRefilled, recovering: recovering)
  }

  // If a slow video GET is still making progress, give it at most
  // one position update beyond the usual yield. Reserve five seconds
  // in steady state and two during recovery, or one after audio refilled.
  static func audioYield(configuration: YlNetworkConfiguration, reserve: TimeInterval,
                         age: TimeInterval, recovering: Bool, refilled: Bool = false,
                         slowRefill: Bool = false) -> TimeInterval {
    guard reserve.isFinite, (0..<0.6).contains(age) else { return 0 }
    let remaining = reserve - age
    let floor: TimeInterval = recovering ? (refilled ? 1 : 2) : 5
    guard remaining >= floor + (recovering ? 0.5 : 1) else { return 0 }
    let normal = Double(trackYieldMs(configuration: configuration)) / 1_000
    // With ample reserve, give the next audio segment a chance to
    // finish before another outage. A long yield after a successful
    // audio read can strand the tail of the current audio group.
    let limit = recovering && refilled && remaining >= 6
      ? min(slowRefill ? 0.75 : 0.25, normal * 1.25) : normal * 1.25
    return min(limit, Double(configuration.maxRetryDelayMs) / 1_000,
               remaining - floor)
  }

  // A nearly complete high GET can be reopened from byte zero if a
  // second track takes the end of its two-second read window. Extend
  // only the existing, interruptible yield for a measured slow body.
  static func tailYield(configuration: YlNetworkConfiguration, elapsed: TimeInterval,
                        received: Int, length: Int, reserve: TimeInterval, age: TimeInterval,
                        recoveryRefilled: Bool = false) -> TimeInterval {
    guard ((recoveryRefilled ? 0.125 : 0.25)..<2).contains(elapsed), received > 0, received < length,
          elapsed * Double(length) >= 1.75 * Double(received),
          (0..<0.6).contains(age), reserve.isFinite else { return 0 }
    let available = reserve - age
    // After a full audio segment arrived during this same recovery GET,
    // the next prefetch can give up the last quarter second even below
    // the steady-state watermark. Keep two playable seconds in hand.
    let refilled = recoveryRefilled && available < 6
    guard available >= (refilled ? 2.5 : 6), elapsed < 1.75 || recoveryRefilled else { return 0 }
    return min(2 - elapsed, 1.5 * Double(trackYieldMs(configuration: configuration)) / 1_000,
               Double(configuration.maxRetryDelayMs) / 1_000, available - (refilled ? 2 : 5))
  }

  // A second outage can leave less than the steady-state six seconds
  // by the time the suffix is flowing. The high picture must still be
  // playing on the same timeline that admitted recovery.
  private func recoveringSuffix(_ video: TaskRecord, at now: TimeInterval) -> Bool {
    video.fillingHighSuffix && video.highTimeline == accessToken && highLossWithReserve &&
      Self.recoveringVideo(lastLoss: lastVodLoss, now: now)
  }

  // During the first refill after a long pause the video clock can
  // stop before a reserve sample arrives. Two different full audio
  // segments completed around this high GET. Allow the next prefetch
  // to yield only while a slow video body is still making progress.
  static func rebuildYield(configuration: YlNetworkConfiguration, elapsed: TimeInterval,
                           received: Int, length: Int, remaining: TimeInterval) -> TimeInterval {
    guard remaining > 0, (0.5..<2).contains(elapsed), received > 0, received < length else { return 0 }
    // The current audio batch has supplied at least two segments.
    // A third can consume the rest of the two-second read window.
    // Allow one update for a borderline read, two for a slower read.
    let projected = elapsed * Double(length) / Double(received)
    guard projected >= 1.5 else { return 0 }
    let budget = Double(trackYieldMs(configuration: configuration)) / 2_000
    return min(2 - elapsed, remaining, projected >= 1.75 ? budget : min(0.25, budget))
  }

  private func audioBudget(at now: TimeInterval, video: TaskRecord) -> TimeInterval {
    if video.fillingHighSuffix {
      // Use the recovery floor before an audio refill. Never spend
      // the last two seconds of playback or wait on a silent socket.
      guard let sample = highReserve else { return 0 }
      return Self.audioYield(configuration: configuration, reserve: sample.seconds,
                             age: now - sample.time, recovering: recoveringSuffix(video, at: now))
    }
    // Recovery admission already checked the age of the last loss.
    // Keep its existing budget even if that window expires mid-read.
    let recovering = video.recoveringHighStarted != nil
    if video.highTimeline == accessToken, video.multipleAudioRefills,
       let start = video.highStarted ?? video.recoveringHighStarted, let fragment = video.streamingPrefix?.fragment,
       let last = video.lastMediaByte, (0..<0.25).contains(now - last) {
      let budget = Self.rebuildYield(configuration: configuration, elapsed: now - start,
        received: fragment.data.count, length: fragment.length, remaining: rebuildHighUntil - now)
      if budget > 0 {
        video.yieldingDuringRebuild = true
        return budget
      }
    }
    guard let sample = recovering ? audioReserve : highReserve,
          recovering || canPaceHighVideoLocked(at: now),
          let start = video.highStarted ?? video.recoveringHighStarted else { return 0 }
    let age = now - sample.time
    let elapsed = now - start
    let fragment = video.streamingPrefix?.fragment
    let sent = fragment?.data.count ?? 0
    let length = fragment?.length ?? 0
    let slow = sent > 0 && elapsed * Double(length) >= 2 * Double(sent)
    let normal = Self.audioYield(configuration: configuration, reserve: sample.seconds, age: age,
                                 recovering: recovering, refilled: video.audioRefilled, slowRefill: slow)
    guard normal > 0 else { return 0 }
    let tail = Self.tailYield(configuration: configuration, elapsed: elapsed, received: sent,
                               length: length, reserve: sample.seconds, age: age,
                               recoveryRefilled: recovering && video.audioRefilled)
    return elapsed >= 1.75 ? tail : max(normal, tail)
  }

  private func canKeepWaiting(for video: TaskRecord?, at now: TimeInterval, departing: Bool) -> Bool {
    if departing {
      guard leavingForeground, let sample = highReserve else { return false }
      return sample.seconds - (now - sample.time) > 5
    }
    let recovering = video?.recoveringHighStarted != nil && video?.fillingHighSuffix != true
    if let video, video.yieldingDuringRebuild {
      guard video.highTimeline == accessToken, now < rebuildHighUntil,
            !video.upstreamFinished, !video.readers.isEmpty, let last = video.lastMediaByte else { return false }
      return (0..<0.25).contains(now - last)
    }
    let suffix = video.map { recoveringSuffix($0, at: now) } ?? false
    let floor: TimeInterval = recovering && video?.audioRefilled == true ? 1 : (recovering || suffix ? 2 : 5)
    guard let sample = recovering ? audioReserve : highReserve,
          (0..<0.6).contains(now - sample.time),
          sample.seconds.isFinite, sample.seconds - (now - sample.time) > floor,
          recovering || video?.fillingHighSuffix == true || canPaceHighVideoLocked(at: now) else { return false }
    guard let video else { return audioBusy(now) }
    guard !video.upstreamFinished, !video.readers.isEmpty,
          video.attempts == 0 || recovering || video.fillingHighSuffix,
          let lastByte = video.lastMediaByte else { return false }
    return (0..<0.25).contains(now - lastByte)
  }

  private func yieldToPeer(_ task: URLSessionDataTask, until deadline: TimeInterval,
                           video: TaskRecord? = nil, departure: String? = nil) {
    let remaining = deadline - ProcessInfo.processInfo.systemUptime
    queue.asyncAfter(deadline: .now() + min(0.05, max(0, remaining))) { [weak self, weak task] in
      guard let self, let task else { return }
      self.lock.withLock {
        guard !self.cancelled, let record = self.taskRecords[task.taskIdentifier] else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let departure {
          guard departure == self.accessToken,
                !self.holdPausedPrefetch(task, audio: record.alternateAudio) else { return }
        }
        if now < deadline, record.readers.count == 1,
           self.canKeepWaiting(for: video, at: now, departing: departure != nil) {
          self.yieldToPeer(task, until: deadline, video: video, departure: departure)
        } else {
          // This GET yielded before its admission timestamp was set.
          // Measure its actual transfer so it can still protect its tail
          // from the following audio burst. Never count queue time.
          if departure != nil, record.highVideo {
            record.recoveringHighStarted = now
          } else if record.highVideo, self.immutableVideo, self.canPaceHighVideoLocked(at: now) {
            record.highStarted = now
          }
          task.resume()
        }
      }
    }
  }

  private var audioReserve: (time: TimeInterval, seconds: TimeInterval)?

  func noteAudioReserve(seconds: TimeInterval) {
    lock.withLock { audioReserve = (ProcessInfo.processInfo.systemUptime, seconds) }
  }

  // Only a fresh playback observation may justify extending a pending
  // audio retry. Keep at least two seconds of playback after the extra wait.
  static func audioJoinMs(configuration: YlNetworkConfiguration, scheduledMs: Int64,
                          reserve: TimeInterval, age: TimeInterval) -> Int64 {
    guard (0..<0.6).contains(age), reserve.isFinite, reserve - age >= 3 else { return 0 }
    // AVPlayer can reopen after several seconds when it already has a
    // deep reserve. Never extend the deadline as new media arrives.
    let availableMs = Int64(min(5, reserve - age - 2) * 1_000)
    return min(availableMs, configuration.readTimeoutMs / 3,
               min(500, configuration.baseRetryDelayMs) * 10,
               max(0, configuration.maxRetryDelayMs - scheduledMs))
  }

  // A retry can discover a retired player connection only after
  // forwarding bytes. Leave room for the replacement reader to join
  // the live prefix before issuing a second Range for the same suffix.
  static func lowVideoJoinMs(configuration: YlNetworkConfiguration, scheduledMs: Int64,
                             reserve: TimeInterval, age: TimeInterval) -> Int64 {
    guard reserve - age >= 6 else { return 0 }
    return min(1_500, audioJoinMs(configuration: configuration, scheduledMs: scheduledMs,
      reserve: reserve, age: age))
  }

  // Called under lock. Recheck the remaining playable time while waiting.
  // A stale observation or low buffer ends the wait. The original
  // task identity also fences cancellation and late timer callbacks.
  private func awaitReader(_ task: URLSessionDataTask, until deadline: TimeInterval) {
    let remaining = deadline - ProcessInfo.processInfo.systemUptime
    queue.asyncAfter(deadline: .now() + min(0.25, max(0, remaining))) { [weak self, weak task] in
      guard let self, let task else { return }
      self.lock.withLock {
        guard let record = self.taskRecords[task.taskIdentifier], record.awaitingReader else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if now < deadline, let reserve = self.audioReserve, now - reserve.time < 0.6,
           reserve.seconds.isFinite, reserve.seconds - (now - reserve.time) > (record.alternateAudio ? 2.5 : 5) {
          self.awaitReader(task, until: deadline)
        } else {
          record.awaitingReader = false
          task.resume()
        }
      }
    }
  }
  #endif
  private var lastVodLoss: TimeInterval?
  private var lossOrigin: YlRequestOrigin?
  func lastVideoLoss(for url: URL) -> TimeInterval? {
    guard let origin = YlRequestOrigin(url: url) else { return nil }
    return lock.withLock { origin == lossOrigin ? lastVodLoss : nil }
  }

  var lastVodLossTime: TimeInterval? { lock.withLock { lastVodLoss } }

  static let audioRecoveryWindow: TimeInterval = 12
  static let videoRecoveryWindow: TimeInterval = 6

  static func recoveringVideo(lastLoss: TimeInterval?, now: TimeInterval) -> Bool {
    guard let lastLoss else { return false }
    return now >= lastLoss && now - lastLoss < videoRecoveryWindow
  }

  private let listener: NWListener
  private var accessToken = UUID().uuidString.lowercased()
  private var session: URLSession!
  private var connections: [ObjectIdentifier: NWConnection] = [:]
  private let trafficScope: YlManagedBufferScope?
  private let credentialContext: YlHlsCredentialContext
  private var taskRecords: [Int: TaskRecord] = [:]
  private var connectionTasks: [ObjectIdentifier: URLSessionDataTask] = [:]
  private var connectionDeadlines: [ObjectIdentifier: DispatchSourceTimer] = [:]
  private var cancelled = false
  private var listeningPort: NWEndpoint.Port?

  init(
    originURL: URL,
    upstreamDiagnostics: YlHlsUpstreamDiagnostics = YlHlsUpstreamDiagnostics(),
    headers: [String: String],
    credentials: [String: String] = [:],
    configuration: YlNetworkConfiguration,
    credentialContext: YlHlsCredentialContext = YlHlsCredentialContext(),
    opaqueRetention: YlManagedBufferLedger.OpaqueHlsRetention? = nil,
    trafficScope: YlManagedBufferScope? = nil,
    resumeVod: Bool = false,
    immutableVideoOrigins: [String]? = nil,
    immutableAudioOrigins: [String]? = nil,
    playbackBufferOrigins: [String]? = nil,
    sessionFactory: (URLSessionConfiguration, URLSessionDelegate, OperationQueue) -> URLSession = {
      URLSession(configuration: $0, delegate: $1, delegateQueue: $2)
    }
  ) throws {
    self.resumeVod = resumeVod
    #if os(iOS)
    func enabled(_ origins: [String]?, key: String) -> Bool {
      let entries = origins ?? (Bundle.main.object(forInfoDictionaryKey: key) as? [String] ?? [])
      return resumeVod && headers.isEmpty && credentials.isEmpty &&
        Self.trustsImmutableOrigin(origin: originURL, entries: entries)
    }
    immutableVideo = enabled(immutableVideoOrigins, key: "YLPlayerImmutableHLSVideoOrigins")
    immutableAudio = enabled(immutableAudioOrigins, key: "YLPlayerImmutableHLSAudioOrigins")
    // Immutability alone does not authorize retaining media for playback.
    playbackBuffer = immutableVideo && trafficScope != nil &&
      enabled(playbackBufferOrigins, key: "YLPlayerHLSPlaybackBufferOrigins") ? YlHlsPlaybackBuffer() : nil
    #endif
    self.upstreamDiagnostics = upstreamDiagnostics
    self.trafficScope = trafficScope
    self.opaqueRetention = opaqueRetention
    self.credentialContext = credentialContext
    headerPolicy = YlHlsHeaderPolicy(originURL: originURL, headers: headers, credentials: credentials)
    self.configuration = configuration
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(
      host: NWEndpoint.Host("127.0.0.1"),
      port: .any
    )
    listener = try NWListener(using: parameters)
    super.init()

    let delegateQueue = OperationQueue()
    delegateQueue.name = "dev.ylplayer.hls.media-proxy.url-session"
    delegateQueue.maxConcurrentOperationCount = 1
    let sessionConfiguration = URLSessionConfiguration.ephemeral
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
    session = sessionFactory(sessionConfiguration, self, delegateQueue)

    let ready = DispatchSemaphore(value: 0)
    var startupError: NWError?
    listener.stateUpdateHandler = { [weak self] state in
      switch state {
      case .ready:
        self?.lock.withLock { self?.listeningPort = self?.listener.port }
        ready.signal()
      case let .failed(error):
        startupError = error
        ready.signal()
      default:
        break
      }
    }
    listener.newConnectionHandler = { [weak self] connection in
      self?.accept(connection)
    }
    listener.start(queue: queue)
    guard ready.wait(timeout: .now() + 2) == .success,
          startupError == nil,
          listeningPort != nil else {
      listener.cancel()
      session.invalidateAndCancel()
      throw NativePlayerError(
        category: "network",
        code: "network.local_proxy_unavailable",
        message: "The local HLS media proxy could not start.",
        diagnostic: startupError.map(YlAppleSafeDiagnostics.diagnostic)
      )
    }
  }

  func proxyURL(for destination: URL, credentialsStripped: Bool = false, alternateAudio: Bool = false,
                highVideo: Bool = false, lowVideo: Bool = false, audioInitialization: Bool = false) throws -> URL {
    guard let scheme = destination.scheme?.lowercased(),
          (scheme == "http" || scheme == "https"),
          destination.host?.isEmpty == false else {
      throw NativePlayerError(
        category: "container",
        code: "container.hls_url_invalid",
        message: "HLS media resources must use HTTP or HTTPS URLs."
      )
    }
    let (port, token) = try lock.withLock { () -> (NWEndpoint.Port, String) in
      guard !cancelled, let listeningPort else {
        throw NativePlayerError(
          category: "cancelled",
          code: "network.cancelled",
          message: "The HLS media proxy is no longer active."
        )
      }
      return (listeningPort, accessToken)
    }
    var components = URLComponents()
    components.scheme = "http"
    components.host = "127.0.0.1"
    components.port = Int(port.rawValue)
    var flags = [URLQueryItem]()
    if credentialsStripped { flags.append(URLQueryItem(name: "credentialsStripped", value: "1")) }
    if resumeVod && alternateAudio { flags.append(URLQueryItem(name: "audio", value: "1")) }
    #if os(iOS)
    if resumeVod && alternateAudio && audioInitialization {
      flags.append(URLQueryItem(name: "map", value: "1"))
    }
    if resumeVod, !alternateAudio, destination.pathExtension.lowercased() == "m4s" {
      if highVideo { flags.append(URLQueryItem(name: "high", value: "1")) }
      else if lowVideo, immutableVideo { flags.append(URLQueryItem(name: "low", value: "1")) }
    }
    #endif
    if !flags.isEmpty { components.queryItems = flags }
    components.path = "/\(token)/\(Self.encode(destination))/\(resourceName(for: destination))"
    guard let url = components.url else {
      throw NativePlayerError(
        category: "internal",
        code: "\(YlApplePlatform.current.rawValue).hls_loader_failed",
        message: "The local HLS media URL could not be created."
      )
    }
    return url
  }

  func cancelAll() {
    #if DEBUG
    var deliveries: [() -> Void] = []
    #endif
    let activeConnections = lock.withLock { () -> [NWConnection] in
      guard !cancelled else { return [] }
      cancelled = true
      #if DEBUG
      deliveries = diagnosticActiveTraces.values.compactMap {
        $0.trace.prepareFinish(outcome: 1, cancelCause: 1)
      }
      #endif
      #if os(iOS)
      pausedPrefetch.removeAll()
      handoffs.removeAll()
      interrupted.removeAll()
      bufferedHigh.removeAll()
      playbackBuffer?.discard()
      #endif
      taskRecords.removeAll()
      connectionTasks.removeAll()
      let values = Array(connections.values)
      connections.removeAll()
      connectionDeadlines.values.forEach { $0.cancel() }
      connectionDeadlines.removeAll()
      return values
    }
    #if DEBUG
    deliveries.forEach { $0() }
    #endif
    upstreamDiagnostics.clear()
    listener.cancel()
    session.invalidateAndCancel()
    activeConnections.forEach { $0.cancel() }
  }

  deinit {
    cancelAll()
  }

  private func accept(_ connection: NWConnection) {
    let identifier = ObjectIdentifier(connection)
    let accepted = lock.withLock { () -> Bool in
      guard !cancelled else { return false }
      connections[identifier] = connection
      // EOF closes only the client's write side. Independently bound the whole
      // exchange, including a stalled downstream send or a silent full close.
      let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
      let lifetime = (TimeInterval(max(1, configuration.connectTimeoutMs)) +
        TimeInterval(max(1, configuration.readTimeoutMs))) / 1_000
      timer.schedule(deadline: .now() + lifetime)
      timer.setEventHandler { [weak self, weak connection] in
        guard let self, let connection else { return }
        self.close(connection)
      }
      connectionDeadlines[identifier] = timer
      timer.resume()
      #if DEBUG
      diagnosticCounters["acceptedConnections", default: 0] += 1
      #endif
      return true
    }
    guard accepted else {
      connection.cancel()
      return
    }
    connection.stateUpdateHandler = { [weak self, weak connection] state in
      guard let self, let connection else { return }
      if case .failed(let error) = state {
        self.close(connection, diagnosticCancelCause: 3, diagnosticCancelSource: 1, diagnosticError: error)
      }
      if case .cancelled = state { self.close(connection) }
    }
    connection.start(queue: queue)
    receiveRequest(from: connection, accumulated: Data())
  }

  private func receiveRequest(from connection: NWConnection, accumulated: Data) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) {
      [weak self, weak connection] data, _, isComplete, error in
      guard let self, let connection else { return }
      if error != nil {
        self.close(connection, diagnosticCancelCause: 3, diagnosticCancelSource: 2, diagnosticError: error)
        return
      }
      var requestData = accumulated
      if let data { requestData.append(data) }
      guard requestData.count <= 64 * 1024 else {
        self.send(status: 431, body: Data(), headers: [:], to: connection)
        return
      }
      if requestData.range(of: Data("\r\n\r\n".utf8)) != nil {
        guard self.handle(requestData, on: connection) else { return }
        // A complete request followed by FIN still permits a response.
        if !isComplete { self.monitorDisconnect(connection) }
      } else if isComplete {
        self.close(connection, diagnosticCancelCause: 2)
      } else {
        self.receiveRequest(from: connection, accumulated: requestData)
      }
    }
  }

  private func handle(_ data: Data, on connection: NWConnection) -> Bool {
    guard let text = String(data: data, encoding: .utf8),
          let headerEnd = text.range(of: "\r\n\r\n") else {
      send(status: 400, body: Data(), headers: [:], to: connection)
      return false
    }
    let lines = text[..<headerEnd.lowerBound].components(separatedBy: "\r\n")
    guard let first = lines.first else {
      send(status: 400, body: Data(), headers: [:], to: connection)
      return false
    }
    let requestParts = first.split(separator: " ")
    guard requestParts.count >= 2,
          requestParts[0] == "GET" || requestParts[0] == "HEAD" else {
      send(status: 405, body: Data(), headers: [:], to: connection)
      return false
    }
    let requestTarget = String(requestParts[1])
    let path = requestTarget.split(separator: "?", maxSplits: 1).first ?? ""
    guard let destination = destination(forRequestPath: String(path)) else {
      send(status: 404, body: Data(), headers: [:], to: connection)
      return false
    }
    let requestToken = path.split(separator: "/").first
    let incomingHeaders = Self.headers(from: lines.dropFirst())
    let range = incomingHeaders["range"]
    let method = String(requestParts[0])
    let resourceKey = destination.absoluteString
    let flags = resumeVod ? URLComponents(string: requestTarget)?.queryItems : nil
    let audio = flags?.contains(URLQueryItem(name: "audio", value: "1")) == true
    let stripped = Self.inheritsCredentialStripping(fromRequestTarget: requestTarget) || !headerPolicy.isSourceOrigin(destination) || credentialContext.isStripped(resourceKey)
    if stripped { credentialContext.strip(resourceKey) }
    var request = makeRequest(destination: destination, range: range, method: method, credentialsStripped: stripped)
    let admitted = lock.withLock { () -> Bool in
      // Cancellation and disconnect remove ownership under this same lock.
      // Creating a task after URLSession invalidation raises an ObjC exception;
      // even the task factory and resume must belong to this admission fence.
      guard !cancelled, requestToken == Substring(accessToken),
            connections[ObjectIdentifier(connection)] === connection else { return false }
      // A single in-flight GET can serve identical readers before its
      // downstream response starts, including during backoff.
      let fullRead = resumeVod && method == "GET" && (range == nil || range == "bytes=0-")
      var handoff: URLSessionDataTask?
      #if os(iOS)
      let track: Track = audio ? .audio : .video
      if method == "GET", let held = handoffs[track] {
        if fullRead, !stripped, audio || flags?.contains(URLQueryItem(name: "high", value: "1")) == true,
           ProcessInfo.processInfo.systemUptime < held.deadline,
           let record = taskRecords[held.task.taskIdentifier], record.streamingPrefix != nil,
           record.resourceKey == resourceKey, record.range == range {
          handoff = held.task
          handoffs[track] = nil
        } else {
          expireHandoff(track)
        }
      }
      #endif
      if fullRead, let record = handoff.flatMap({ taskRecords[$0.taskIdentifier] }) ?? taskRecords.values.first(where: {
        $0.canJoin && $0.resourceKey == resourceKey && $0.range == range &&
          $0.alternateAudio == audio && $0.strippedAtAdmission == stripped
      }), let task = handoff ?? record.readers.first.flatMap({ connectionTasks[ObjectIdentifier($0)] }) {
        record.readers.append(connection)
        connectionTasks[ObjectIdentifier(connection)] = task
        #if os(iOS)
        if record.responseStarted, let fragment = record.streamingPrefix?.fragment {
          // Queue the missing bytes before the next live reader snapshot.
          // NWConnection sends in order, including an already queued prefix.
          let failed: (NWError?) -> Void = { [weak self, weak connection] error in
            if error != nil, let connection { self?.close(connection) }
          }
          sendHead(status: 200, headers: fragment.headers, to: connection, completion: failed)
          if !fragment.data.isEmpty {
            connection.send(content: fragment.data, completion: .contentProcessed(retainingPayloadCompletion(failed)))
          }
        }
        if handoff != nil || record.awaitingReader {
          record.awaitingReader = false
          task.resume()
        }
        #endif
        #if DEBUG
        diagnosticCounters["joinedRequests", default: 0] += 1
        #endif
        return true
      }
      let record = TaskRecord(
        connection: connection, method: method, range: range, opaqueRetention: opaqueRetention
      )
      record.alternateAudio = audio
      #if os(iOS)
      record.audioInitialization = audio && flags?.contains(URLQueryItem(name: "map", value: "1")) == true
      record.highVideo = fullRead && !audio && !stripped &&
        flags?.contains(URLQueryItem(name: "high", value: "1")) == true
      if let playbackBuffer, fullRead, !stripped, incomingHeaders["if-range"] == nil,
         record.highVideo || (audio && immutableAudio && !record.audioInitialization),
         interrupted[track]?.prefix.key != resourceKey {
        let now = ProcessInfo.processInfo.systemUptime
        let loss = interrupted[.video]
        let later = loss.flatMap { $0.prefix.high && !$0.disposable && now < $0.deadline ? $0.prefix.key : nil }
        if let unit = playbackBuffer.take(resourceKey, track: track, interruptedHigh: later, now: now) {
          // This is already in the player's queue. Do not count another
          // network transfer, update ABR timing or release a suffix slot.
          let length = unit.data.count
          var fields = ["Content-Length": String(length), "Content-Type": unit.type,
                        "Accept-Ranges": "bytes", "Cache-Control": "no-store"]
          if range != nil { fields["Content-Range"] = "bytes 0-\(length - 1)/\(length)" }
          sendHead(status: range == nil ? 200 : 206, headers: fields, to: connection) { _ in }
          connection.send(content: unit.data, completion: .contentProcessed(
            retainingPayloadCompletion { [weak self, unit] _ in
              withExtendedLifetime(unit) { self?.close(connection) }
            }))
          return true
        }
        record.playbackTicket = playbackBuffer.ticket(for: resourceKey, track: track)
      }
      if record.highVideo, immutableVideo {
        fallbackRead = nil
        record.highTimeline = accessToken
        if let index = bufferedHigh.firstIndex(where: { $0.key == resourceKey }) {
          let saved = bufferedHigh.remove(at: index)
          if saved.timeline != accessToken, saved.expiry > Date(), incomingHeaders["if-range"] == nil,
             interrupted[.video]?.prefix.key != resourceKey {
            // A hit is neither network traffic nor a speed observation.
            let fragment = saved.fragment
            var headers = fragment.headers
            headers["Cache-Control"] = "no-store"
            // A new item may ask for the same entire representation
            // as bytes=0-. Only a fresh complete 200 can reach this
            // path. Partial reads and prefix retries retain exact ranges.
            if range != nil {
              headers["Content-Range"] = "bytes 0-\(fragment.length - 1)/\(fragment.length)"
            }
            sendHead(status: range == nil ? 200 : 206, headers: headers, to: connection) { _ in }
            connection.send(content: fragment.data, completion: .contentProcessed(
              retainingPayloadCompletion { [weak self, fragment] _ in
                withExtendedLifetime(fragment) { self?.close(connection) }
              }))
            return true
          }
        }
      }
      record.lowVideo = fullRead && !audio && !stripped && immutableVideo &&
        flags?.contains(URLQueryItem(name: "low", value: "1")) == true
      if record.lowVideo { fallbackRead = ProcessInfo.processInfo.systemUptime }
      record.restartingVideo = fullRead && !audio && interruptedVideoKey == resourceKey &&
        Self.recoveringVideo(lastLoss: lastVodLoss, now: ProcessInfo.processInfo.systemUptime)
      if fullRead, let saved = interrupted[track], saved.disposable, saved.prefix.key != resourceKey,
         // Keep a cancelled low suffix for a same-rendition retry. Once
         // high is requested, it needs the single video reservation.
         (track == .audio || saved.prefix.high || record.highVideo),
         !((record.highVideo || record.lowVideo) && saved.prefix.high && resumePrefix === saved.prefix.fragment &&
           ProcessInfo.processInfo.systemUptime < saved.deadline) {
        interrupted[track] = nil
      }
      if method == "GET", let saved = interrupted[track], saved.prefix.key == resourceKey {
        interrupted[track] = nil
        let prefix = saved.prefix
        if fullRead, !stripped, prefix.range == range,
           ProcessInfo.processInfo.systemUptime < saved.deadline, claimTransfer(record) {
          record.pendingFragment = prefix.fragment
          record.resume = prefix.resume
          request.setValue("bytes=\(prefix.fragment.data.count)-\(prefix.fragment.length - 1)", forHTTPHeaderField: "Range")
        }
      }
      #endif
      #if DEBUG
      let connectionID = ObjectIdentifier(connection)
      diagnosticSequence += 1
      let diagnosticTrace = Self.diagnosticRequestCapture?.makeTrace(
        proxyID: diagnosticProxyID, requestID: diagnosticSequence,
        resourceToken: HMAC<SHA256>.authenticationCode(for: Data(resourceKey.utf8), using: diagnosticResourceKey)
          .map { String(format: "%02x", $0) }.joined(),
        didDeliver: { [weak self] in
          _ = self?.lock.withLock { self?.diagnosticActiveTraces.removeValue(forKey: connectionID) }
        })
      var taskRequest = request
      if let diagnosticTrace { taskRequest.setValue(diagnosticTrace.correlationID, forHTTPHeaderField: "X-Yl-Trace-Id") }
      #else
      let taskRequest = request
      #endif
      let task = session.dataTask(with: taskRequest)
      taskRecords[task.taskIdentifier] = record
      record.requestContext = headerPolicy.requestContext(for: destination, credentialsStripped: stripped)
      record.resourceKey = resourceKey
      record.joinable = fullRead
      record.strippedAtAdmission = stripped
      connectionTasks[ObjectIdentifier(connection)] = task
      #if DEBUG
      if let diagnosticTrace {
        diagnosticTrace.attachTask()
        record.trace = diagnosticTrace
        diagnosticTaskTraces[task.taskIdentifier] = diagnosticTrace
        diagnosticActiveTraces[connectionID] = (connection, diagnosticTrace)
      }
      diagnosticCounters["admittedRequests", default: 0] += 1
      diagnosticCounters["lastAdmissionUptime"] = ProcessInfo.processInfo.systemUptime
      #endif
      if audio, fullRead, let retry = audioRetry, retry.key == resourceKey {
        let remaining = retry.deadline - ProcessInfo.processInfo.systemUptime
        // AVPlayer may reopen just after the scheduled time.
        record.reopeningAudio = remaining > -1
        if remaining > 0 {
          schedule(task, after: remaining)
          return true
        }
      }
      #if os(iOS)
      // Do not pace initial playback, reopens or retries. The reserve
      // sample is only positive during automatic high playback.
      let now = ProcessInfo.processInfo.systemUptime
      // The next audio GET may be queued in the same tick as high
      // video. Hold at most one new full GET per track on departure.
      // Initializations, retries and suffixes keep their own deadlines.
      let audioPrefetch = audio && fullRead && immutableAudio && !stripped &&
        !record.audioInitialization && !record.reopeningAudio
      if (record.highVideo && immutableVideo && !record.restartingVideo || audioPrefetch),
         record.pendingFragment == nil, record.resume == nil {
        if holdPausedPrefetch(task, audio: audio) { return true }
        if leavingForeground, let sample = highReserve {
          let budget = Self.videoYield(configuration: configuration, reserve: sample.seconds, age: now - sample.time)
          if budget > 0 {
            yieldToPeer(task, until: now + budget, departure: accessToken)
            return true
          }
        }
      }
      // A checked audio suffix can finish while a low video retry
      // is still waiting for its first bytes. Give it one interval
      // before admitting the next speculative audio read. Never hold
      // the suffix itself or a reader that needs the same audio again.
      if audioPrefetch, record.pendingFragment == nil,
         let video = taskRecords.values.first(where: {
           $0.lowVideo && !$0.yieldedAudio && $0.attempts >= 2 && !$0.upstreamFinished &&
             !$0.readers.isEmpty && $0.resume == nil &&
             $0.refilledAudioKey.map({ $0 != resourceKey }) == true
         }) {
        let wait = Self.reopenGrace(configuration: configuration, delay: 0, audio: true)
        if wait > 0 {
          video.yieldedAudio = true
          schedule(task, after: Double(wait) / 1_000)
          return true
        }
      }
      // A map and its first segment can arrive in the same tick. Do
      // not spend the video's single yield on the initialization data.
      if fullRead, audio, !stripped, !record.audioInitialization, !record.reopeningAudio, record.pendingFragment == nil,
         let slow = taskRecords.values.first(where: { other in
           if other.fillingHighSuffix, let last = other.lastMediaByte {
             return !other.yieldedAudio && !other.upstreamFinished && !other.readers.isEmpty &&
               (0..<0.25).contains(now - last)
           }
           guard let start = other.highStarted ?? other.recoveringHighStarted else { return false }
           return !other.yieldedAudio && (other.attempts == 0 || other.recoveringHighStarted != nil) &&
             !other.upstreamFinished &&
             other.responseStarted && other.httpStatus == 200 && other.redirectCount == 0 &&
             canPrioritizeHigh(other, start: start, now: now)
         }) {
        let budget = audioBudget(at: now, video: slow)
        if budget > 0 {
          // Do not also delay the next video behind this audio GET.
          slow.yieldedAudio = true
          #if DEBUG
          diagnosticCounters["audioYields", default: 0] += 1
          #endif
          yieldToPeer(task, until: now + budget, video: slow)
          return true
        }
      }
      if record.highVideo, record.pendingFragment == nil, canPaceHighVideoLocked(at: now) {
        if let last = lastHighRead, last.duration >= 1, (0..<0.3).contains(now - last.end),
           audioBusy(now, admittingVideo: true),
           let sample = highReserve {
          let limit = Self.videoYield(configuration: configuration, reserve: sample.seconds, age: now - sample.time)
          // A second full yield can leave the next high GET without
          // headers when the link drops. Allow one position update.
          let budget = immutableVideo ? min(0.25, limit) : limit
          if budget > 0 {
            // Consume the signal once. Never count time in this queue as a slow transfer.
            lastHighRead = nil
            #if DEBUG
            diagnosticCounters["videoYields", default: 0] += 1
            #endif
            yieldToPeer(task, until: now + budget)
            return true
          }
        }
        record.highStarted = now
      } else if record.highVideo, immutableVideo, record.pendingFragment == nil,
                !record.restartingVideo, let origin = YlRequestOrigin(url: destination),
                now < rebuildHighUntil || videoRecoveryTimeLocked(for: origin).map({
                  (0..<Self.audioRecoveryWindow).contains(now - $0)
                }) == true {
        // Do not feed recovery timings into normal refill or ABR policy.
        record.recoveringHighStarted = now
      }
      #endif
      task.resume()
      return true
    }
    if !admitted { close(connection) }
    return admitted
  }

  private func schedule(_ task: URLSessionDataTask, after delay: TimeInterval, allowYield: Bool = true) {
    queue.asyncAfter(deadline: .now() + delay) { [weak self, weak task] in
      guard let self, let task else { return }
      self.lock.withLock {
        guard !self.cancelled, let record = self.taskRecords[task.taskIdentifier] else { return }
        #if os(iOS)
        // AVPlayer may reopen the same segment at the next retry
        // boundary. Join while the GET is still suspended, never replay a
        // completed response. A new reader ends this extra wait immediately.
        let now = ProcessInfo.processInfo.systemUptime
        let lowRetry = record.canAwaitLowVideoReader
        if lowRetry || (record.canAwaitAudioReader && !self.audioBlocksHighReopen(record, now: now)),
           let reserve = self.audioReserve, let scheduled = Int64(exactly: (delay * 1_000).rounded()) {
          let age = now - reserve.time
          let wait: Int64
          if lowRetry {
            wait = Self.lowVideoJoinMs(configuration: self.configuration, scheduledMs: scheduled,
              reserve: reserve.seconds, age: age)
          } else if let url = task.originalRequest?.url, let origin = YlRequestOrigin(url: url) {
            // A simultaneous video suffix retry need not publish a loss.
            // Only opted-in audio with deep reserve can wait independently.
            let recentLoss = self.videoRecoveryTimeLocked(for: origin).map { (0..<3).contains(now - $0) } ?? false
            let audioOnly = self.immutableAudio && !record.credentialsStripped && record.redirectCount == 0 &&
              self.headerPolicy.isSourceOrigin(url) && reserve.seconds - age >= 6
            wait = recentLoss || audioOnly ? Self.audioJoinMs(configuration: self.configuration,
              scheduledMs: scheduled, reserve: reserve.seconds, age: age) : 0
          } else {
            wait = 0
          }
          if wait > 0 {
            record.awaitingReader = true
            #if DEBUG
            self.diagnosticCounters[lowRetry ? "lowVideoJoinWaits" : "audioJoinWaits", default: 0] += 1
            #endif
            self.awaitReader(task, until: now + Double(wait) / 1_000)
            return
          }
        }
        #elseif os(macOS)
        // Two backoffs can expire together after the second outage. Give
        // the interrupted video a short head start before audio retries
        // compete for bandwidth. Never hold an initial audio request.
        if allowYield, record.alternateAudio, record.joinable, record.attempts > 0,
           let url = task.originalRequest?.url, let origin = YlRequestOrigin(url: url),
           self.taskRecords.values.contains(where: {
             $0.restartingVideo && $0.attempts >= 2 && !$0.upstreamFinished &&
               URL(string: $0.resourceKey).flatMap { YlRequestOrigin(url: $0) } == origin
           }) {
          let wait = Self.trackYieldMs(configuration: self.configuration)
          if wait > 0 {
            self.schedule(task, after: TimeInterval(wait) / 1_000, allowYield: false)
            return
          }
        }
        #endif
        task.resume()
      }
    }
  }

  private func monitorDisconnect(_ connection: NWConnection) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 1_024) {
      [weak self, weak connection] _, _, isComplete, error in
      guard let self, let connection else { return }
      if error != nil {
        self.close(connection, diagnosticCancelCause: 3, diagnosticCancelSource: 3, diagnosticError: error)
      } else if !isComplete {
        self.monitorDisconnect(connection)
      }
    }
  }

  private func makeRequest(
    destination: URL,
    range: String?,
    method: String = "GET",
    credentialsStripped: Bool = false
  ) -> URLRequest {
    var request = URLRequest(url: destination)
    request.httpMethod = method
    let ownedHeaders = Set(["range", "if-range", "host", "content-length"])
    for (name, value) in headerPolicy.headers(for: destination, credentialsStripped: credentialsStripped)
      where !ownedHeaders.contains(name.lowercased()) {
      request.setValue(value, forHTTPHeaderField: name)
    }
    if resumeVod { request.setValue("identity", forHTTPHeaderField: "Accept-Encoding") }
    if let range { request.setValue(range, forHTTPHeaderField: "Range") }
    return request
  }

  /// Completion ownership is independent of proxy cancellation and weak self.
  /// Kept as one seam so all response body/header/chunk-tail sends obey R18.
  func retainingPayloadCompletion(_ completion: @escaping (NWError?) -> Void) -> (NWError?) -> Void {
    { [opaqueRetention] error in
      defer { withExtendedLifetime(opaqueRetention) {} }; completion(error)
    }
  }

  private func send(
    status: Int,
    body: Data,
    headers: [String: String],
    to connection: NWConnection
  ) {
    var response = "HTTP/1.1 \(status) \(Self.reason(status))\r\n"
    for (name, value) in headers { response += "\(name): \(value)\r\n" }
    response += "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
    var payload = Data(response.utf8)
    payload.append(body)
    connection.send(content: payload, completion: .contentProcessed(retainingPayloadCompletion { [weak self] _ in
      self?.close(connection)
    }))
  }

  private func close(_ connection: NWConnection, diagnosticCancelCause: Int = 4,
    diagnosticCancelSource: Int = 0, diagnosticError: NWError? = nil) {
    #if DEBUG
    var deliver: (() -> Void)?
    #endif
    let task = lock.withLock { () -> URLSessionDataTask? in
      let identifier = ObjectIdentifier(connection)
      #if DEBUG
      deliver = diagnosticActiveTraces[identifier]?.trace.prepareFinish(outcome: 1,
        cancelCause: diagnosticCancelCause, cancelSource: diagnosticCancelSource, error: diagnosticError)
      #endif
      connections.removeValue(forKey: identifier)
      connectionDeadlines.removeValue(forKey: identifier)?.cancel()
      let task = connectionTasks.removeValue(forKey: identifier)
      if let task, let record = taskRecords[task.taskIdentifier] {
        record.readers.removeAll { $0 === connection }
        guard record.readers.isEmpty else { return nil }
        #if os(iOS)
        let track: Track = record.alternateAudio ? .audio : .video
        if pausedPrefetch[track] === task { pausedPrefetch[track] = nil }
        if holdForReopen(task, record: record, now: ProcessInfo.processInfo.systemUptime) { return nil }
        // Neither an abandoned high GET nor a low retry still has a
        // reader. Allow a reopen until the next rendition takes over.
        if record.highVideo || (record.continuingLowVideo && record.attempts > 0) {
          savePrefix(record, now: ProcessInfo.processInfo.systemUptime, disposable: true)
        }
        #endif
        #if DEBUG
        diagnosticCounters["closedWithActiveTask", default: 0] += 1
        #endif
        taskRecords.removeValue(forKey: task.taskIdentifier)
      }
      return task
    }
    #if DEBUG
    deliver?()
    #endif
    task?.cancel()
    connection.cancel()
  }

  #if os(iOS)
  // Called only after validating the exact 206 interval. Waiting for
  // the last byte can make AVPlayer abandon a progressing high GET.
  // Reuse the same reservation for the live prefix and any late reader.
  private func streamReopenedHigh(_ record: TaskRecord, task: URLSessionDataTask) {
    guard record.highVideo, !record.responseStarted, let fragment = record.pendingFragment,
          let resume = record.resume, resume.ifRange == nil else { return }
    let readers = lock.withLock { () -> [NWConnection] in
      guard !cancelled, record.highTimeline == accessToken, taskRecords[task.taskIdentifier] === record,
            !record.readers.isEmpty else { return [] }
      // A new timeline may be waiting for this very segment to build
      // its first reserve. The validated prefix is already available.
      let now = ProcessInfo.processInfo.systemUptime
      if now >= rebuildHighUntil {
        guard let sample = highReserve, Self.videoYield(configuration: configuration,
          reserve: sample.seconds, age: now - sample.time) > 0 else { return [] }
      }
      record.streamingPrefix = FragmentPrefix(key: record.resourceKey, fragment: fragment,
        resume: resume, range: record.range, high: true)
      record.pendingFragment = nil
      record.delivered = Int64(fragment.data.count)
      record.responseStarted = true
      record.joinable = false
      // Queue the original 200 headers and prefix before the suffix.
      // Only completion of the body send balances this suspension.
      record.pendingSends += 2
      task.suspend()
      return record.readers
    }
    guard !readers.isEmpty else { return }
    forward(readers, task: task, record: record, bodyBytes: nil) { reader, done in
      sendHead(status: 200, headers: fragment.headers, to: reader, completion: done)
    }
    forward(readers, task: task, record: record, bodyBytes: fragment.data.count) { reader, done in
      reader.send(content: fragment.data, completion: .contentProcessed(retainingPayloadCompletion(done)))
    }
  }
  #endif

  func urlSession(
    _ session: URLSession,
    dataTask: URLSessionDataTask,
    didReceive response: URLResponse,
    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
  ) {
    guard let record = lock.withLock({ taskRecords[dataTask.taskIdentifier] }) else {
      completionHandler(.cancel)
      return
    }
    guard let response = response as? HTTPURLResponse else {
      let failure = NativePlayerError(category: "network", code: "network.response_invalid",
        message: "The media server returned an invalid response.")
      record.reportedFailure = failure
      upstreamDiagnostics.record(failure, resource: record.resourceKey)
      completionHandler(.cancel)
      return
    }
    #if DEBUG
    record.trace?.response(status: response.statusCode,
      serverID: response.value(forHTTPHeaderField: "X-Yl-Request-Id").flatMap(Int.init))
    #endif
    if !record.responseStarted, record.pendingFragment != nil, response.statusCode == 200 {
      // Range ignored. Start from this fresh full body, never append it.
      record.pendingFragment = nil
      record.resume = nil
      lock.withLock { releaseTransfer(record) }
    }
    if record.responseStarted || record.pendingFragment != nil {
      // Check the exact remaining interval before appending or forwarding.
      guard record.resume?.accepts(response, offset: record.resumeOffset) == true else {
        #if os(iOS)
        lock.withLock {
          if record.streamingPrefix != nil {
            record.streamingPrefix = nil
            releaseTransfer(record)
          }
        }
        #endif
        record.resume = nil
        completionHandler(.cancel)
        return
      }
      if record.pendingFragment != nil { record.httpStatus = 200 }
      #if os(iOS)
      streamReopenedHigh(record, task: dataTask)
      #endif
      upstreamDiagnostics.succeeded(resource: record.resourceKey)
      completionHandler(.allow)
      return
    }
    if resumeVod, record.method == "GET", record.redirectCount == 0,
       record.range == nil || record.range == "bytes=0-" {
      var track: YlFragmentResume.ImmutableTrack?
      #if os(iOS)
      if (record.alternateAudio ? immutableAudio : immutableVideo),
         !record.credentialsStripped, let url = response.url, !shouldStage(record, url: url),
         url.absoluteString == record.resourceKey,
         url.user == nil, url.password == nil, headerPolicy.isSourceOrigin(url) {
        track = record.alternateAudio ? .audio : .video
      }
      #endif
      record.resume = YlFragmentResume(initial: response, immutableTrack: track)
      #if os(iOS)
      // Keep an interrupted low rendition on its original connection.
      // Closing it while switching down makes AVPlayer discard the first
      // completed suffix and reopen the same segment again. Decide on
      // high video continuation only at the interruption itself.
      if let resume = record.resume, resume.ifRange == nil {
        record.resume = nil
        if configuration.maxRetries > 0,
           let fragment = PendingFragment(response: response, audio: record.alternateAudio,
             scope: trafficScope, immutableHigh: record.highVideo) {
          let expiry = record.highTimeline == nil ? nil : Self.highExpiry(response, now: Date())
          if record.playbackTicket != nil, !YlHlsPlaybackBuffer.eligible(response) {
            record.playbackTicket = nil
          }
          lock.withLock {
            guard !cancelled, taskRecords[dataTask.taskIdentifier] === record, claimTransfer(record) else { return }
            // During an existing video outage the player may already be
            // switching renditions. Preserve its reopen and ABR signal.
            if record.lowVideo, let url = response.url, let origin = YlRequestOrigin(url: url) {
              let loss = videoRecoveryTimeLocked(for: origin)
              if loss.map({ ProcessInfo.processInfo.systemUptime - $0 >= Self.audioRecoveryWindow }) ?? true {
                record.continuingLowVideo = true
                record.resume = resume
              }
            }
            if record.highTimeline != nil, record.attempts == 0 {
              record.highExpiry = expiry
            }
            record.streamingPrefix = FragmentPrefix(key: record.resourceKey, fragment: fragment,
                                                    resume: resume, range: record.range, high: record.highVideo)
          }
        }
      }
      #endif
    }
    record.httpStatus = response.statusCode
    if !(200...299).contains(response.statusCode), record.reportedFailure == nil {
      let failure = YlHTTPFailure.error(status: response.statusCode)
      record.reportedFailure = failure
      upstreamDiagnostics.record(failure, resource: record.resourceKey, httpStatus: record.httpStatus)
    } else if (200...299).contains(response.statusCode) {
      upstreamDiagnostics.succeeded(resource: record.resourceKey)
    }
    // AVPlayer can reopen audio after the retry headers arrive, before
    // its body is complete. Leave this live transfer open to identical
    // readers. Audio and video must not compete for the same staging slot.
    if record.resume == nil, record.redirectCount == 0, configuration.maxRetries > 0,
       let url = dataTask.originalRequest?.url, shouldStage(record, url: url),
       let fragment = PendingFragment(response: response, audio: record.alternateAudio, scope: trafficScope),
       lock.withLock({
         guard taskRecords[dataTask.taskIdentifier] === record, record.joinable else { return false }
         guard claimTransfer(record) else { return false }
         record.pendingFragment = fragment
         return true
       }) {
      completionHandler(.allow)
      return
    }
    let declaredContentLength = response
      .value(forHTTPHeaderField: "Content-Length")
      .flatMap(Int64.init)
    let contentLength = declaredContentLength ?? response.expectedContentLength
    let readers = lock.withLock {
      #if os(iOS)
      // After a headerless retry, measure actual response progress,
      // excluding the time spent offline. Never hold the retry itself.
      if record.highVideo, record.attempts > 0, record.streamingPrefix != nil,
         record.httpStatus == 200, record.redirectCount == 0 {
        record.highStarted = nil
        record.recoveringHighStarted = ProcessInfo.processInfo.systemUptime
      }
      #endif
      record.joinable = false
      record.responseStarted = true
      record.usesChunkedTransfer = contentLength < 0
      record.pendingSends += 1
      return record.readers
    }
    var headers = [String: String]()
    for name in ["Content-Type", "Content-Range", "Accept-Ranges", "ETag"] {
      if let value = response.value(forHTTPHeaderField: name) {
        headers[name] = value
      }
    }
    if contentLength >= 0 {
      headers["Content-Length"] = String(contentLength)
    } else {
      headers["Transfer-Encoding"] = "chunked"
    }
    forward(readers, task: dataTask, record: record, bodyBytes: nil) { connection, done in
      sendHead(status: response.statusCode, headers: headers, to: connection, completion: done)
    }
    completionHandler(.allow)
  }

  func urlSession(
    _ session: URLSession,
    dataTask: URLSessionDataTask,
    didReceive data: Data
  ) {
    guard let record = lock.withLock({ taskRecords[dataTask.taskIdentifier] }),
          record.method != "HEAD" else { return }
    #if DEBUG
    record.trace?.body(bytes: data.count)
    lock.withLock { diagnosticCounters["receivedBodyBytes", default: 0] += Double(data.count) }
    #endif
    trafficScope?.recordNetworkBytes(data.count)
    if let fragment = record.pendingFragment {
      guard data.count <= fragment.length - fragment.data.count else {
        for reader in lock.withLock({ record.readers }) { close(reader) }
        return
      }
      fragment.data.append(data)
      #if os(iOS)
      // A staged 206 never enters the streaming progress path below.
      if record.highVideo, let resume = record.resume, resume.ifRange == nil, !data.isEmpty {
        lock.withLock {
          record.fillingHighSuffix = fragment.data.count < fragment.length
          record.lastMediaByte = ProcessInfo.processInfo.systemUptime
        }
      }
      #endif
      return
    }
    if let resume = record.resume {
      guard data.count <= resume.length - record.delivered else {
        for reader in lock.withLock({ record.readers }) { close(reader) }
        return
      }
    }
    record.delivered += Int64(data.count)
    let payload: Data
    if record.usesChunkedTransfer {
      var chunk = Data(String(data.count, radix: 16).utf8)
      chunk.append(Data("\r\n".utf8))
      chunk.append(data)
      chunk.append(Data("\r\n".utf8))
      payload = chunk
    } else {
      payload = data
    }
    dataTask.suspend()
    let readers = lock.withLock {
      // Admission sees each chunk either in the prefix or in the live
      // broadcast. Drop the prefix before sending the last chunk.
      #if os(iOS)
      if record.highStarted != nil || record.recoveringHighStarted != nil ||
          (record.alternateAudio && record.attempts > 0 && record.streamingPrefix != nil) {
        record.lastMediaByte = ProcessInfo.processInfo.systemUptime
      }
      if let fragment = record.streamingPrefix?.fragment {
        if record.highVideo, let resume = record.resume, resume.ifRange == nil {
          record.fillingHighSuffix = record.delivered < resume.length
          record.lastMediaByte = ProcessInfo.processInfo.systemUptime
        }
        if data.count < fragment.length - fragment.data.count {
          fragment.data.append(data)
        } else {
          if record.highExpiry != nil || record.playbackTicket != nil, record.attempts == 0,
             data.count == fragment.length - fragment.data.count {
            fragment.data.append(data)
            record.completedFragment = fragment
          }
          record.streamingPrefix = nil
          releaseTransfer(record)
        }
      }
      #endif
      record.pendingSends += 1
      return record.readers
    }
    forward(readers, task: dataTask, record: record, bodyBytes: data.count) { connection, done in
      connection.send(content: payload, completion: .contentProcessed(retainingPayloadCompletion(done)))
    }
  }

  // One pending send per upstream chunk. Backpressure lasts until every
  // reader has accepted it or disconnected, without a per-reader queue.
  private func forward(_ readers: [NWConnection], task: URLSessionDataTask, record: TaskRecord,
                       bodyBytes: Int?, send: (NWConnection, @escaping (NWError?) -> Void) -> Void) {
    let complete = { [weak self, weak task] in
      guard let self, let task else { return }
      self.responseSendDidComplete(task: task, record: record, resumeTask: bodyBytes != nil)
    }
    // A data callback already queued before suspension can still
    // extend the prefix. Balance only that callback's backpressure.
    if readers.isEmpty { complete(); return }
    let group = readers.count > 1 ? DispatchGroup() : nil
    for reader in readers {
      group?.enter()
      #if DEBUG
      let started = record.trace?.enqueue()
      #endif
      send(reader) { [weak self] error in
        #if DEBUG
        record.trace?.sent(started: started, bytes: bodyBytes ?? 0, failed: error != nil)
        if error != nil, group == nil { record.trace?.finish(outcome: 2) }
        #endif
        if error != nil { self?.close(reader) }
        if let group { group.leave() } else { complete() }
      }
    }
    group?.notify(queue: queue, execute: complete)
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    guard let destination = request.url else {
      completionHandler(nil)
      return
    }
    guard let record = lock.withLock({ taskRecords[task.taskIdentifier] }) else {
      completionHandler(nil)
      return
    }
    if record.responseStarted || record.pendingFragment != nil {
      record.resume = nil
      completionHandler(nil)
      return
    }
    lock.withLock { record.joinable = false }
    record.httpStatus = response.statusCode
    record.requestContext = record.requestContext?.child(at: destination, redirect: true)
    if record.credentialsStripped { credentialContext.strip(record.resourceKey) }
    guard record.redirectCount <= configuration.maxRedirects else {
      let failure = NativePlayerError(category: "network", code: "network.redirect_limit",
        message: "The media request exceeded the configured redirect limit.")
      record.reportedFailure = failure
      upstreamDiagnostics.record(failure, resource: record.resourceKey, httpStatus: record.httpStatus)
      completionHandler(nil)
      return
    }
    completionHandler(makeRequest(
      destination: destination,
      range: record.range,
      method: record.method,
      credentialsStripped: record.credentialsStripped
    ))
  }

  #if DEBUG
  func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
    let trace = lock.withLock { diagnosticTaskTraces[task.taskIdentifier] }
    trace?.metrics(metrics, task: task)
  }
  #endif

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    didCompleteWithError error: Error?
  ) {
    #if DEBUG
    // Cancelling playback removes TaskRecord immediately. Diagnostic ownership
    // survives until Foundation delivers metrics and its terminal callback.
    let diagnosticTrace = lock.withLock { diagnosticTaskTraces.removeValue(forKey: task.taskIdentifier) }
    let diagnosticError = error as NSError?
    diagnosticTrace?.taskCompleted(outcome: error == nil ? 0 :
      (diagnosticError?.domain == NSURLErrorDomain && diagnosticError?.code == NSURLErrorCancelled ? 1 : 2))
    #endif
    var error = error
    let outcome = lock.withLock { () -> (TaskRecord, Error?)? in
      #if DEBUG
      diagnosticCounters["upstreamCompletions", default: 0] += 1
      diagnosticCounters["lastCompletionUptime"] = ProcessInfo.processInfo.systemUptime
      if let error {
        let cancelled = (error as NSError).domain == NSURLErrorDomain && (error as NSError).code == NSURLErrorCancelled
        diagnosticCounters[cancelled ? "cancelledCompletions" : "failedCompletions", default: 0] += 1
      }
      #endif
      guard let record = taskRecords[task.taskIdentifier] else { return nil }
      #if DEBUG
      record.trace?.point("upstreamComplete")
      #endif
      #if os(iOS)
      let track: Track = record.alternateAudio ? .audio : .video
      if handoffs[track]?.task === task {
        handoffs[track] = nil
        taskRecords.removeValue(forKey: task.taskIdentifier)
        if error != nil { savePrefix(record, now: ProcessInfo.processInfo.systemUptime, disposable: true) }
        return nil
      }
      #endif
      if let fragment = record.pendingFragment, error != nil || fragment.data.count != fragment.length {
        if error == nil { error = URLError(.networkConnectionLost) }
        // Only an immutable segment can retain an unpublished prefix while
        // the same live GET is backing off. All other attempts start clean.
        if record.resume == nil || fragment.data.isEmpty || fragment.data.count >= fragment.length {
          record.pendingFragment = nil
          releaseTransfer(record)
          if !record.alternateAudio { record.restartingVideo = true }
        }
      }
      record.upstreamFinished = true
      record.upstreamError = error
      #if os(iOS)
      if let fragment = record.completedFragment {
        record.completedFragment = nil
        if error == nil, record.delivered == fragment.length, record.httpStatus == 200,
           record.redirectCount == 0, record.reportedFailure == nil {
          if let expiry = record.highExpiry {
            retainHigh(record, fragment: fragment, expiry: expiry)
          } else if let playbackBuffer, let ticket = record.playbackTicket,
                    let reservation = fragment.reservation, let type = fragment.headers["Content-Type"] {
            playbackBuffer.append(.init(ticket: ticket, data: fragment.data, type: type, reservation: reservation))
            // Paused playback may never deliver another time observation.
            queue.asyncAfter(deadline: .now() + 120) { [weak self, weak reservation] in
              guard let self, let reservation else { return }
              self.lock.withLock { self.playbackBuffer?.expire(reservation) }
            }
          }
        }
      }
      if record.alternateAudio, !record.strippedAtAdmission, error == nil {
        lastAudioEnd = ProcessInfo.processInfo.systemUptime
        if record.attempts > 0, record.responseStarted, let resume = record.resume,
           resume.ifRange == nil, record.delivered == resume.length, record.reportedFailure == nil,
           let url = URL(string: record.resourceKey), let origin = YlRequestOrigin(url: url) {
          for peer in taskRecords.values where peer.lowVideo && peer.attempts > 0 &&
              URL(string: peer.resourceKey).flatMap({ YlRequestOrigin(url: $0) }) == origin {
            peer.refilledAudioKey = record.resourceKey
          }
        }
        // Only count successful full audio GETs, never an init, error
        // or retry. A stalled or failed video won't defer audio.
        if record.method == "GET", record.httpStatus == 200, record.delivered > 0,
           record.attempts == 0, record.redirectCount == 0, !record.reopeningAudio, !record.audioInitialization,
           let url = URL(string: record.resourceKey), url.pathExtension.lowercased() == "m4s" {
          // Audio can finish between video headers and the first byte.
          // The actual yield still requires fresh, progressing video data.
          let now = ProcessInfo.processInfo.systemUptime
          let rebuilding = now < rebuildHighUntil
          let previous = lastRebuildAudio
          if rebuilding { lastRebuildAudio = RebuildAudio(key: record.resourceKey, end: now) }
          for peer in taskRecords.values where peer.highVideo && peer.responseStarted && !peer.upstreamFinished {
            if peer.recoveringHighStarted != nil { peer.audioRefilled = true }
            // A low GET completed on its own suffix can leave the next
            // high GET on the ordinary timing path, even after a loss.
            guard peer.highTimeline == accessToken, !peer.yieldedAudio,
                  let media = URL(string: peer.resourceKey), let origin = YlRequestOrigin(url: media),
                  origin == YlRequestOrigin(url: url) else { continue }
            peer.audioRefilled = true
            guard rebuilding else { continue }
            // Consecutive audio and video responses can finish in
            // either order. Include the prior audio from the same
            // tick, but require a distinct full GET during this video.
            if let start = peer.highStarted ?? peer.recoveringHighStarted,
               previous?.precedesRefill(record.resourceKey, videoStart: start) == true {
              peer.multipleAudioRefills = true
            }
          }
        }
      }
      if let start = record.highStarted {
        let now = ProcessInfo.processInfo.systemUptime
        let complete = error == nil && record.attempts == 0 && record.redirectCount == 0 && record.httpStatus == 200
        lastHighRead = complete && !record.yieldedAudio ? (now, now - start) : nil
      }
      if let error, record.alternateAudio, !record.audioInitialization, record.attempts == 0,
         record.responseStarted, record.httpStatus == 200, record.redirectCount == 0,
         record.reportedFailure == nil, YlManagedRequestPolicy.isTransient(error),
         let prefix = record.streamingPrefix, prefix.fragment.data.count == record.delivered,
         let url = URL(string: record.resourceKey), let origin = YlRequestOrigin(url: url),
         Self.continueAudioTail(length: prefix.fragment.length, delivered: prefix.fragment.data.count,
           fallback: fallbackRead, loss: videoRecoveryTimeLocked(for: origin),
           now: ProcessInfo.processInfo.systemUptime) {
        record.resume = prefix.resume
      }
      // Closing a partially delivered high segment makes AVPlayer
      // restart at the preceding independent segment. Keep this GET
      // alive across its first loss only with fresh high playback reserve.
      if let error, record.highVideo, record.attempts == 0, record.responseStarted,
         record.httpStatus == 200, record.redirectCount == 0, record.reportedFailure == nil,
         YlManagedRequestPolicy.isTransient(error), let sample = highReserve,
         let start = record.highStarted, let prefix = record.streamingPrefix,
         prefix.fragment.data.count == record.delivered {
        let now = ProcessInfo.processInfo.systemUptime
        if Self.videoYield(configuration: configuration, reserve: sample.seconds, age: now - sample.time) > 0,
           Self.canContinueHigh(elapsed: now - start, delivered: record.delivered,
                                length: prefix.fragment.length, configuration: configuration) {
          record.resume = prefix.resume
        }
      }
      if record.highVideo, record.streamingPrefix != nil, record.attempts >= configuration.maxRetries {
        // Exhausted suffix attempts must still publish loss and allow a reopen.
        record.resume = nil
      }
      if error == nil, record.continuingLowVideo, record.attempts > 0,
         let resume = record.resume, resume.length == record.delivered {
        slowLowRecoveryAt = record.attempts >= 3 ? ProcessInfo.processInfo.systemUptime : nil
      }
      if error == nil, record.restartingVideo, record.httpStatus == 200,
         interruptedVideoKey == record.resourceKey {
        interruptedVideoKey = nil
      }
      #endif
      if error == nil, record.alternateAudio, record.method == "GET", record.httpStatus == 200,
         audioRetry?.key == record.resourceKey {
        audioRetry = nil
      }
      if let error, record.reportedFailure == nil {
        // Headerless retries and validated suffixes already have their own
        // recovery path. Switching in parallel can start a second transfer.
        if resumeVod, record.method == "GET", record.httpStatus == 200,
           record.delivered > 0, record.resume == nil, YlManagedRequestPolicy.isTransient(error) {
          let now = ProcessInfo.processInfo.systemUptime
          #if os(iOS)
          if let prefix = record.streamingPrefix, prefix.fragment.data.count == record.delivered {
            savePrefix(record, now: now)
          }
          #endif
          if record.alternateAudio {
            noteAudioInterruption(record, now: now)
          } else {
            let origin = record.redirectCount == 0
              ? task.originalRequest?.url.flatMap { YlRequestOrigin(url: $0) } : nil
            #if os(iOS)
            let failure = error as NSError
            lastVideoTimedOut = failure.domain == NSURLErrorDomain && failure.code == NSURLErrorTimedOut
            retiredTimeout = nil
            highLossWithReserve = record.highVideo && record.attempts == 0 &&
              interrupted[.video]?.prefix.key == record.resourceKey &&
              highReserve.map { Self.canReopenHigh(configuration: configuration,
                reserve: $0.seconds, age: now - $0.time) } == true
            interruptedVideoKey = nil
            // Look back two recovery windows on this origin. A first
            // failure may have occurred before receiving any headers.
            if let origin, record.range == nil || record.range == "bytes=0-",
               let previous = videoRecoveryTimeLocked(for: origin), now - previous < 12 {
              interruptedVideoKey = record.resourceKey
            }
            #endif
            lastVodLoss = now
            lossOrigin = origin
          }
        }
        let failure = YlNetworkByteSource.transportError(error)
        upstreamDiagnostics.record(failure, resource: record.resourceKey, httpStatus: record.httpStatus)
      }
      guard record.pendingSends == 0 else { return nil }
      taskRecords.removeValue(forKey: task.taskIdentifier)
      if resumeIfPossible(record, error: record.upstreamError) { return nil }
      for reader in record.readers { connectionTasks.removeValue(forKey: ObjectIdentifier(reader)) }
      return (record, record.upstreamError)
    }
    guard let (record, error) = outcome else { return }
    finishProxyResponse(record, error: error)
  }

  // Called under lock. AVPlayer can immediately reopen a failed audio
  // segment several times across a video switch. Apply the network policy
  // only to the same full GET and bound the wait to one second.
  private func noteAudioInterruption(_ record: TaskRecord, now: TimeInterval) {
    guard configuration.maxRetries > 0, record.redirectCount == 0,
          record.range == nil || record.range == "bytes=0-" else { return }
    let repeated = audioRetry.map { $0.key == record.resourceKey && now < $0.deadline + 1 } ?? false
    let attempt = repeated && configuration.maxRetries > 1 ? 2 : 1
    if let delay = YlManagedRequestPolicy().retryDelay(attempt: attempt, configuration: configuration, retryAfter: nil) {
      audioRetry = (record.resourceKey, now + Double(min(delay, 1_000)) / 1_000)
    }
  }

  static func inheritsCredentialStripping(fromRequestTarget target: String) -> Bool {
    URLComponents(string: target)?.queryItems?.contains {
      $0.name == "credentialsStripped" && $0.value == "1"
    } == true
  }

  static func completionAction(
    responseStarted: Bool,
    usesChunkedTransfer: Bool,
    method: String,
    error: Error?
  ) -> CompletionAction {
    guard responseStarted else { return .badGateway }
    guard error == nil else { return .close }
    return usesChunkedTransfer && method != "HEAD" ? .finishChunked : .close
  }

  static func badGatewayBody(_ error: Error?) -> Data {
    guard let error else { return Data() }
    let failure = YlAppleSafeDiagnostics.failure(YlNetworkByteSource.transportError(error), scope: .session)
    return Data("\(failure.code): \(failure.message)".utf8)
  }

  // Called under lock after the last downstream send completes. Keep one AVPlayer
  // response open across retries without caching or replaying its prefix.
  private func resumeIfPossible(_ record: TaskRecord, error: Error?) -> Bool {
    guard resumeVod, record.method == "GET", record.redirectCount == 0,
          record.reportedFailure == nil, let error, YlManagedRequestPolicy.isTransient(error),
          record.attempts < configuration.maxRetries,
          let url = URL(string: record.resourceKey),
          let delay = YlManagedRequestPolicy().retryDelay(attempt: record.attempts + 1,
            configuration: configuration, retryAfter: nil) else { return false }
    // Before any response, even a new audio or init request can be
    // retried safely. After headers, only a validated suffix is usable.
    var range = record.range
    if record.responseStarted || record.pendingFragment != nil {
      let offset = record.resumeOffset
      guard let resume = record.resume, offset > 0, offset < resume.length else { return false }
      range = "bytes=\(offset)-\(resume.length - 1)"
    }
    // Publish the suspended retry before releasing the lock. This keeps
    // cancellation and new readers attached to the same attempt budget.
    record.attempts += 1
    #if os(iOS)
    if record.highVideo, record.resume != nil { retriedHighSuffix = true }
    record.lastMediaByte = nil
    record.fillingHighSuffix = false
    record.recoveringHighStarted = nil
    #endif
    var request = makeRequest(destination: url, range: range, credentialsStripped: record.credentialsStripped)
    if let validator = record.resume?.ifRange { request.setValue(validator, forHTTPHeaderField: "If-Range") }
    let next = session.dataTask(with: request)
    record.upstreamFinished = false
    record.upstreamError = nil
    taskRecords[next.taskIdentifier] = record
    for reader in record.readers { connectionTasks[ObjectIdentifier(reader)] = next }
    if record.joinable, !record.alternateAudio, record.resume == nil, record.httpStatus == nil, record.attempts == 1,
       let origin = YlRequestOrigin(url: url) {
      unansweredVideo = (origin, ProcessInfo.processInfo.systemUptime)
    }
    // Video has already waited through both backoffs. An audio reopen
    // can still arrive at the switch, so keep its bounded join window.
    var grace = record.joinable && record.attempts == 2
      ? Self.reopenGrace(configuration: configuration, delay: delay, audio: record.alternateAudio) : 0
    #if os(iOS)
    if record.continuingLowVideo, record.attempts == 2 {
      grace = Self.lowSuffixGrace(configuration: configuration, delay: delay,
        lastRecovery: slowLowRecoveryAt, now: ProcessInfo.processInfo.systemUptime)
    }
    #endif
    schedule(next, after: TimeInterval(delay + grace) / 1_000)
    return true
  }

  static func trackYieldMs(configuration: YlNetworkConfiguration) -> Int64 {
    // Bound a single yield by the retry policy and one tenth of a read.
    min(1_000, configuration.readTimeoutMs / 10, configuration.maxRetryDelayMs,
        min(500, configuration.baseRetryDelayMs) * 2)
  }

  private func shouldStage(_ record: TaskRecord, url: URL) -> Bool {
    #if os(iOS)
    // Only hold a full replacement for a previously interrupted body.
    // Delaying an unanswered audio retry through its last byte can cause
    // AVPlayer to open the same fragment again after the switch.
    return record.alternateAudio ? record.reopeningAudio : record.restartingVideo
    #else
    if record.alternateAudio {
      if record.reopeningAudio { return true }
      guard record.attempts > 0, let loss = videoRecoveryTime(for: url) else { return false }
      return Self.shouldStageAudioRetry(age: ProcessInfo.processInfo.systemUptime - loss)
    }
    // Stream the first fallback immediately. Holding it while AVPlayer is
    // still switching can make it return to the failed rendition.
    guard let loss = videoRecoveryTime(for: url) else { return false }
    return record.restartingVideo ||
      Self.shouldStageVideo(age: ProcessInfo.processInfo.systemUptime - loss, attempts: record.attempts)
    #endif
  }

  #if os(macOS)
  // A second outage may hit audio before any headers arrive. A new
  // reader can then race its retry even without a prior audio prefix.
  // Stream through the initial switch, just as for video.
  static func shouldStageAudioRetry(age: TimeInterval) -> Bool {
    (3..<12).contains(age)
  }
  #endif

  // Give the new rendition half the normal six-second recovery window
  // to start streaming. Protect the following reads for up to two windows.
  static func shouldStageVideo(age: TimeInterval, attempts: Int) -> Bool {
    attempts == 0 && (3..<12).contains(age)
  }

  static func reopenGrace(configuration: YlNetworkConfiguration, delay: Int64, audio: Bool) -> Int64 {
    guard audio else { return 0 }
    return min(500, configuration.baseRetryDelayMs, max(0, configuration.maxRetryDelayMs - delay))
  }

  private func finishProxyResponse(_ record: TaskRecord, error: Error?) {
    for reader in record.readers {
      finishProxyResponse(record, to: reader, error: error)
    }
  }

  private func finishProxyResponse(_ record: TaskRecord, to reader: NWConnection, error: Error?) {
    if let fragment = record.pendingFragment, error == nil {
      sendHead(status: 200, headers: fragment.headers, to: reader) { _ in }
      #if DEBUG
      let started = record.trace?.enqueue()
      #endif
      reader.send(content: fragment.data, completion: .contentProcessed(retainingPayloadCompletion { [weak self, fragment] error in
        #if DEBUG
        record.trace?.sent(started: started, bytes: fragment.length, failed: error != nil)
        record.trace?.finish(outcome: error == nil ? 0 : 2)
        #endif
        withExtendedLifetime(fragment) { self?.close(reader) }
      }))
      return
    }
    switch Self.completionAction(
      responseStarted: record.responseStarted,
      usesChunkedTransfer: record.usesChunkedTransfer,
      method: record.method,
      error: error
    ) {
    case .badGateway:
      #if DEBUG
      record.trace?.finish(outcome: 3)
      #endif
      send(
        status: 502,
        body: Self.badGatewayBody(record.reportedFailure ?? error),
        headers: ["Content-Type": "text/plain; charset=utf-8"],
        to: reader
      )
    case .finishChunked:
      #if DEBUG
      let sendStarted = record.trace?.enqueue()
      #endif
      reader.send(
        content: Data("0\r\n\r\n".utf8),
        completion: .contentProcessed(retainingPayloadCompletion { [weak self] error in
          #if DEBUG
          record.trace?.sent(started: sendStarted, bytes: 0, failed: error != nil)
          record.trace?.finish(outcome: error != nil ? 2 : (record.reportedFailure == nil ? 0 : 3))
          #endif
          self?.close(reader)
        })
      )
    case .close:
      #if DEBUG
      record.trace?.finish(outcome: error == nil && record.reportedFailure == nil ? 0 : 3)
      #endif
      close(reader)
    }
  }

  private func responseSendDidComplete(
    task: URLSessionDataTask,
    record: TaskRecord,
    resumeTask: Bool
  ) {
    let state = lock.withLock { () -> (current: Bool, finished: Bool, error: Error?) in
      guard taskRecords[task.taskIdentifier] === record else {
        return (false, false, nil)
      }
      record.pendingSends = max(0, record.pendingSends - 1)
      guard record.upstreamFinished, record.pendingSends == 0 else {
        return (true, false, nil)
      }
      taskRecords.removeValue(forKey: task.taskIdentifier)
      if resumeIfPossible(record, error: record.upstreamError) { return (false, false, nil) }
      for reader in record.readers { connectionTasks.removeValue(forKey: ObjectIdentifier(reader)) }
      return (true, true, record.upstreamError)
    }
    guard state.current else { return }
    if state.finished {
      finishProxyResponse(record, error: state.error)
    } else if resumeTask {
      task.resume()
    }
  }

  private func sendHead(
    status: Int,
    headers: [String: String],
    to connection: NWConnection,
    completion: @escaping (NWError?) -> Void
  ) {
    var response = "HTTP/1.1 \(status) \(Self.reason(status))\r\n"
    for (name, value) in headers { response += "\(name): \(value)\r\n" }
    response += "Connection: close\r\n\r\n"
    connection.send(
      content: Data(response.utf8),
      completion: .contentProcessed(retainingPayloadCompletion(completion))
    )
  }

  private static func headers<S: Sequence>(from lines: S) -> [String: String]
  where S.Element == String {
    var result = [String: String]()
    for line in lines {
      guard let separator = line.firstIndex(of: ":") else { continue }
      let name = line[..<separator].trimmingCharacters(in: .whitespaces).lowercased()
      let value = line[line.index(after: separator)...]
        .trimmingCharacters(in: .whitespaces)
      result[name] = value
    }
    return result
  }

  private static func reason(_ status: Int) -> String {
    switch status {
    case 200: "OK"
    case 206: "Partial Content"
    case 400: "Bad Request"
    case 404: "Not Found"
    case 405: "Method Not Allowed"
    case 416: "Range Not Satisfiable"
    case 431: "Request Header Fields Too Large"
    default: status >= 500 ? "Bad Gateway" : "Response"
    }
  }

  private static func encode(_ destination: URL) -> String {
    Data(destination.absoluteString.utf8)
      .base64EncodedString()
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }

  private func destination(forRequestPath path: String) -> URL? {
    let components = path.split(separator: "/", omittingEmptySubsequences: true)
    guard components.count >= 2, components[0] == Substring(lock.withLock { accessToken }) else {
      return nil
    }
    var payload = String(components[1])
      .replacingOccurrences(of: "-", with: "+")
      .replacingOccurrences(of: "_", with: "/")
    let remainder = payload.count % 4
    if remainder != 0 {
      payload += String(repeating: "=", count: 4 - remainder)
    }
    guard let data = Data(base64Encoded: payload),
          let value = String(data: data, encoding: .utf8),
          let destination = URL(string: value),
          let scheme = destination.scheme?.lowercased(),
          (scheme == "http" || scheme == "https"),
          destination.host?.isEmpty == false else { return nil }
    return destination
  }

  private func resourceName(for destination: URL) -> String {
    destination.lastPathComponent.isEmpty ? "media" : destination.lastPathComponent
  }
}

private extension NSLock {
  func withLock<T>(_ body: () throws -> T) rethrows -> T {
    lock()
    defer { unlock() }
    return try body()
  }
}

#if DEBUG
/// Owned IPv4 diagnostic only. A per-capture HMAC binds the observed TCP tuple
/// without exporting addresses, ports, credentials, or the capture key.
struct YlHlsProxyConnectionCapture {
  let key: Data
  let observer: ([String: Any]) -> Void
  // Foundation's diagnostic description is not a public identity contract.
  // Export only the observed UUID/task-number form, never arbitrary description
  // text (which could contain a URL). Other formats remain explicitly unknown.
  static func taskIdentity(_ description: String) -> String? {
    let pattern = "^LocalDataTask <[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}>\\.<[1-9][0-9]*>\\z"
    guard description.range(of: pattern, options: .regularExpression) != nil else { return nil }
    return String(description.dropFirst("LocalDataTask ".count)).lowercased()
  }
  static func token(key: Data, localAddress: String?, localPort: Int?,
    remoteAddress: String?, remotePort: Int?) -> String? {
    guard let localAddress, let local = IPv4Address(localAddress),
      let remoteAddress, let remote = IPv4Address(remoteAddress),
      let localPort, let remotePort,
      let clientPort = UInt16(exactly: localPort), clientPort > 0,
      let serverPort = UInt16(exactly: remotePort), serverPort > 0 else { return nil }
    var bytes = Data("yl-connection-v1\n".utf8)
    bytes.append(local.rawValue)
    bytes.append(contentsOf: [UInt8(clientPort >> 8), UInt8(clientPort & 255)])
    bytes.append(remote.rawValue)
    bytes.append(contentsOf: [UInt8(serverPort >> 8), UInt8(serverPort & 255)])
    return HMAC<SHA256>.authenticationCode(for: bytes, using: SymmetricKey(data: key))
      .map { String(format: "%02x", $0) }.joined()
  }
}

/// One bounded record per admitted request, enabled only by an explicit observer.
/// Transport completion freezes send/body fields. Delivery additionally waits
/// for the attached Foundation task; late transport callbacks stay ignored.
final class YlHlsProxyRequestTrace {
  private let lock = NSLock()
  private var sealed = false
  private var downstreamFinished = false
  private var taskPending = false
  private var values: [String: Any]
  private let observer: ([String: Any]) -> Void
  private let connections: YlHlsProxyConnectionCapture?
  private let proxyID: String
  private let requestID: Int
  let correlationID: String
  init(proxyID: String, requestID: Int, resourceToken: String? = nil,
    connections: YlHlsProxyConnectionCapture? = nil, observer: @escaping ([String: Any]) -> Void) {
    self.observer = observer
    self.connections = connections; self.proxyID = proxyID; self.requestID = requestID
    let correlationID = UUID().uuidString
    self.correlationID = correlationID
    values = ["version": 5, "metrics": NSNull(), "correlationID": correlationID, "proxyID": proxyID, "requestID": Double(requestID),
      "admission": ProcessInfo.processInfo.systemUptime,
      "bodyBytes": 0.0, "sentBodyBytes": 0.0, "bodyCallbacks": 0.0,
      "sendCount": 0.0, "sendCompletions": 0.0, "sendFailures": 0.0,
      "sendWaitSum": 0.0, "sendWaitMax": 0.0]
    if let resourceToken { values["version"] = 7; values["resourceToken"] = resourceToken }
  }
  private func update(allowAfterDownstream: Bool = false, _ action: (inout [String: Any], Double) -> Void) {
    lock.withLock {
      guard !sealed && (allowAfterDownstream || !downstreamFinished) else { return }
      action(&values, ProcessInfo.processInfo.systemUptime)
    }
  }
  // Date pairs stay within the Foundation clock; never subtract them from uptime.
  static func interval(from start: Date?, to end: Date?) -> Double? {
    guard let start, let end else { return nil }
    let seconds = end.timeIntervalSince(start)
    return seconds.isFinite && seconds >= 0 ? seconds : nil
  }
  // 0 valid, 1 missing start, 2 missing end, 3 both missing, 4 invalid pair.
  // Only categorical reasons leave Foundation; no absolute dates or identities.
  static func intervalState(from start: Date?, to end: Date?) -> Int {
    guard let start else { return end == nil ? 3 : 1 }
    guard let end else { return 2 }
    return interval(from: start, to: end) == nil ? 4 : 0
  }
  // Preserve unavailable sentinels instead of presenting them as measured zero.
  static func reportedByteCount(_ value: Int64) -> Any {
    value >= 0 ? value as Any : NSNull()
  }
  func metrics(_ metrics: URLSessionTaskMetrics, task: URLSessionTask) {
    if let connections {
      let transactions: [[String: Any]] = metrics.transactionMetrics.prefix(32).enumerated().map { index, t in
        let fields = (t.localAddress == nil ? 0 : 1) | (t.localPort == nil ? 0 : 2)
          | (t.remoteAddress == nil ? 0 : 4) | (t.remotePort == nil ? 0 : 8)
        let token = YlHlsProxyConnectionCapture.token(key: connections.key,
          localAddress: t.localAddress, localPort: t.localPort,
          remoteAddress: t.remoteAddress, remotePort: t.remotePort)
        return ["index": index, "connectionToken": token.map { $0 as Any } ?? NSNull(),
          "endpointFields": fields, "proxyConnection": t.isProxyConnection, "responsePresent": t.response != nil]
      }
      // Delegate metrics arrive before task completion; capture drain therefore
      // covers this sidecar delivery as well as the main request observer.
      connections.observer(["version": 3, "proxyID": proxyID, "requestID": requestID,
        "foundationTaskID": YlHlsProxyConnectionCapture.taskIdentity(task.description).map { $0 as Any } ?? NSNull(),
        "correlationID": correlationID, "transactions": transactions])
    }
    func duration(_ start: Date?, _ end: Date?) -> Any {
      Self.interval(from: start, to: end).map { $0 as Any } ?? NSNull()
    }
    let transactions: [[String: Any]] = metrics.transactionMetrics.prefix(32).map { t in
      let protocolCode: Int
      switch t.networkProtocolName {
      case "http/1.0", "http/1.1": protocolCode = 1
      case "h2": protocolCode = 2
      case "h3": protocolCode = 3
      default: protocolCode = 0
      }
      let states = ["fetchSeconds": Self.intervalState(from: t.fetchStartDate, to: t.responseEndDate),
        "fetchToRequestSeconds": Self.intervalState(from: t.fetchStartDate, to: t.requestStartDate),
        "dnsSeconds": Self.intervalState(from: t.domainLookupStartDate, to: t.domainLookupEndDate),
        "connectSeconds": Self.intervalState(from: t.connectStartDate, to: t.connectEndDate),
        "tlsSeconds": Self.intervalState(from: t.secureConnectionStartDate, to: t.secureConnectionEndDate),
        "requestSeconds": Self.intervalState(from: t.requestStartDate, to: t.requestEndDate),
        "responseWaitSeconds": Self.intervalState(from: t.requestEndDate, to: t.responseStartDate),
        "responseSeconds": Self.intervalState(from: t.responseStartDate, to: t.responseEndDate)]
      let transportBytes: [String: Any] = [
        "requestHeaders": Self.reportedByteCount(t.countOfRequestHeaderBytesSent),
        "requestBody": Self.reportedByteCount(t.countOfRequestBodyBytesSent),
        "responseHeaders": Self.reportedByteCount(t.countOfResponseHeaderBytesReceived),
        "responseBody": Self.reportedByteCount(t.countOfResponseBodyBytesReceived)]
      return ["transportBytes": transportBytes, "durationStates": states, "fetchSeconds": duration(t.fetchStartDate, t.responseEndDate),
        "fetchToRequestSeconds": duration(t.fetchStartDate, t.requestStartDate),
        "dnsSeconds": duration(t.domainLookupStartDate, t.domainLookupEndDate),
        "connectSeconds": duration(t.connectStartDate, t.connectEndDate),
        "tlsSeconds": duration(t.secureConnectionStartDate, t.secureConnectionEndDate),
        "requestSeconds": duration(t.requestStartDate, t.requestEndDate),
        "responseWaitSeconds": duration(t.requestEndDate, t.responseStartDate),
        "responseSeconds": duration(t.responseStartDate, t.responseEndDate),
        "reused": t.isReusedConnection ? 1 : 0, "protocolCode": protocolCode,
        "fetchType": t.resourceFetchType.rawValue]
    }
    update(allowAfterDownstream: true) { v, _ in
      v["metrics"] = ["version": 3, "taskSeconds": duration(metrics.taskInterval.start, metrics.taskInterval.end),
        "transactionCount": metrics.transactionMetrics.count, "redirectCount": metrics.redirectCount,
        "truncated": metrics.transactionMetrics.count > 32 ? 1 : 0, "transactions": transactions]
    }
  }
  func point(_ name: String) { update { $0[name] = $1 } }
  func response(status: Int, serverID: Int?) {
    update { v, now in
      v["response"] = now; v["httpStatus"] = Double(status)
      if let serverID, serverID > 0 && serverID <= 10000 { v["serverRequestID"] = Double(serverID) }
    }
  }
  func body(bytes: Int) {
    update { v, now in
      if v["firstBody"] == nil { v["firstBody"] = now }
      v["lastBody"] = now
      v["bodyBytes"] = (v["bodyBytes"] as? Double ?? 0) + Double(bytes)
      v["bodyCallbacks"] = (v["bodyCallbacks"] as? Double ?? 0) + 1
    }
  }
  func enqueue() -> Double {
    let now = ProcessInfo.processInfo.systemUptime
    update { v, _ in
      if v["firstSend"] == nil { v["firstSend"] = now }
      v["lastSend"] = now; v["sendCount"] = (v["sendCount"] as? Double ?? 0) + 1
    }
    return now
  }
  func sent(started: Double?, bytes: Int, failed: Bool) {
    update { v, now in
      v["lastSendComplete"] = now
      v["sendCompletions"] = (v["sendCompletions"] as? Double ?? 0) + 1
      v["sendFailures"] = (v["sendFailures"] as? Double ?? 0) + (failed ? 1 : 0)
      if !failed { v["sentBodyBytes"] = (v["sentBodyBytes"] as? Double ?? 0) + Double(bytes) }
      if let started {
        let wait = max(0, now - started)
        v["sendWaitSum"] = (v["sendWaitSum"] as? Double ?? 0) + wait
        v["sendWaitMax"] = max(v["sendWaitMax"] as? Double ?? 0, wait)
      }
    }
  }
  func attachTask() {
    lock.withLock { if !sealed && !downstreamFinished { taskPending = true } }
  }
  private func completedRow() -> [String: Any]? {
    guard !sealed && downstreamFinished && !taskPending else { return nil }
    sealed = true; values["terminal"] = ProcessInfo.processInfo.systemUptime
    return values
  }
  func taskCompleted(outcome: Int) {
    let row = lock.withLock { () -> [String: Any]? in
      guard !sealed && taskPending else { return nil }
      taskPending = false
      values["taskComplete"] = ProcessInfo.processInfo.systemUptime
      values["taskOutcome"] = outcome
      return completedRow()
    }
    if let row { observer(row) }
  }
  // First transport termination wins: 0 non-cancel, 1 proxy invalidated,
  // 2 incomplete-request EOF, 3 downstream error, 4 other local close.
  // v7 sources: 0 no recorded cancellation error, 1 state.failed, 2 request receive,
  // 3 admitted-request monitor receive. This is the first recorded terminal
  // callback, not proof of the underlying peer's intent or physical ordering.
  func finish(outcome: Int, cancelCause: Int = 4, cancelSource: Int = 0, error: NWError? = nil) {
    let deliver = prepareFinish(outcome: outcome, cancelCause: cancelCause,
      cancelSource: cancelSource, error: error)
    deliver?()
  }
  // Fix the terminal fact while the caller still owns its lifecycle lock.
  // Delivery can re-enter the proxy and must happen after that lock is released.
  func prepareFinish(outcome: Int, cancelCause: Int = 4, cancelSource: Int = 0,
    error: NWError? = nil) -> (() -> Void)? {
    let row = lock.withLock { () -> [String: Any]? in
      guard !sealed && !downstreamFinished else { return nil }
      downstreamFinished = true
      values["downstreamTerminal"] = ProcessInfo.processInfo.systemUptime
      values["outcome"] = Double(outcome)
      values["cancelCause"] = outcome == 1 ? cancelCause : 0
      if values["version"] as? Int == 7 {
        let recordsError = outcome == 1 && cancelCause == 3
        var domain = 0, code = 0
        if recordsError {
          switch error {
          case .posix(let value): domain = 1; code = Int(value.rawValue)
          case .dns(let value): domain = 2; code = Int(value)
          case .tls(let value): domain = 3; code = Int(value)
          default: domain = 4
          }
        }
        values["cancelSource"] = recordsError ? cancelSource : 0
        values["cancelErrorDomain"] = domain
        values["cancelErrorCode"] = code
      }
      return completedRow()
    }
    guard let row else { return nil }
    return { self.observer(row) }
  }
}
#endif

#if DEBUG
/// Registration and stop share a lock. A sealed trace remains pending until its
/// observer has returned, so the test writer cannot close before the last append.
final class YlHlsProxyRequestCapture {
  private let lock = NSLock()
  private let pending = DispatchGroup()
  private var active = true
  let observer: ([String: Any]) -> Void
  private let connections: YlHlsProxyConnectionCapture?
  init(observer: @escaping ([String: Any]) -> Void, connections: YlHlsProxyConnectionCapture? = nil) {
    self.observer = observer; self.connections = connections
  }
  func makeTrace(proxyID: String, requestID: Int, resourceToken: String? = nil, didDeliver: @escaping () -> Void = {}) -> YlHlsProxyRequestTrace? {
    lock.withLock {
      guard active else { return nil }
      pending.enter()
      return YlHlsProxyRequestTrace(proxyID: proxyID, requestID: requestID, resourceToken: resourceToken, connections: connections) { [self] row in
        defer { didDeliver(); pending.leave() }
        observer(row)
      }
    }
  }
  func stop() { lock.withLock { active = false } }
  func wait(timeout: TimeInterval) -> Bool { pending.wait(timeout: .now() + timeout) == .success }
}
#endif

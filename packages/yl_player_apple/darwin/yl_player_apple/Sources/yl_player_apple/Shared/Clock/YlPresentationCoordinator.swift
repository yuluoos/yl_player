import yl_player_media_core
import CoreMedia
import CoreVideo
import QuartzCore
import Foundation

protocol YlPresentationScheduling: AnyObject {
  var lateFrameDropCount: Int { get }
  var pendingPTS: [Int64] { get }
  var bufferedDurationUs: Int64 { get }
  func configureBounded(_ plan: YlBoundedBufferPlan?)
  func setRate(_ rate: Double)
  func setPaused(_ paused: Bool)
  func enqueue(_ frame: YlFrameEnvelope) -> Bool
  func nextFrame(upTo positionUs: Int64, catchUpTo currentUs: Int64?, generation: UInt64, willDequeue: () -> Void) -> YlFrameEnvelope?
  func frame(at positionUs: Int64, generation: UInt64) -> YlFrameEnvelope?
  func flush(generation: UInt64)
  func dispose()
}
extension YlPresentationScheduling {
  var bufferedDurationUs: Int64 { 0 }
  func nextFrame(upTo positionUs: Int64, catchUpTo currentUs: Int64?, generation: UInt64, willDequeue: () -> Void) -> YlFrameEnvelope? { nil }
  func configureBounded(_ plan: YlBoundedBufferPlan?) {}
  func setRate(_ rate: Double) {}
}
extension YlFrameScheduler: YlPresentationScheduling {}

protocol YlPresentationOutput: AnyObject {
  func acceptsPresentationFrame(generation: UInt64) -> Bool
  var presentationGeneration: UInt64 { get }
  func didAcceptPresentationFrame(generation: UInt64)
  func didPublishFirstPresentationFrame()
  func presentationDidTick(atHostTimeUs: Int64)
  var allowsBoundedPresentation: Bool { get }
  func emitPresentationDelta()
}

final class YlPostSeekGate {
  private let lock = NSLock()
  private var minimumVideoPtsUs: Int64?
  private var minimumAudioPtsUs: Int64?

  func reset(targetUs: Int64?) {
    lock.withLock {
      minimumVideoPtsUs = targetUs
      minimumAudioPtsUs = targetUs
    }
  }

  func acceptsVideo(ptsUs: Int64) -> Bool {
    lock.withLock {
      guard let minimumVideoPtsUs else { return true }
      guard ptsUs >= minimumVideoPtsUs else { return false }
      self.minimumVideoPtsUs = nil
      return true
    }
  }

  var audioTargetUs: Int64? { lock.withLock { minimumAudioPtsUs } }

  func acceptsAudio(ptsUs: Int64) -> Bool {
    lock.withLock {
      guard let minimumAudioPtsUs else { return true }
      guard ptsUs >= minimumAudioPtsUs else { return false }
      self.minimumAudioPtsUs = nil
      return true
    }
  }
}

/// Owns scheduling, display pacing, clock and texture publication. The immutable
/// frame generation is checked against the session both before enqueue and publish.
final class YlPresentationCoordinator: YlAudioTimeline {
  private let services: YlPlatformServices
  private let stateLock: NSLock
  private let openStartedAt: CFTimeInterval
  private let positionEventIntervalMs: Int64
  weak var output: (any YlPresentationOutput)?
  private let frameScheduler: any YlPresentationScheduling
  private let postSeekGate = YlPostSeekGate()
  private var mediaClock: YlMediaClock!
  private var displayLink: (any YlDisplayDriving)?
  private var currentFrameReservation: YlManagedBufferLedger.Token?
  private var currentPixelBuffer: CVPixelBuffer?
  private var firstFrameSent = false
  private let firstNoticeLock = NSLock()
  private var firstNoticeFrame: YlVideoFrame?
  private var firstNoticeEpoch: UInt64 = 0
  private var firstNoticeGeneration: UInt64?
  private var firstNoticeComplete = false
  private var firstNoticeDisposed = false
  private var firstFrameDurationMs: Int64?
  private var lastStateEmitAt = CFTimeInterval(0)
  private let timedLock = NSLock()
  private var timedCandidateEnabled = false
  private var timedDiagnosticsEnabled = false
  private var timedRequiresAudioAnchor = false
  private var timedAudioReady = false
  private var timedGeneration: UInt64 = 0
  private var timedEpoch: UInt64 = 0
  private var timedSelected = false
  private var timedNoticeScheduled = false
  private var timedPump: YlTimedVideoPump?

  var timedVideoStatistics: YlTimedVideoStatistics? {
    timedLock.withLock { timedPump }?.statistics
  }
  var hasPendingTimedPresentation: Bool {
    timedLock.withLock { timedPump }?.hasPendingPresentation ?? false
  }
  private var usesTimedPresentation: Bool { timedLock.withLock { timedSelected } }
  func configureTimedCandidate(enabled: Bool, requiresAudioAnchor: Bool, diagnosticsEnabled: Bool = false) {
    timedLock.withLock {
      timedCandidateEnabled = enabled && (services.textureOutput as? YlTimedVideoOutput)?.supportsTimedVideo == true
      timedDiagnosticsEnabled = diagnosticsEnabled
      timedRequiresAudioAnchor = requiresAudioAnchor
      timedAudioReady = !requiresAudioAnchor
    }
  }
  private func markTimedAudioReady() {
    timedLock.withLock { timedAudioReady = true }
    requestTimedStart()
  }
  private func requestTimedStart() {
    guard timedLock.withLock({ timedCandidateEnabled && timedAudioReady && timedPump == nil }) else { return }
    // Endpoint creation is main-thread work. A submitted-audio callback can
    // hold the session lock, which ensureTimedPresentation consults again.
    DispatchQueue.main.async { [weak self] in self?.ensureTimedPresentation() }
  }
  private func synchronizeTimedPresentation() {
    timedLock.withLock { timedPump }?.synchronize()
  }
  private func stopTimedPresentation(clearOutput: Bool = true) {
    let old = timedLock.withLock { () -> YlTimedVideoPump? in
      let old = timedPump; timedPump = nil; timedSelected = false; timedEpoch &+= 1; timedNoticeScheduled = false
      return old
    }
    guard let old else { return }
    old.stop {}
    if clearOutput { services.textureOutput.clear() }
  }
  private func ensureTimedPresentation() {
    let state = timedLock.withLock { (timedCandidateEnabled, timedAudioReady, timedGeneration, timedPump) }
    guard state.0, state.1, let output, output.acceptsPresentationFrame(generation: state.2) else { return }
    if let pump = state.3, !pump.isStopped { return }
    if state.3 != nil { stopTimedPresentation(clearOutput: false) }
    let snapshot = mediaClock.presentationSnapshot(atHostTimeUs: Self.hostTimeUs())
    // Arm the worker while the first audio sample is pending. It can only
    // submit once the clock supplies a playing snapshot and a submission horizon.
    guard snapshot.playing || snapshot.waitingForClock else { return }
    guard let endpoint = (services.textureOutput as? YlTimedVideoOutput)?.makeTimedVideoEndpoint(),
          !endpoint.isRetired else { return }
    let epoch = timedLock.withLock { () -> UInt64 in timedEpoch &+= 1; return timedEpoch }
    let generation = state.2 // Do not capture the tuple's retired pump in the new callback.
    let pump = YlTimedVideoPump(scheduler: frameScheduler, endpoint: endpoint,
      clockSnapshot: { [mediaClock] in mediaClock!.presentationSnapshot(atHostTimeUs: Self.hostTimeUs()) },
      generation: generation, onSubmitted: { [weak self] in self?.timedFrameSubmitted(generation: generation, epoch: epoch) },
      collectDiagnostics: timedLock.withLock { timedDiagnosticsEnabled })
    timedLock.withLock { timedPump = pump; timedSelected = true }
    pump.synchronize()
  }
  private func timedFrameSubmitted(generation: UInt64, epoch: UInt64) {
    let schedule = timedLock.withLock { () -> Bool in
      guard timedEpoch == epoch, !timedNoticeScheduled else { return false }
      timedNoticeScheduled = true; return true
    }
    guard schedule else { return }
    DispatchQueue.main.async { [weak self] in
      guard let self, self.timedLock.withLock({ self.timedEpoch == epoch }), !self.firstFrameSent,
            let output = self.output, output.acceptsPresentationFrame(generation: generation) else { return }
      self.firstFrameSent = true
      self.completeFirstFrameNotice()
      self.firstFrameDurationMs = Int64((CACurrentMediaTime() - self.openStartedAt) * 1_000)
      output.didPublishFirstPresentationFrame()
    }
  }

  var textureId: Int64 { services.textureOutput.textureId }
  init(services: YlPlatformServices, lock: NSLock, openedAt: CFTimeInterval,
       positionEventIntervalMs: Int64, scheduler: any YlPresentationScheduling = YlFrameScheduler()) {
    self.frameScheduler = scheduler
    self.services = services
    self.stateLock = lock
    self.openStartedAt = openedAt
    self.positionEventIntervalMs = positionEventIntervalMs
  }

  var hasDisplay: Bool { displayLink != nil }
  var firstFrameDuration: Int64? { firstFrameDurationMs }
  var lateFrameDropCount: Int { frameScheduler.lateFrameDropCount }
  var bufferedDurationUs: Int64 { frameScheduler.bufferedDurationUs }
  func configureBounded(_ plan: YlBoundedBufferPlan?) { frameScheduler.configureBounded(plan) }
  var pendingFrames: [Int64] { frameScheduler.pendingPTS }
  func configureClock(_ provided: YlMediaClock?, audioTime: @escaping () -> YlRenderedAudioTime?) {
    mediaClock = provided ?? YlMediaClock(audioTime: audioTime)
  }
  @discardableResult
  func configureIsolatedAudioClock(generation: UInt64,
                                  read: @escaping (UInt64) -> YlAudioClockObservation) -> Bool {
    guard timedLock.withLock({ timedCandidateEnabled && timedRequiresAudioAnchor }) else { return false }
    mediaClock.enableIsolatedAudioClock(read: read, generation: generation)
    return true
  }
  func invalidateAudioClock() { mediaClock.invalidateIsolatedAudioClock(); synchronizeTimedPresentation() }
  func setAudioClockGeneration(_ generation: UInt64) { mediaClock.setAudioClockGeneration(generation) }
  func stopAudioClock() { mediaClock.stopIsolatedAudioClock() }
  var isolatedAudioClockStatistics: YlIsolatedAudioClockStatistics? { mediaClock.isolatedAudioClockStatistics }
  func anchorAudio(ptsUs: Int64, sampleTime: Int64) {
    mediaClock.anchorAudio(ptsUs: ptsUs, sampleTime: sampleTime); markTimedAudioReady()
  }
  func anchorSubmittedAudio(ptsUs: Int64, sampleTime: Int64) {
    mediaClock.anchorSubmittedAudio(ptsUs: ptsUs, sampleTime: sampleTime)
    markTimedAudioReady()
  }
  func position(atHostTimeUs time: Int64) -> Int64 { mediaClock.position(atHostTimeUs: time) }
  func pauseFrameEnqueues() { frameScheduler.setPaused(true) }
  func play(atHostTimeUs time: Int64) {
    mediaClock.play(atHostTimeUs: time)
    frameScheduler.setPaused(false)
    requestTimedStart()
    synchronizeTimedPresentation()
  }
  func pause(atHostTimeUs time: Int64) { mediaClock.pause(atHostTimeUs: time); synchronizeTimedPresentation() }
  func seek(to time: Int64) { mediaClock.seek(to: time) }
  func setRate(_ rate: Double, atHostTimeUs time: Int64) {
    frameScheduler.setRate(rate)
    mediaClock.setRate(rate, atHostTimeUs: time)
    synchronizeTimedPresentation()
  }
  func suppressFramesBefore(_ time: Int64?) { postSeekGate.reset(targetUs: time) }
  var audioTargetUs: Int64? { postSeekGate.audioTargetUs }
  func acceptsAudio(ptsUs: Int64) -> Bool { postSeekGate.acceptsAudio(ptsUs: ptsUs) }
  func flushFrames(generation: UInt64) {
    clearFirstFrameNotice(generation: generation)
    stopTimedPresentation()
    timedLock.withLock { timedGeneration = generation; timedAudioReady = !timedRequiresAudioAnchor }
    frameScheduler.flush(generation: generation)
  }
  func disposeFrames() {
    clearFirstFrameNotice(disposed: true)
    stopAudioClock(); stopTimedPresentation(); frameScheduler.dispose()
  }
  func clearFrame() { currentPixelBuffer = nil }
  func clearFrameAndTexture() { currentPixelBuffer = nil; clearOutput(); currentFrameReservation = nil }
  func setDisplayPaused(_ paused: Bool) { displayLink?.isPaused = paused }
  func retireDisplay() { invalidateAudioClock(); displayLink?.invalidate(); displayLink = nil; stopTimedPresentation() }
  func resetMilestones() {
    firstFrameDurationMs = nil; firstFrameSent = false
    firstNoticeLock.withLock { firstNoticeComplete = false }
  }

  func clearOutput() { stopTimedPresentation(clearOutput: false); services.textureOutput.clear(); currentFrameReservation = nil }

  func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    stateLock.lock()
    let buffer = currentPixelBuffer
    stateLock.unlock()
    return buffer.map(Unmanaged.passRetained)
  }

  func receive(_ frame: YlVideoFrame) {
    guard let output, output.acceptsPresentationFrame(generation: frame.generation),
          postSeekGate.acceptsVideo(ptsUs: frame.ptsUs) else { return }
    let timedAtAdmission = usesTimedPresentation
    let accepted = frameScheduler.enqueue(YlFrameEnvelope(
      reservation: frame.reservation,
      payload: frame.pixelBuffer,
      ptsUs: frame.ptsUs == .min ? 0 : frame.ptsUs,
      durationUs: frame.durationUs,
      keyframe: frame.keyframe,
      generation: frame.generation
    ))
    guard accepted else { return }
    output.didAcceptPresentationFrame(generation: frame.generation)
    synchronizeTimedPresentation()
    // Timed publication already has a coalesced, metadata-only notice. Do not
    // retain its decoded frame in a legacy UI closure while main is unavailable.
    // Keep the admission decision if the endpoint retires during enqueue.
    guard !timedAtAdmission, !usesTimedPresentation else { return }
    enqueueFirstFrameNotice(frame)
  }

  // The main queue owns only a weak coordinator and an epoch. Payload ownership
  // stays here so retirement can release it without waiting for main to drain.
  private func enqueueFirstFrameNotice(_ frame: YlVideoFrame) {
    let epoch: UInt64? = firstNoticeLock.withLock {
      guard !firstNoticeDisposed, !firstNoticeComplete, firstNoticeFrame == nil,
            firstNoticeGeneration == nil || firstNoticeGeneration == frame.generation else { return nil }
      firstNoticeFrame = frame
      return firstNoticeEpoch
    }
    guard let epoch else { return }
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      let frame = self.firstNoticeLock.withLock { () -> YlVideoFrame? in
        guard !self.firstNoticeDisposed, self.firstNoticeEpoch == epoch else { return nil }
        let frame = self.firstNoticeFrame; self.firstNoticeFrame = nil
        return frame
      }
      guard let frame, !self.firstFrameSent, !self.usesTimedPresentation,
            let output = self.output, output.acceptsPresentationFrame(generation: frame.generation)
      else { return }
      self.present(frame.pixelBuffer, reservation: frame.reservation)
      self.firstFrameSent = true
      self.completeFirstFrameNotice()
      self.firstFrameDurationMs = Int64(
        (CACurrentMediaTime() - self.openStartedAt) * 1_000
      )
      output.didPublishFirstPresentationFrame()
    }
  }

  private func clearFirstFrameNotice(generation: UInt64? = nil, disposed: Bool = false) {
    let retired = firstNoticeLock.withLock { () -> YlVideoFrame? in
      firstNoticeEpoch &+= 1
      if let generation { firstNoticeGeneration = generation }
      firstNoticeDisposed = firstNoticeDisposed || disposed
      let frame = firstNoticeFrame; firstNoticeFrame = nil
      return frame
    }
    withExtendedLifetime(retired) {}
  }

  private func completeFirstFrameNotice() {
    let retired = firstNoticeLock.withLock { () -> YlVideoFrame? in
      firstNoticeComplete = true; firstNoticeEpoch &+= 1
      let frame = firstNoticeFrame; firstNoticeFrame = nil
      return frame
    }
    withExtendedLifetime(retired) {}
  }

  private func displayLinkTick() {
    ensureTimedPresentation()
    let now = Self.hostTimeUs()
    let position = mediaClock.position(atHostTimeUs: now)
    guard let output else { return }
    let currentGeneration = output.presentationGeneration
    if !usesTimedPresentation, output.allowsBoundedPresentation, let frame = frameScheduler.frame(at: position, generation: currentGeneration) {
      frame.reservation?.endQueuedTiming()
      let pixelBuffer = unsafeBitCast(frame.payload, to: CVPixelBuffer.self)
      present(pixelBuffer, reservation: frame.reservation)
    }
    output.presentationDidTick(atHostTimeUs: now)
    let wallNow = CACurrentMediaTime()
    if wallNow - lastStateEmitAt >= Double(positionEventIntervalMs) / 1_000 {
      lastStateEmitAt = wallNow
      output.emitPresentationDelta()
    }
  }

  private func present(_ pixelBuffer: CVPixelBuffer, reservation: YlManagedBufferLedger.Token?) {
    stateLock.lock()
    // The initial-frame notice and the first display tick may select the same
    // retained immutable image. Publish it once, whichever route arrives first.
    guard currentPixelBuffer !== pixelBuffer else { stateLock.unlock(); return }
    let old = currentFrameReservation
    currentPixelBuffer = pixelBuffer; currentFrameReservation = reservation
    stateLock.unlock()
    if textureId >= 0 {
      ylPublishVideoFrame(pixelBuffer, retaining: reservation, to: services.textureOutput)
    }
    withExtendedLifetime(old) {}
  }

  func installDisplayLink(paused: Bool) {
    guard displayLink == nil else {
      displayLink?.isPaused = paused
      return
    }
    let link = services.makeDisplayDriver { [weak self] in self?.displayLinkTick() }
    link.isPaused = paused
    displayLink = link
  }

  static func hostTimeUs() -> Int64 {
    Int64(CACurrentMediaTime() * 1_000_000)
  }

}

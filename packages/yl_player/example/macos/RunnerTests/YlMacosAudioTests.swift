@testable import yl_player_media_core
@testable import yl_player_apple
import AppKit
import Accelerate
import AVFoundation
import AVFAudio
import CoreAudio
import Foundation
import Darwin
import MachO
import VideoToolbox
import XCTest
import YlFFmpegBridge

final class YlMacosAudioTests: XCTestCase {
  @MainActor
  func testProfile8MenuRequiresOptInAndSurvivesReinstall() throws {
    let suite = "test.profile8." + UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let command = YlProfile8PlaybackMenu(defaults: defaults)
    let menu = NSMenu()
    command.install(in: menu, title: "HDR")
    command.install(in: menu, title: "HDR")
    XCTAssertEqual(menu.numberOfItems, 1)
    let item = try XCTUnwrap(menu.items.first)
    XCTAssertEqual(item.state, .off)
    command.toggle(item)
    let fresh = NSMenu()
    command.install(in: fresh, title: "HDR")
    let other = try XCTUnwrap(fresh.items.first)
    XCTAssertEqual(other.state, .on)
    command.toggle(other)
    XCTAssertFalse(defaults.bool(forKey: YlHDRVideoPolicy.baseLayerPreference))
  }

  func testLegacyPresentationAvoidsTimePitchRenderAhead() throws {
    let output = TestAudioOutput(), renderer = try clockRenderer(output)
    defer { renderer.dispose() }
    output.renderedAudioTime = .init(sampleTime: 9600, sampleRate: 48000, hostTimeUs: 1_150_000)
    output.outputClock = .init(sampleTime: 2400, sampleRate: 48000, hostTimeUs: 1_000_000)
    XCTAssertEqual(renderer.renderedAudioTime(atHostTimeUs: 1_000_000)?.sampleTime, 1_050_000)
    XCTAssertEqual(renderer.renderedAudioTime(atHostTimeUs: 1_020_000)?.sampleTime, 1_070_000)
  }

  func testLegacyPresentationClockDiscountsRenderAhead() throws {
    let output = TestAudioOutput(), renderer = try clockRenderer(output)
    defer { renderer.dispose() }
    XCTAssertFalse(renderer.usesSubmissionAnchor)
    // The HAL rendered a quantum 50 ms ahead of the current display tick.
    output.renderedAudioTime = .init(sampleTime: 3840, sampleRate: 48000, hostTimeUs: 1_050_000)
    XCTAssertEqual(renderer.renderedAudioTime(atHostTimeUs: 1_000_000)?.sampleTime, 1_030_000)
    XCTAssertEqual(renderer.renderedAudioTime(atHostTimeUs: 1_050_000)?.sampleTime, 1_080_000)
    XCTAssertEqual(renderer.renderedAudioTime(atHostTimeUs: 1_095_000)?.sampleTime, 1_125_000)
  }

  @MainActor
  func testHTTPVideoFollowsAudioWithoutDisplayTicksAndResumesAfterSeek() async throws {
    guard #available(macOS 14, *) else { throw XCTSkip("Native timed video requires macOS 14") }
    let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("assets/test_media/format_matrix/continuous-avc-aac.mkv")
    let server = try ReactivationMediaServer(data: Data(contentsOf: fixture),
      requiredHeaders: ["X-Playback": "test"], onRequest: { _ in Thread.sleep(forTimeInterval: 0.06) })
    defer { server.close() }
    let prepared = try YlPreparedFallback(source: .init(uri: server.url.absoluteString,
      kind: .network, formatHint: .matroska, headers: ["X-Playback": "test"]), requireHardwareProbe: true)
    let views = YlMacosVideoViewFactory()
    let native = YlMacosTextureOutput(textures: ApplePublicationRegistry(), nativeViews: views)
    let view = views.create(withViewIdentifier: 945, arguments: ["textureId": NSNumber(value: native.textureId)])
    let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 320, height: 180),
      styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = view
    window.orderFront(nil)
    defer { window.close() }
    let owner = YlAppleTextureOwner(output: native, onFrame: { _ in })
    defer { owner.dispose() }
    let lease = owner.makeLease(identity: .init(sessionId: "network-clock", loadRequestId: "range"))
    owner.commit(lease)
    let clock = YlMediaClock()
    var display: AppleClockDisplay?
    var errors: [String] = []
    let session = try YlManagedPlaybackSession(playerId: 945,
      services: YlPlatformServices(platform: .macos, textureOutput: native, makeDisplayDriver: { tick in
        let driver = AppleClockDisplay(onTick: tick)
        display = driver
        return driver
      }).borrowing(lease),
      configuration: .init(map: ["audioPolicy": "appManaged"]), prepared: prepared, generation: 1,
      mediaClock: clock, emit: { if case let .failure(error) = $0.event { errors.append(error.code) } })
    defer { session.dispose() }
    session.setVolume(0)
    try session.activate()
    try session.play()
    XCTAssertNotNil(session.isolatedAudioClockStatistics)
    func hasSynchronizedOutput(after minimumUs: Int64) -> Bool {
      guard let layer = view.layer?.sublayers?.compactMap({ $0 as? AVSampleBufferDisplayLayer }).last,
            let timebase = layer.controlTimebase, CMTimebaseGetRate(timebase) > 0 else { return false }
      let videoUs = CMTimeGetSeconds(CMTimebaseGetTime(timebase)) * 1_000_000
      let audioUs = clock.position(atHostTimeUs: YlPresentationCoordinator.hostTimeUs())
      return audioUs > minimumUs && abs(videoUs - Double(audioUs)) < 50_000
    }
    try await AppleHostCharacterizations.waitFor({ (session.timedVideoStatistics?.submitted ?? 0) >= 6 }, timeout: 5)
    let driver = try XCTUnwrap(display)
    driver.isPaused = true
    let before = try XCTUnwrap(session.timedVideoStatistics).submitted
    try await Task.sleep(nanoseconds: 500_000_000)
    XCTAssertGreaterThan(try XCTUnwrap(session.timedVideoStatistics).submitted, before + 3)
    XCTAssertTrue(driver.isPaused)
    XCTAssertTrue(hasSynchronizedOutput(after: 400_000))
    try session.pause()
    try session.seek(toMs: 2000, cancellationToken: nil)
    try session.play()
    try await AppleHostCharacterizations.waitFor({
      (session.timedVideoStatistics?.submitted ?? 0) >= 4 && hasSynchronizedOutput(after: 2_100_000)
    }, timeout: 5)
    XCTAssertTrue(errors.isEmpty)
  }

  @MainActor
  func testPausedFirstFrameIsSubmittedOnceAcrossImmediateNoticeAndDisplayTick() async throws {
    final class Texture: YlTextureOutput {
      let textureId: Int64 = 1
      var submissions = 0
      func publish(_ pixelBuffer: CVPixelBuffer?) { submissions += 1 }
      func resize(width: Int, height: Int) {}
      func clear() {}
      func dispose() {}
    }
    final class Display: YlDisplayDriving {
      var isPaused = false
      func invalidate() {}
    }
    final class Events: YlPresentationOutput {
      let ready: XCTestExpectation
      init(_ ready: XCTestExpectation) { self.ready = ready }
      let presentationGeneration: UInt64 = 1
      let allowsBoundedPresentation = true
      func acceptsPresentationFrame(generation: UInt64) -> Bool { generation == 1 }
      func didAcceptPresentationFrame(generation: UInt64) {}
      func didPublishFirstPresentationFrame() { ready.fulfill() }
      func presentationDidTick(atHostTimeUs: Int64) {}
      func emitPresentationDelta() {}
    }
    for tickFirst in [false, true] {
      let texture = Texture()
      var tick: (() -> Void)!
      let ready = expectation(description: "first frame, tickFirst=\(tickFirst)")
      let events = Events(ready)
      let coordinator = YlPresentationCoordinator(services: .init(platform: .macos,
        textureOutput: texture, makeDisplayDriver: { tick = $0; return Display() }),
        lock: NSLock(), openedAt: CACurrentMediaTime(), positionEventIntervalMs: 200)
      coordinator.output = events
      coordinator.configureClock(nil, audioTime: { nil })
      coordinator.flushFrames(generation: 1)
      coordinator.installDisplayLink(paused: false)
      var pixel: CVPixelBuffer?
      XCTAssertEqual(CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_32BGRA, nil, &pixel), kCVReturnSuccess)
      coordinator.receive(.init(pixelBuffer: try XCTUnwrap(pixel), ptsUs: 0, durationUs: 41667,
        keyframe: true, generation: 1, ownershipToken: nil))
      if tickFirst { tick() }
      await fulfillment(of: [ready], timeout: 1)
      tick()
      XCTAssertEqual(texture.submissions, 1, "Same paused frame must not be submitted by both publication routes")
      XCTAssertTrue(coordinator.pendingFrames.isEmpty)
      var nextPixel: CVPixelBuffer?
      XCTAssertEqual(CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_32BGRA, nil, &nextPixel), kCVReturnSuccess)
      let next = try XCTUnwrap(nextPixel)
      coordinator.receive(.init(pixelBuffer: next, ptsUs: 41667, durationUs: 41667,
        keyframe: true, generation: 1, ownershipToken: nil))
      coordinator.seek(to: 41667); tick()
      XCTAssertEqual(texture.submissions, 2, "A new decoded image must still publish")
      coordinator.clearFrameAndTexture()
      coordinator.receive(.init(pixelBuffer: next, ptsUs: 83334, durationUs: 41667,
        keyframe: true, generation: 1, ownershipToken: nil))
      coordinator.seek(to: 83334); tick()
      XCTAssertEqual(texture.submissions, 3, "Clearing the output must allow the retained image to publish again")
      coordinator.disposeFrames(); coordinator.retireDisplay()
    }
  }


  @MainActor
  func testTraceGateRejectsAnotherProcessAndRun() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    for receipt in [["pid": -1, "token": "this-run"], ["pid": Int(ProcessInfo.processInfo.processIdentifier), "token": "other-run"]] as [[String: Any]] {
      var value = receipt
      value["recordingStartedUptime"] = ProcessInfo.processInfo.systemUptime
      try JSONSerialization.data(withJSONObject: value).write(to: directory.appendingPathComponent("trace-started.json"), options: .atomic)
      do {
        try await awaitTimedTraceGate(directory: directory, token: "this-run", timeout: 0.05, quietPeriod: 0.01)
        XCTFail("Playback must not pass a mismatched trace receipt")
      } catch { }
    }
  }

  @MainActor
  func testTraceGateRequiresNotificationAndWritesSettledReceipt() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    do {
      try await awaitTimedTraceGate(directory: directory, token: "this-run", timeout: 0.03, quietPeriod: 0.01)
      XCTFail("No notification must time out")
    } catch { }
    let started = ProcessInfo.processInfo.systemUptime
    let receipt: [String: Any] = ["pid": ProcessInfo.processInfo.processIdentifier, "token": "this-run", "recordingStartedUptime": started]
    try JSONSerialization.data(withJSONObject: receipt).write(to: directory.appendingPathComponent("trace-started.json"), options: .atomic)
    try await awaitTimedTraceGate(directory: directory, token: "this-run", timeout: 1, quietPeriod: 0.03)
    let settled = try JSONSerialization.jsonObject(with: Data(contentsOf: directory.appendingPathComponent("trace-settled.json"))) as! [String: Any]
    XCTAssertEqual(settled["token"] as? String, "this-run")
    XCTAssertGreaterThanOrEqual(try XCTUnwrap(settled["settledUptime"] as? Double) - started, 0.03)
    XCTAssertGreaterThanOrEqual(settled["stableSamples"] as? Int ?? 0, 3)
    try Data("recorder stopped".utf8).write(to: directory.appendingPathComponent("trace-aborted.json"), options: .atomic)
    do {
      try await awaitTimedTraceGate(directory: directory, token: "this-run", timeout: 1, quietPeriod: 0.03)
      XCTFail("An aborted recorder must revoke playback even with a valid start receipt")
    } catch { }

  }

  @MainActor
  private func awaitTimedTraceGate(directory: URL, token: String, timeout: TimeInterval = 90,
                                  quietPeriod: TimeInterval = 2) async throws {
    let pid = Int(ProcessInfo.processInfo.processIdentifier)
    let requested = ProcessInfo.processInfo.systemUptime
    func save(_ value: [String: Any], _ name: String) throws {
      try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        .write(to: directory.appendingPathComponent(name), options: .atomic)
    }
    func failure(_ message: String) -> NSError {
      NSError(domain: "YLTimedTraceGate", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
    guard !token.isEmpty else { throw failure("Missing trace run identity") }
    try save(["pid": pid, "token": token, "requestedUptime": requested], "trace-request.json")
    let deadline = requested + timeout
    var notificationTime: TimeInterval?
    var stableSince = requested, last = requested, stableMaxGap = 0.0
    var maximumGap = 0.0, stableSamples = 0, resets = 0
    while true {
      let now = ProcessInfo.processInfo.systemUptime
      guard now < deadline else { throw failure("Trace notification/settling timed out before playback") }
      guard !FileManager.default.fileExists(atPath: directory.appendingPathComponent("trace-aborted.json").path) else {
        throw failure("Recorder stopped before playback; trace gate revoked")
      }
      if notificationTime == nil {
        let path = directory.appendingPathComponent("trace-started.json")
        if FileManager.default.fileExists(atPath: path.path) {
          let record = try JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any]
          guard record?["pid"] as? Int == pid, record?["token"] as? String == token,
                let started = record?["recordingStartedUptime"] as? Double,
                started.isFinite, started >= 0, started <= now else {
            throw failure("Trace notification belongs to another process/run or has an invalid timestamp")
          }
          notificationTime = started; stableSince = now; last = now
        }
      } else {
        let gap = now - last
        maximumGap = max(maximumGap, gap)
        if gap > 0.025 { stableSince = now; stableMaxGap = 0; stableSamples = 0; resets += 1 }
        else { stableSamples += 1; stableMaxGap = max(stableMaxGap, gap) }
        last = now
        if now - stableSince >= quietPeriod && stableSamples >= 3 {
          try save(["pid": pid, "token": token, "recordingStartedUptime": notificationTime!,
            "settledUptime": now, "stableSeconds": now - stableSince,
            "stableSamples": stableSamples, "stableMaxGapSeconds": stableMaxGap,
            "maximumGapSeconds": maximumGap, "settlingResets": resets], "trace-settled.json")
          return
        }
      }
      // Yield main instead of blocking it; a common process stop resets settling.
      try await Task.sleep(nanoseconds: 10_000_000)
    }
  }

  func testTimestampedAudioUsesSignedHostDelta() {
    func sample(_ rate: Double = 1, lower: Int64 = 1_000_000, upper: Int64 = 1_100_000) -> YlAudioClockSample {
      .init(generation: 1, positionUs: 1_020_000, hostTimeUs: 1_020_000,
        lowerBoundUs: lower, upperBoundUs: upper, rate: rate)
    }
    XCTAssertEqual(sample().position(atHostTimeUs: 1_000_000), 1_000_000)
    XCTAssertEqual(sample().position(atHostTimeUs: 1_040_000), 1_040_000)
    XCTAssertEqual(sample(2).position(atHostTimeUs: 1_040_000), 1_060_000)
    XCTAssertEqual(sample().position(atHostTimeUs: .max), 1_100_000)
    XCTAssertEqual(sample().position(atHostTimeUs: .min), 1_000_000)
    XCTAssertNil(sample(.nan).position(atHostTimeUs: 0))
    XCTAssertNil(sample(.infinity).position(atHostTimeUs: 0))
    XCTAssertNil(sample(lower: 2, upper: 1).position(atHostTimeUs: 0))
  }

  private func clockRenderer(_ output: TestAudioOutput) throws -> YlAudioRenderer {
    let renderer = YlAudioRenderer(converter: TestAudioConverter(), output: output)
    try renderer.configure(stream: .init(codec: .aac, sampleRate: 48000, channelCount: 2,
      magicCookie: Data(), generation: 1))
    _ = try renderer.enqueue(packet: .init(data: Data([1]), ptsUs: 1_000_000,
      durationUs: 250_000, generation: 1))
    try renderer.play()
    return renderer
  }

  func testContinuousCandidateSubmissionDoesNotCompeteWithFreshClockSampler() throws {
    for isolated in [false, true] {
      let output = TestAudioOutput(), renderer = try clockRenderer(output)
      defer { renderer.dispose() }
      if isolated { renderer.onClockControlBegin = {} }
      let host = Int64(ProcessInfo.processInfo.systemUptime * 1_000_000) + 20_000
      output.rawClock = .init(sampleTime: 960, sampleRate: 48_000, hostTimeUs: host)
      guard case let .running(sample) = renderer.clockObservation(expectedGeneration: 1) else {
        return XCTFail("Expected the real renderer's timestamped observation")
      }
      XCTAssertEqual(sample.positionUs, 1_020_000)
      var reads = 0
      output.clockRead = { reads += 1; return output.rawClock }
      XCTAssertEqual(try renderer.enqueue(packet: .init(data: Data([1]), ptsUs: 1_250_000,
        durationUs: 250_000, generation: 1)), .scheduled)
      XCTAssertEqual(reads, isolated ? 0 : 1,
        "Continuous candidate append must not start a second native read beside its fresh sampler")
      XCTAssertEqual(renderer.scheduledDurationUs, 500_000)
      output.clockRead = nil
      guard case let .running(after) = renderer.clockObservation(expectedGeneration: 1) else {
        return XCTFail("Appending must preserve the native media/host anchor")
      }
      XCTAssertEqual(after.positionUs, 1_020_000)
      XCTAssertEqual(after.hostTimeUs, host)
      XCTAssertEqual(after.upperBoundUs, 1_500_000)
    }
  }

  func testSubmissionReadsNativeClockAfterExpiryDrainOrControlChange() throws {
    for boundary in ["expired", "drained", "rate", "pause", "reset"] {
      let output = TestAudioOutput(), renderer = try clockRenderer(output)
      defer { renderer.dispose() }
      renderer.onClockControlBegin = {}
      let now = Int64(ProcessInfo.processInfo.systemUptime * 1_000_000)
      output.rawClock = .init(sampleTime: boundary == "drained" ? 12_000 : 960,
        sampleRate: 48_000, hostTimeUs: now - (boundary == "expired" ? 200_000 : 20_000))
      guard case .running = renderer.clockObservation(expectedGeneration: 1) else {
        return XCTFail("Expected an observation before the boundary")
      }
      if boundary == "rate" { renderer.setRate(2) }
      if boundary == "pause" { renderer.pause(); try renderer.play() }
      if boundary == "reset" { renderer.reset(generation: 2) }
      var reads = 0
      output.clockRead = { reads += 1; return output.rawClock }
      XCTAssertEqual(try renderer.enqueue(packet: .init(data: Data([1]), ptsUs: 1_250_000,
        durationUs: 250_000, generation: boundary == "reset" ? 2 : 1)), .scheduled)
      XCTAssertEqual(reads, 1, "\(boundary) must obtain the actual native position before re-anchoring")
      output.clockRead = nil
    }
  }

  func testSilenceSamplerCannotAdvanceAnotherGenerationOrPause() throws {
    let output = TestAudioOutput(), renderer = try clockRenderer(output)
    defer { renderer.dispose() }
    output.completeNextBuffer()
    renderer.advanceSilence(through: 3_000_000, atHostTimeUs: 1_000_000, expectedGeneration: 1)
    renderer.advanceSilence(through: 3_000_000, atHostTimeUs: 2_000_000, expectedGeneration: 2)
    guard case let .silence(stale) = renderer.clockObservation(expectedGeneration: 1) else {
      return XCTFail("Expected a bounded silence observation")
    }
    XCTAssertEqual(stale.positionUs, 1_250_000)
    XCTAssertEqual(stale.hostTimeUs, 1_000_000, "A stale sampler must not replace the gap's host anchor")
    renderer.advanceSilence(through: 3_000_000, atHostTimeUs: 2_000_000, expectedGeneration: 1)
    guard case let .silence(current) = renderer.clockObservation(expectedGeneration: 1) else {
      return XCTFail("Expected current generation to advance")
    }
    XCTAssertEqual(current.positionUs, 2_250_000)
    renderer.pause()
    renderer.advanceSilence(through: 3_000_000, atHostTimeUs: 3_000_000, expectedGeneration: 1)
    XCTAssertEqual(renderer.clockObservation(expectedGeneration: 1), .paused(positionUs: 2_250_000))
  }

  func testAudioObservationDistinguishesWaitingPausedAndEnded() throws {
    let output = TestAudioOutput(), renderer = try clockRenderer(output)
    defer { renderer.dispose() }
    XCTAssertEqual(renderer.clockObservation(expectedGeneration: 1), .waiting)
    output.renderedAudioTime = .init(sampleTime: 960, sampleRate: 48000, hostTimeUs: 1_020_000)
    guard case let .running(sample) = renderer.clockObservation(expectedGeneration: 1) else { return XCTFail("Expected timestamped running observation") }
    XCTAssertEqual(sample.positionUs, 1_020_000); XCTAssertEqual(sample.hostTimeUs, 1_020_000)
    XCTAssertEqual(sample.lowerBoundUs, 1_000_000); XCTAssertEqual(sample.upperBoundUs, 1_250_000)
    // The device timestamp can lead the host read while its node has already
    // rendered past the submitted tail. Project the pair before bounding it.
    output.renderedAudioTime = .init(sampleTime: 14_400, sampleRate: 48_000, hostTimeUs: 1_300_000)
    guard case let .running(tail) = renderer.clockObservation(expectedGeneration: 1) else {
      return XCTFail("Expected a native timestamp while the playback callback is pending")
    }
    XCTAssertEqual(tail.position(atHostTimeUs: 1_237_812), 1_237_812)
    XCTAssertEqual(tail.position(atHostTimeUs: 1_260_000), 1_250_000)
    XCTAssertTrue(renderer.hasPendingPlayback)
    output.renderedAudioTime = .init(sampleTime: 960, sampleRate: 48000)
    XCTAssertEqual(renderer.clockObservation(expectedGeneration: 1), .invalid)
    renderer.pause()
    guard case .paused = renderer.clockObservation(expectedGeneration: 1) else { return XCTFail("Expected paused") }
    try renderer.play(); renderer.finishInput()
    XCTAssertNotEqual(renderer.clockObservation(expectedGeneration: 1), .ended(positionUs: 1_250_000, hostTimeUs: 0))
    output.completeNextBuffer()
    guard case let .ended(position, _) = renderer.clockObservation(expectedGeneration: 1) else { return XCTFail("Expected ended only after playback completion") }
    XCTAssertEqual(position, 1_250_000)
  }

  func testTimestampedObservationMayPrecedeCompletedBufferPosition() throws {
    let output = TestAudioOutput(), renderer = try clockRenderer(output)
    defer { renderer.dispose() }
    _ = try renderer.enqueue(packet: .init(data: Data([2]), ptsUs: 1_250_000,
      durationUs: 250_000, generation: 1))
    output.completeNextBuffer() // Completion reports 1.250s at a later instant.
    // A valid native observation at 1.240s is not a rollback of that callback.
    // Preserve its media/host pair; never clamp it to the callback's 1.250s.
    output.renderedAudioTime = .init(sampleTime: 11_520, sampleRate: 48_000, hostTimeUs: 1_240_000)
    guard case let .running(sample) = renderer.clockObservation(expectedGeneration: 1) else {
      return XCTFail("A stable timestamped sample must not be rejected against a later completion position")
    }
    XCTAssertEqual(sample.positionUs, 1_240_000)
    XCTAssertEqual(sample.hostTimeUs, 1_240_000)
    XCTAssertEqual(sample.position(atHostTimeUs: 1_260_000), 1_260_000)
    XCTAssertEqual(sample.lowerBoundUs, 1_000_000)
    XCTAssertEqual(sample.upperBoundUs, 1_500_000)
  }

  func testAudioObservationRejectsReadAcrossReset() throws {
    try checkClockReadRace(reset: true)
  }

  func testAudioObservationDoesNotPairOldRawWithNewPlayedPosition() throws {
    try checkClockReadRace(reset: false)
  }

  private func checkClockReadRace(reset: Bool) throws {
    let output = TestAudioOutput(), renderer = try clockRenderer(output)
    defer { renderer.dispose() }
    let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
    output.clockRead = { entered.signal(); _ = release.wait(timeout: .now() + 2)
      return .init(sampleTime: 960, sampleRate: 48000, hostTimeUs: 1_020_000) }
    let finished = expectation(description: "stale clock read finishes")
    DispatchQueue.global().async {
      let observation = renderer.clockObservation(expectedGeneration: 1)
      if reset { XCTAssertEqual(observation, .invalid) }
      else if case let .running(sample) = observation {
        XCTAssertEqual(sample.positionUs, 1_020_000, "Never pair the old raw host with the callback's new position")
        XCTAssertEqual(sample.hostTimeUs, 1_020_000)
        XCTAssertEqual(sample.lowerBoundUs, 1_000_000)
        XCTAssertEqual(sample.upperBoundUs, 1_250_000)
      } else { XCTFail("A completion that preserves the mapping must not invalidate its native pair") }
      finished.fulfill()
    }
    XCTAssertEqual(entered.wait(timeout: .now() + 1), .success)
    if reset { renderer.reset(generation: 2) } else { output.completeNextBuffer() }
    release.signal()
    wait(for: [finished], timeout: 3)
  }

  func testAudioObservationKeepsCapturedBoundAcrossAppend() throws {
    let output = TestAudioOutput(), renderer = try clockRenderer(output)
    defer { renderer.dispose() }
    let raw = YlRenderedAudioTime(sampleTime: 960, sampleRate: 48_000, hostTimeUs: 1_020_000)
    output.rawClock = raw
    output.clockRead = {
      output.clockRead = nil
      do {
        let result = try renderer.enqueue(packet: .init(data: Data([2]), ptsUs: 1_250_000,
          durationUs: 250_000, generation: 1))
        XCTAssertEqual(result, .scheduled)
      } catch { XCTFail("Unexpected append failure: \(error)") }
      return raw
    }
    guard case let .running(sample) = renderer.clockObservation(expectedGeneration: 1) else {
      return XCTFail("Appending within the same mapping must preserve the native observation")
    }
    XCTAssertEqual(sample.positionUs, 1_020_000)
    XCTAssertEqual(sample.hostTimeUs, 1_020_000)
    XCTAssertEqual(sample.lowerBoundUs, 1_000_000)
    XCTAssertEqual(sample.upperBoundUs, 1_250_000, "Do not combine a captured pair with a later expanded bound")
    XCTAssertEqual(sample.position(atHostTimeUs: 2_000_000), 1_250_000)
    // Exhaustion plus refill creates a new mapping, which must still fence the read.
    output.clockRead = {
      output.clockRead = nil
      output.completeNextBuffer(); output.completeNextBuffer()
      do {
        let result = try renderer.enqueue(packet: .init(data: Data([3]), ptsUs: 2_000_000,
          durationUs: 250_000, generation: 1))
        XCTAssertEqual(result, .scheduled)
      } catch { XCTFail("Unexpected refill failure: \(error)") }
      return raw
    }
    XCTAssertEqual(renderer.clockObservation(expectedGeneration: 1), .invalid)
  }

  func testNativeControlRevokesBeforeBlockingClockReadAndDeviceInvalidation() throws {
    let output = TestAudioOutput(), renderer = try clockRenderer(output)
    let lock = NSLock(); var revoked = 0
    renderer.onClockControlBegin = { lock.withLock { revoked += 1 } }
    let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
    output.clockRead = {
      XCTAssertGreaterThan(lock.withLock { revoked }, 0)
      entered.signal(); _ = release.wait(timeout: .now() + 2); return nil
    }
    let paused = expectation(description: "native pause returns")
    DispatchQueue.global().async { renderer.pause(); paused.fulfill() }
    XCTAssertEqual(entered.wait(timeout: .now() + 1), .success)
    XCTAssertEqual(lock.withLock { revoked }, 1)
    release.signal(); wait(for: [paused], timeout: 3)
    output.clockRead = nil
    renderer.setRate(2); XCTAssertEqual(lock.withLock { revoked }, 2)
    output.clockInvalidation?()
    XCTAssertEqual(lock.withLock { revoked }, 3)
    XCTAssertEqual(renderer.clockObservation(expectedGeneration: 1), .invalid)
    renderer.dispose()
  }

  private final class ClockOwnerFactory: YlAudioRendererMaking {
    var failNext = false
    func makeRenderer(bufferBudget: YlFallbackBufferBudget) -> YlAudioRenderer {
      let output = TestAudioOutput(); output.failConfigure = failNext; failNext = false
      return YlAudioRenderer(bufferBudget: bufferBudget, converter: TestAudioConverter(), output: output)
    }
  }

  func testUninstalledAudioCandidatesCannotRevokeInstalledClock() throws {
    let factory = ClockOwnerFactory(), sessionLock = NSLock()
    let pipeline = YlAudioPipeline(bufferBudget: try .make(configuration: .init(map: [:])),
      lock: sessionLock, generation: 1, factory: factory)
    let clock = YlMediaClock()
    clock.enableIsolatedAudioClock(read: { generation in
      let host = Int64(ProcessInfo.processInfo.systemUptime * 1_000_000)
      return .running(.init(generation: generation, positionUs: host, hostTimeUs: host,
        lowerBoundUs: 0, upperBoundUs: .max, rate: 1))
    }, generation: 1)
    defer { clock.stopIsolatedAudioClock(); pipeline.discardRenderer() }
    pipeline.beforeClockControl = { clock.invalidateIsolatedAudioClock() }
    pipeline.initializeRenderer()
    var stream = YLFStreamInfo(); stream.codec = Int32(YLFCodecAAC); stream.sample_rate = 48000; stream.channel_count = 2
    try pipeline.configureInitial(stream: stream, cookies: [:])
    func resume() {
      clock.play(atHostTimeUs: Int64(ProcessInfo.processInfo.systemUptime * 1_000_000))
      let deadline = Date().addingTimeInterval(1)
      while !clock.presentationSnapshot(atHostTimeUs: Int64(ProcessInfo.processInfo.systemUptime * 1_000_000)).playing && Date() < deadline { Thread.sleep(forTimeInterval: 0.001) }
    }
    func assertStillPlaying() {
      let now = Int64(ProcessInfo.processInfo.systemUptime * 1_000_000)
      XCTAssertTrue(clock.presentationSnapshot(atHostTimeUs: now).playing)
      let first = clock.position(atHostTimeUs: now)
      Thread.sleep(forTimeInterval: 0.02)
      XCTAssertGreaterThan(clock.position(atHostTimeUs: Int64(ProcessInfo.processInfo.systemUptime * 1_000_000)), first)
    }
    resume()
    factory.failNext = true
    XCTAssertThrowsError(try pipeline.prepareTrack(stream: stream, generation: 2, cookies: [:]))
    assertStillPlaying() // Configuration failure never reached installation/rollback.
    let candidate = try pipeline.prepareTrack(stream: stream, generation: 2, cookies: [:])
    resume() // Cancellation rollback restores the installed owner before deferred candidate disposal.
    candidate.dispose()
    assertStillPlaying()
    let replacement = try pipeline.prepareTrack(stream: stream, generation: 2, cookies: [:])
    let retired = pipeline.install(replacement)
    resume(); retired?.dispose(); assertStillPlaying()
    // Session-controlled methods may already own sessionLock. Callback must not reacquire it.
    try sessionLock.withLock { try pipeline.playInstalled() }
    XCTAssertFalse(clock.presentationSnapshot(atHostTimeUs: Int64(ProcessInfo.processInfo.systemUptime * 1_000_000)).playing)
  }

  private func terminalContext(
    enabled: Bool = true, platform: YlApplePlatform = .macos,
    eligibleFiniteSource: Bool = true, hasBoundedPlan: Bool = false,
    codec: YlAudioCodec = .aac, sampleRate: Double = 48000,
    channels: Int = 2, rate: Float = 1
  ) -> YlAudioCompletionContext {
    .init(enabled: enabled, platform: platform,
      eligibleFiniteSource: eligibleFiniteSource, hasBoundedPlan: hasBoundedPlan,
      codec: codec, sampleRate: sampleRate, channels: channels, rate: rate)
  }

  func testTerminalPolicyRequiresExplicitEligibleContext() {
    XCTAssertEqual(YlAudioCompletionPolicy.select(terminalContext()), .terminalCandidate)
    XCTAssertEqual(YlAudioCompletionPolicy.select(terminalContext(enabled: false)),
      .legacy(.disabled))
    XCTAssertEqual(YlAudioCompletionPolicy.select(terminalContext(platform: .ios)),
      .legacy(.platform))
    // The session derives this fact from the source recipe, duration and seekability.
    XCTAssertEqual(YlAudioCompletionPolicy.select(terminalContext(eligibleFiniteSource: false)),
      .legacy(.source))
    XCTAssertEqual(YlAudioCompletionPolicy.select(terminalContext(hasBoundedPlan: true)),
      .legacy(.bounded))
  }

  func testOpusTerminalRetiresRenderedPCMButWaitsForRealTailCompletion() throws {
    XCTAssertEqual(YlAudioCompletionPolicy.select(terminalContext(enabled: false, codec: .opus)),
      .legacy(.disabled))
    let ledger = YlManagedBufferLedger(), output = TerminalOutput()
    let renderer = YlAudioRenderer(bufferScope: try ledger.makeScope(maxBytes: nil),
      converter: YlAppleCompressedAudioConverter(), output: output)
    defer { renderer.dispose() }
    renderer.setCompletionContext(terminalContext(codec: .opus))
    let head = Data([79,112,117,115,72,101,97,100,1,2,56,1,128,187,0,0,0,0,0])
    try renderer.configure(stream: .init(codec: .opus, sampleRate: 48000, channelCount: 2,
      magicCookie: head, generation: 1))
    var lengths: [UInt32] = [], timestamps: [Int64] = []
    output.onBuffer = { buffer in
      lengths.append((buffer.payload as! AVAudioPCMBuffer).frameLength)
      timestamps.append(buffer.ptsUs)
    }
    let silence = Data([0xfc, 0xff, 0xfe])
    XCTAssertEqual(try renderer.enqueue(packet: .init(data: silence, ptsUs: -6500,
      durationUs: 20000, generation: 1, skipSamples: 312)), .buffered)
    XCTAssertTrue(lengths.isEmpty, "The first trimmed PCM remains the held tail")
    XCTAssertEqual(try renderer.enqueue(packet: .init(data: silence, ptsUs: 13500,
      durationUs: 20000, generation: 1)), .scheduled)
    renderer.finishInput()
    XCTAssertEqual(lengths, [648, 960])
    XCTAssertEqual(timestamps, [0, 13500])
    XCTAssertEqual(output.modes, [.renderedResource, .playedBack])
    guard output.callbacks.count == 2 else { return XCTFail("Expected ordinary PCM and the actual nonempty tail") }
    output.callbacks[0].resourcesReleased()
    awaitTerminal { renderer.scheduledBytes == 7680 }
    XCTAssertTrue(renderer.hasPendingPlayback, "A rendered notification cannot prove final playback")
    output.renderedAudioTime = .init(sampleTime: 480000, sampleRate: 48000)
    _ = renderer.renderedAudioTime
    XCTAssertTrue(renderer.hasPendingPlayback, "Passing the tail on the node clock is not output completion")
    output.callbacks[1].playedBack()
    awaitTerminal { !renderer.hasPendingPlayback }
    XCTAssertEqual(ledger.snapshot.currentBytes, 0)
  }

  func testTerminalPolicyRejectsUnsupportedStreamFormats() {
    for codec: YlAudioCodec in [.mp3, .dts, .ac3, .eac3, .flac, .vorbis, .unsupported] {
      XCTAssertEqual(YlAudioCompletionPolicy.select(terminalContext(codec: codec)),
        .legacy(.format), "codec: \(codec)")
    }
    for sampleRate: Double in [44100, 96000, 0, -48000, .nan, .infinity,
                              -.infinity, Double(48000).nextDown, Double(48000).nextUp] {
      XCTAssertEqual(YlAudioCompletionPolicy.select(terminalContext(sampleRate: sampleRate)),
        .legacy(.format), "sample rate: \(sampleRate)")
    }
    for channels in [0, -1, 1, 6, Int.max] {
      XCTAssertEqual(YlAudioCompletionPolicy.select(terminalContext(channels: channels)),
        .legacy(.format), "channels: \(channels)")
    }
  }

  func testTerminalPolicyRequiresExactNormalRate() {
    for rate: Float in [0, -1, 0.5, 2, 4, .nan, .infinity, -.infinity,
                       Float(1).nextDown, Float(1).nextUp] {
      XCTAssertEqual(YlAudioCompletionPolicy.select(terminalContext(rate: rate)),
        .legacy(.rate), "rate: \(rate)")
    }
  }

  func testTerminalPolicyReportsFirstExclusionDeterministically() {
    XCTAssertEqual(YlAudioCompletionPolicy.select(terminalContext(enabled: false,
      platform: .ios, eligibleFiniteSource: false, hasBoundedPlan: true,
      codec: .unsupported, rate: .nan)), .legacy(.disabled))
    XCTAssertEqual(YlAudioCompletionPolicy.select(terminalContext(platform: .ios,
      eligibleFiniteSource: false, hasBoundedPlan: true, codec: .unsupported, rate: .nan)),
      .legacy(.platform))
    XCTAssertEqual(YlAudioCompletionPolicy.select(terminalContext(eligibleFiniteSource: false,
      hasBoundedPlan: true, codec: .unsupported, rate: .nan)), .legacy(.source))
    XCTAssertEqual(YlAudioCompletionPolicy.select(terminalContext(hasBoundedPlan: true,
      codec: .unsupported, rate: .nan)), .legacy(.bounded))
    XCTAssertEqual(YlAudioCompletionPolicy.select(terminalContext(codec: .unsupported,
      rate: .nan)), .legacy(.format))
  }


  func testDefaultOutputBridgeRemainsPlayedBack() {
    for mode: YlAudioOutputCompletionMode in [.renderedResource, .playedBack] {
      let output = TestAudioOutput()
      let driver: any YlAudioOutputDriving = output
      XCTAssertFalse(driver.supportsTerminalCompletion)
      let group = YlAudioCompletionGroup()
      var released = 0
      var played = 0
      let buffer = YlScheduledAudioBuffer(payload: NSObject(), ptsUs: 0,
        durationUs: 21333, byteCount: 8192, generation: 1)
      driver.schedule(buffer, mode: mode, callbacks: group.makeCallbacks(
        releaseResources: { released += 1 }, completePlayback: { played += 1 }))
      XCTAssertEqual(released, 0)
      XCTAssertEqual(played, 0)
      let completion = output.retainedCompletion(at: 0)
      completion()
      completion()
      XCTAssertEqual(released, 1)
      XCTAssertEqual(played, 1)
    }
  }

  func testRenderedOutputNeverSendsPlayedBack() throws {
    let output = YlSystemAudioOutput()
    let driver: any YlAudioOutputDriving = output
    defer { driver.dispose() }
    XCTAssertTrue(driver.supportsTerminalCompletion)
    let converter = LifetimePCMConverter()
    try driver.configure(format: converter.format)
    driver.rate = 1
    driver.volume = 0
    let first = try XCTUnwrap(converter.convert(packet: .init(data: Data(),
      ptsUs: 0, durationUs: 21333, generation: 1)))
    let last = try XCTUnwrap(converter.convert(packet: .init(data: Data(),
      ptsUs: 21333, durationUs: 21333, generation: 1)))
    let rendered = expectation(description: "Ordinary PCM resources released")
    let lastReleased = expectation(description: "Terminal PCM resources released")
    let played = expectation(description: "Terminal PCM actually played back")
    let ordinaryPlayed = expectation(description: "Rendered notification must not complete playback")
    ordinaryPlayed.isInverted = true
    let group = YlAudioCompletionGroup()
    driver.schedule(first, mode: .renderedResource, callbacks: group.makeCallbacks(
      releaseResources: { rendered.fulfill() }, completePlayback: { ordinaryPlayed.fulfill() }))
    driver.schedule(last, mode: .playedBack, callbacks: group.makeCallbacks(
      releaseResources: { lastReleased.fulfill() }, completePlayback: { played.fulfill() }))
    try driver.play()
    wait(for: [rendered, lastReleased, played, ordinaryPlayed], timeout: 4)
  }

  func testExplicitOutputRejectionOnlyReleasesResources() throws {
    let converter = LifetimePCMConverter()
    let pcm = try XCTUnwrap(converter.convert(packet: .init(data: Data(),
      ptsUs: 0, durationUs: 21333, generation: 1)))
    let invalid = YlScheduledAudioBuffer(payload: NSObject(), ptsUs: 0,
      durationUs: 21333, byteCount: 8192, generation: 1)
    for mode: YlAudioOutputCompletionMode in [.renderedResource, .playedBack] {
      let driver: any YlAudioOutputDriving = YlSystemAudioOutput()
      defer { driver.dispose() }
      let group = YlAudioCompletionGroup()
      var released = 0
      var played = 0
      func schedule(_ buffer: YlScheduledAudioBuffer) {
        driver.schedule(buffer, mode: mode, callbacks: group.makeCallbacks(
          releaseResources: { released += 1 }, completePlayback: { played += 1 }))
      }
      schedule(pcm) // Unconfigured.
      XCTAssertEqual(released, 1)
      XCTAssertEqual(played, 0)
      try driver.configure(format: converter.format)
      schedule(invalid)
      XCTAssertEqual(released, 2)
      XCTAssertEqual(played, 0)
      driver.dispose()
      schedule(pcm)
      XCTAssertEqual(released, 3)
      XCTAssertEqual(played, 0)
    }
  }

  private final class InlineCompletionOutput: YlAudioOutputDriving {
    var volume: Float = 1
    var rate: Float = 1
    var renderedAudioTime: YlRenderedAudioTime?
    var completesOnSchedule = true
    var callbacks: [() -> Void] = []
    func configure(sampleRate: Double, channelCount: Int) throws {}
    func schedule(_ buffer: YlScheduledAudioBuffer, completion: @escaping () -> Void) {
      callbacks.append(completion)
      if completesOnSchedule { completion(); completion() }
    }
    func play() throws {}
    func pause() {}
    func reset() {
      let old = callbacks
      callbacks.removeAll()
      for callback in old { callback(); callback() }
    }
    func dispose() { reset() }
  }

  func testOutputBridgeAllowsSynchronousCompletionReentry() {
    let finished = expectation(description: "Synchronous scheduling/reset reentry finishes")
    DispatchQueue.global().async {
      let output = InlineCompletionOutput()
      let driver: any YlAudioOutputDriving = output
      let group = YlAudioCompletionGroup()
      let buffer = YlScheduledAudioBuffer(payload: NSObject(), ptsUs: 0,
        durationUs: 1, byteCount: 1, generation: 1)
      var releases = 0
      var plays = 0
      driver.schedule(buffer, mode: .renderedResource, callbacks: group.makeCallbacks(
        releaseResources: { releases += 1; driver.reset() },
        completePlayback: {
          plays += 1
          driver.schedule(buffer, mode: .playedBack, callbacks: group.makeCallbacks(
            releaseResources: { releases += 1 }, completePlayback: { plays += 1 }))
        }))
      driver.reset()
      XCTAssertEqual(releases, 2)
      XCTAssertEqual(plays, 2)
      finished.fulfill()
    }
    wait(for: [finished], timeout: 5)
  }

  func testRendererResetAcceptsSynchronousOldOutputCallbacks() throws {
    let output = InlineCompletionOutput()
    output.completesOnSchedule = false
    let ledger = YlManagedBufferLedger()
    let renderer = YlAudioRenderer(bufferScope: try ledger.makeScope(maxBytes: nil),
      converter: TestAudioConverter(), output: output)
    defer { renderer.dispose() }
    try renderer.configure(stream: .init(codec: .aac, sampleRate: 48000,
      channelCount: 2, magicCookie: Data(), generation: 1))
    XCTAssertEqual(try renderer.enqueue(packet: .init(data: Data(), ptsUs: 0,
      durationUs: 250000, generation: 1)), .scheduled)
    let old = try XCTUnwrap(output.callbacks.first)
    renderer.reset(generation: 2) // Output delivers the old callbacks inside reset.
    XCTAssertEqual(ledger.snapshot.currentBytes, 0)
    XCTAssertFalse(renderer.hasPendingPlayback)
    XCTAssertEqual(try renderer.enqueue(packet: .init(data: Data(), ptsUs: 250000,
      durationUs: 250000, generation: 2)), .scheduled)
    old(); old()
    XCTAssertEqual(ledger.snapshot.currentBytes, 1000)
    XCTAssertTrue(renderer.hasPendingPlayback)
    renderer.dispose()
    XCTAssertEqual(ledger.snapshot.currentBytes, 0)
  }


  // Single render-thread writer; read only after engine.stop() has quiesced IO.
  // The callback writes preallocated POD entries: no locks, allocation or logging.
  private final class NativeRenderTrace {
    private struct Entry {
      var observedHost: UInt64 = 0, audioHost: UInt64 = 0
      var sampleTime: Float64 = 0
      var frames: UInt32 = 0, timeFlags: UInt32 = 0, actionFlags: UInt32 = 0
    }
    private let capacity = 20_000
    private let entries: UnsafeMutablePointer<Entry>
    private var count = 0, overflow = 0
    private let node: AVAudioUnit
    private var installed = false
    private var removalStatus: OSStatus = noErr
    private let anchorBefore: UInt64, anchorAfter: UInt64, anchorUTC: TimeInterval
    private var timebase = mach_timebase_info_data_t()
    private let sampleRate: Double
    private static let notify: AURenderCallback = { raw, flags, stamp, _, frames, _ in
      let trace = Unmanaged<NativeRenderTrace>.fromOpaque(raw).takeUnretainedValue()
      if trace.count < trace.capacity {
        trace.entries[trace.count] = Entry(observedHost: mach_absolute_time(), audioHost: stamp.pointee.mHostTime,
          sampleTime: stamp.pointee.mSampleTime, frames: frames,
          timeFlags: stamp.pointee.mFlags.rawValue, actionFlags: flags.pointee.rawValue)
        trace.count += 1
      } else { trace.overflow += 1 }
      return noErr
    }
    init(node: AVAudioUnit) throws {
      self.node = node
      sampleRate = node.outputFormat(forBus: 0).sampleRate
      anchorBefore = mach_absolute_time(); anchorUTC = Date().timeIntervalSince1970; anchorAfter = mach_absolute_time()
      entries = .allocate(capacity: capacity); entries.initialize(repeating: Entry(), count: capacity)
      mach_timebase_info(&timebase)
      let status = AudioUnitAddRenderNotify(node.audioUnit, Self.notify, Unmanaged.passUnretained(self).toOpaque())
      guard status == noErr else { throw NSError(domain: "NativeRenderTrace", code: Int(status)) }
      installed = true
    }
    // Call only after stopping the engine, including on the error/defer path.
    func close() {
      guard installed else { return }
      removalStatus = AudioUnitRemoveRenderNotify(node.audioUnit, Self.notify, Unmanaged.passUnretained(self).toOpaque())
      precondition(removalStatus == noErr)
      installed = false
    }
    var snapshot: [String: Any] {
      precondition(!installed)
      let rows: [[Any]] = (0..<count).map { index in
        let e = entries[index]
        return [e.observedHost, e.audioHost, e.sampleTime.isFinite ? e.sampleTime as Any : NSNull(),
          e.frames, e.timeFlags, e.actionFlags]
      }
      return ["columns": ["observedHostTicks", "audioHostTicks", "sampleTime", "frames", "timeFlags", "actionFlags"],
        "entries": rows, "capacity": capacity, "overflow": overflow, "removeStatus": removalStatus,
        "sampleRate": sampleRate, "timebaseNumer": timebase.numer, "timebaseDenom": timebase.denom,
        "preRenderMask": AudioUnitRenderActionFlags.unitRenderAction_PreRender.rawValue,
        "postRenderMask": AudioUnitRenderActionFlags.unitRenderAction_PostRender.rawValue,
        "sampleTimeValidMask": AudioTimeStampFlags.sampleTimeValid.rawValue,
        "hostTimeValidMask": AudioTimeStampFlags.hostTimeValid.rawValue,
        "anchorBeforeTicks": anchorBefore, "anchorAfterTicks": anchorAfter, "anchorUTC": anchorUTC,
        "scope": "AVAudioUnitTimePitch pre/post render; wall elapsed, not CPU time or a HAL deadline"]
    }
    deinit { precondition(!installed); entries.deinitialize(count: capacity); entries.deallocate() }
  }

  private func attachRenderTrace(_ trace: NativeRenderTrace?, identity: [String: Any]) throws {
    guard let trace else { return }
    var row = identity; row["kind"] = "nativeRenderTrace"; row["trace"] = trace.snapshot
    let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]),
      uniformTypeIdentifier: "public.json")
    attachment.name = "native-render-trace"; attachment.lifetime = .keepAlways; add(attachment)
  }

  private final class IntegrationMarkers {
    private let diagnostics: Bool
    init(diagnostics: Bool = true) { self.diagnostics = diagnostics }
    private let lock = NSLock()
    private var expectedBlock = [Float](repeating: 0, count: 8192)
    private var frames = 0, zeros = 0, gaps = 0, errors = 0
    private var callbacks = 0, totalFrames = 0, leadingZeros = 0
    private var firstMarker: Int?, lastMarker: Int?, nextSampleTime: Int64?
    private var markerJumps = 0, timestampJumps = 0
    private var discontinuities: [[String: Int64]] = []
    private var firstTime: (sample: Int64, host: Int64, observed: Int64)?
    private var lastTime: (sample: Int64, host: Int64, observed: Int64)?
    private var previousCallbackAt: TimeInterval?, maximumCallbackGapUs: Int64 = 0
    func consume(_ pcm: AVAudioPCMBuffer, at time: AVAudioTime? = nil) {
      lock.withLock {
        guard let channel = pcm.floatChannelData?[0] else { errors += 1; return }
        let sampleTime = time?.isSampleTimeValid == true ? time?.sampleTime : nil
        let hostTime = time?.isHostTimeValid == true ? Int64(clamping: time!.hostTime) : -1
        let observedHost = diagnostics ? Int64(clamping: mach_absolute_time()) : -1
        if diagnostics {
          let now = ProcessInfo.processInfo.systemUptime
          if let previousCallbackAt { maximumCallbackGapUs = max(maximumCallbackGapUs, Int64((now - previousCallbackAt) * 1_000_000)) }
          previousCallbackAt = now
          callbacks += 1
          let stamp = (sample: sampleTime ?? -1, host: hostTime, observed: observedHost)
          if firstTime == nil { firstTime = stamp }; lastTime = stamp
          if let sampleTime, let nextSampleTime, sampleTime != nextSampleTime {
            timestampJumps += 1
            if discontinuities.count < 32 {
              discontinuities.append(["callback": Int64(callbacks), "expectedSampleTime": nextSampleTime,
                "sampleTime": sampleTime, "sampleTimeDelta": sampleTime - nextSampleTime,
                "hostTimeTicks": hostTime, "observedHostTicks": observedHost])
            }
          }
          nextSampleTime = sampleTime.map { $0 + Int64(pcm.frameLength) }
          totalFrames += Int(pcm.frameLength)
        }
        // Check the complete contiguous block with exact binary fractions.
        // A mismatch, silence or wrap still takes the sample-by-sample path,
        // preserving the original gap, absolute error and jump diagnostics.
        let count = Int(pcm.frameLength)
        let ordinal = frames % 2097152
        if count > 0, count <= expectedBlock.count, ordinal + count <= 2097152,
           lastMarker == nil || lastMarker == (ordinal + 2097151) % 2097152 {
          var first = Float(ordinal + 1) / 4194304
          var step: Float = 1 / 4194304
          let matches = expectedBlock.withUnsafeMutableBufferPointer { expected in
            vDSP_vramp(&first, &step, expected.baseAddress!, 1, vDSP_Length(count))
            return memcmp(channel, expected.baseAddress!, count * MemoryLayout<Float>.stride) == 0
          }
          if matches {
            if diagnostics {
              if firstMarker == nil { firstMarker = ordinal }
              lastMarker = ordinal + count - 1
            }
            frames += count
            gaps += zeros
            zeros = 0
            return
          }
        }
        for index in 0..<Int(pcm.frameLength) {
          let value = channel[index]
          if value == 0 { if frames > 0 { zeros += 1 } else { leadingZeros += 1 }; continue }
          // Fixtures encode exact binary fractions. Compare adjacent marker IDs
          // separately from the original absolute sequence assertion so one gap
          // does not look like hundreds of thousands of independent corruptions.
          if diagnostics {
            let scaled = Double(value) * 4194304 - 1
            if scaled.isFinite && scaled >= 0 && scaled < 2097152 {
              let marker = Int(scaled)
              if firstMarker == nil { firstMarker = marker }
              if let lastMarker, marker != (lastMarker + 1) % 2097152 {
                markerJumps += 1
                if discontinuities.count < 32 {
                  discontinuities.append(["callback": Int64(callbacks), "offset": Int64(index),
                    "sampleTime": sampleTime ?? -1, "previousMarker": Int64(lastMarker),
                    "marker": Int64(marker), "zerosBefore": Int64(zeros),
                    "hostTimeTicks": hostTime, "observedHostTicks": observedHost])
                }
              }
              lastMarker = marker
            }
          }
          let expected = Float(frames % 2097152 + 1) / 4194304
          if value != expected { errors += 1 }
          frames += 1; gaps += zeros; zeros = 0
        }
      }
    }
    var snapshot: [String: Int] { lock.withLock { ["frames": frames, "interiorZeroFrames": gaps, "errors": errors] } }
    var capture: [String: Any] { lock.withLock {
      ["callbacks": callbacks, "totalFrames": totalFrames, "leadingZeros": leadingZeros,
       "trailingZeros": zeros, "firstMarker": firstMarker as Any? ?? NSNull(),
       "lastMarker": lastMarker as Any? ?? NSNull(), "markerJumps": markerJumps,
       "timestampJumps": timestampJumps, "maximumCallbackGapUs": maximumCallbackGapUs,
       "firstCallbackTime": firstTime.map { ["sampleTime": $0.sample, "hostTimeTicks": $0.host, "observedHostTicks": $0.observed] } as Any? ?? NSNull(),
       "lastCallbackTime": lastTime.map { ["sampleTime": $0.sample, "hostTimeTicks": $0.host, "observedHostTicks": $0.observed] } as Any? ?? NSNull(),
       "discontinuities": discontinuities]
    } }
  }
  private final class IntegrationPCM: YlAudioPacketConverting {
    let pcmFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 2, interleaved: false)
    func configure(stream: YlAudioStreamConfiguration) throws {}
    func estimateOutput(for packet: YlCompressedAudioPacket) -> YlAudioBufferEstimate { .init(durationUs: 21334, byteCount: 8192) }
    func convert(packet: YlCompressedAudioPacket) throws -> YlScheduledAudioBuffer? {
      let ordinal = Int(packet.data.withUnsafeBytes { $0.loadUnaligned(as: Int64.self) })
      let pcm = AVAudioPCMBuffer(pcmFormat: pcmFormat!, frameCapacity: 1024)!
      pcm.frameLength = 1024
      let channels = pcm.floatChannelData!
      for frame in 0..<1024 {
        channels[0][frame] = Float((ordinal * 1024 + frame) % 2097152 + 1) / 4194304
      }
      channels[1].update(from: channels[0], count: 1024)
      return .init(payload: pcm, ptsUs: packet.ptsUs, durationUs: 21334, byteCount: 8192, generation: packet.generation)
    }
  }
  // Test-only, bounded scalar trace. Never retain Error/engine/buffer objects
  // or publish arbitrary NSError text, domain, userInfo or source strings.
  private final class AudioFailureProbe {
    private let lock = NSLock()
    private var total = 0
    private var counts: [String: Int] = [:]
    private var events: [[String: Any]] = []
    func record(_ kind: String, error: Error? = nil) {
      lock.withLock {
        total += 1; counts[kind, default: 0] += 1
        var event: [String: Any] = ["sequence": total, "kind": kind,
          "uptime": ProcessInfo.processInfo.systemUptime]
        if let error {
          if kind == "rendererFailure" || kind == "startupFailure" {
            let native = error as? NativePlayerError
            let messages = [
              "The native audio output configuration changed; playback must be rebuilt.": "configurationChanged",
              "The native audio engine could not start.": "startFailed"]
            let reason = native?.code == "render.audio_engine_failed" ? messages[native?.message ?? ""] : nil
            event["code"] = native?.code == "render.audio_engine_failed" ? "render.audio_engine_failed" : "platform.failure"
            event["reason"] = reason ?? "unclassified"
            event["message"] = reason == nil ? "Playback operation failed." : native!.message
            event["diagnostic"] = YlAppleSafeDiagnostics.diagnostic(error)
          } else {
            let native = error as NSError
            event["nativeDomain"] = [NSOSStatusErrorDomain, NSCocoaErrorDomain, "AVFoundationErrorDomain"].contains(native.domain) ? native.domain : "other"
            event["nativeCode"] = native.code
          }
        }
        if events.count == 32 { events.removeFirst() }
        events.append(event)
      }
    }
    var snapshot: [String: Any] { lock.withLock { ["total": total, "counts": counts, "events": events] } }
  }
  private func startObservedPlayback(probe: AudioFailureProbe, start: () throws -> Void,
                                     cleanup: () -> Void, observe: (String) throws -> Void) throws {
    do { try start() }
    catch {
      probe.record("startupFailure", error: error)
      do { try observe("startupFailure") }
      catch { cleanup(); throw error }
      cleanup()
      try observe("disposed")
      throw error
    }
  }

  private final class NaturalEOFProbe {
    private let lock = NSLock()
    let hold: Bool
    private var pending: (() -> Void)?
    private var nativeTimes: [Double] = []
    private var forwardedTimes: [Double] = []
    init(hold: Bool) { self.hold = hold }
    func receive(_ callback: @escaping () -> Void) {
      let retained = lock.withLock { () -> Bool in
        if nativeTimes.count < 2 { nativeTimes.append(ProcessInfo.processInfo.systemUptime) }
        if hold && pending == nil && forwardedTimes.isEmpty { pending = callback; return true }
        if forwardedTimes.count < 2 { forwardedTimes.append(ProcessInfo.processInfo.systemUptime) }
        return false
      }
      if !retained { callback() }
    }
    func release() -> (() -> Void)? {
      let callback = lock.withLock { () -> (() -> Void)? in
        guard let callback = pending else { return nil }
        pending = nil; forwardedTimes.append(ProcessInfo.processInfo.systemUptime)
        return callback
      }
      callback?()
      return callback
    }
    var snapshot: [String: Any] { lock.withLock {
      ["nativePlayedTimes": nativeTimes, "forwardedPlayedTimes": forwardedTimes, "held": pending != nil]
    } }
    var hasHeldCallback: Bool { lock.withLock { pending != nil } }
  }

  // Keep the actual node read made by the display tick. A second AVAudioPlayerNode
  // read could already refer to another render quantum.
  private final class DecodedTickTrace {
    private var cadenceEntry: Int64?, entry: Int64?, previousExit: Int64?
    private var readUs: Int64?, raw: YlRenderedAudioTime?
    private var recent: [[String: Int64]] = [], largestJump: [[String: Int64]] = []
    private var firstDrop: [[String: Int64]] = []
    private var maximumExcessUs: Int64 = 0, maximumNodeExcessUs: Int64 = 0
    private var largestNodeJump: [[String: Int64]] = []
    private var ticks = 0
    private var now: Int64 { Int64(ProcessInfo.processInfo.systemUptime * 1_000_000) }

    func cadence(_ action: () -> Void) {
      cadenceEntry = now
      defer { cadenceEntry = nil }
      action()
    }
    func tick(_ action: () -> Void) {
      entry = now; raw = nil; readUs = nil
      defer { previousExit = now; entry = nil }
      action()
    }
    func read(_ value: YlRenderedAudioTime?) {
      guard Thread.isMainThread, entry != nil else { return }
      raw = value; readUs = now
    }
    func selected(position: Int64, pts: Int64?, drops: Int) {
      guard let entry else { return }
      var row: [String: Int64] = ["entryUs": entry, "selectionUs": now,
        "positionUs": position, "drops": Int64(drops)]
      row["cadenceUs"] = cadenceEntry; row["previousExitUs"] = previousExit
      row["selectedPTS"] = pts; row["readUs"] = readUs
      row["nodeSample"] = raw?.sampleTime; row["nodeHostUs"] = raw?.hostTimeUs
      if let raw, raw.sampleRate > 0 {
        row["nodeUs"] = Int64(Double(raw.sampleTime) * 1_000_000 / raw.sampleRate)
      }
      let prior = recent.last
      recent.append(row)
      if recent.count > 6 { recent.removeFirst() }
      ticks += 1
      if let prior, let previous = prior["positionUs"], let start = prior["entryUs"] {
        let excess = position - previous - (entry - start)
        if excess > maximumExcessUs { maximumExcessUs = excess; largestJump = recent }
        if let node = row["nodeUs"], let previousNode = prior["nodeUs"] {
          let rawExcess = node - previousNode - (entry - start)
          if rawExcess > maximumNodeExcessUs { maximumNodeExcessUs = rawExcess; largestNodeJump = recent }
        }
        if Int64(drops) > prior["drops", default: 0], firstDrop.isEmpty { firstDrop = recent }
      }
    }
    var snapshot: [String: Any] {
      ["ticks": ticks, "recent": recent, "maximumExcessUs": maximumExcessUs,
       "largestJump": largestJump, "firstDrop": firstDrop,
       "maximumNodeExcessUs": maximumNodeExcessUs, "largestNodeJump": largestNodeJump]
    }
  }

  private final class IntegrationOutput: YlAudioOutputDriving {
    let system: YlSystemAudioOutput
    let wrapsCallbacks: Bool
    var onSubmit: ((YlScheduledAudioBuffer) -> Void)?
    var onSubmissionMode: ((YlAudioOutputCompletionMode) -> Void)?
    // Bounded test-only capture for replaying one retired generation callback.
    var captureNextPlayedCompletion = false
    var capturedPlayedCompletion: (() -> Void)?
    private let lock = NSLock()
    private var counts = ["renderedSubmissions": 0, "playedSubmissions": 0, "renderedCallbacks": 0, "playedCallbacks": 0]
    var snapshot: [String: Int] { lock.withLock { counts } }
    let supportsTerminalCompletion = true
    private let failureProbe: AudioFailureProbe?
    var invalidateOnPlay = false
    var eofProbe: NaturalEOFProbe?
    init(engine: AVAudioEngine, failureProbe: AudioFailureProbe? = nil, wrapsCallbacks: Bool = true) {
      self.wrapsCallbacks = wrapsCallbacks
      self.failureProbe = failureProbe; system = YlSystemAudioOutput(engine: engine)
    }
    var volume: Float { get { system.volume } set { system.volume = newValue } }
    var rate: Float { get { system.rate } set { system.rate = newValue } }
    var tickTrace: DecodedTickTrace?
    var renderedAudioTime: YlRenderedAudioTime? {
      let value = system.renderedAudioTime
      tickTrace?.read(value)
      return value
    }
    func setInvalidationHandler(_ handler: (() -> Void)?) {
      guard let handler else { system.setInvalidationHandler(nil); return }
      let probe = failureProbe
      system.setInvalidationHandler { [weak probe] in
        probe?.record("configurationInvalidated"); handler()
      }
    }
    func configure(sampleRate: Double, channelCount: Int) throws { try system.configure(sampleRate: sampleRate, channelCount: channelCount) }
    func configure(format: AVAudioFormat) throws { try system.configure(format: format) }
    func schedule(_ buffer: YlScheduledAudioBuffer, completion: @escaping () -> Void) {
      onSubmit?(buffer)
      onSubmissionMode?(.playedBack)
      if captureNextPlayedCompletion {
        captureNextPlayedCompletion = false; capturedPlayedCompletion = completion
      }
      lock.withLock { counts["playedSubmissions", default: 0] += 1 }
      if !wrapsCallbacks { system.schedule(buffer, completion: completion); return }
      system.schedule(buffer) { [weak self] in
        self?.lock.withLock { self?.counts["playedCallbacks", default: 0] += 1 }; completion()
      }
    }
    func schedule(_ buffer: YlScheduledAudioBuffer, mode: YlAudioOutputCompletionMode, callbacks: YlAudioOutputCallbacks) {
      onSubmit?(buffer)
      onSubmissionMode?(mode)
      if captureNextPlayedCompletion && mode == .playedBack {
        captureNextPlayedCompletion = false
        capturedPlayedCompletion = { callbacks.resourcesReleased(); callbacks.playedBack() }
      }
      lock.withLock { counts[mode == .renderedResource ? "renderedSubmissions" : "playedSubmissions", default: 0] += 1 }
      if !wrapsCallbacks { system.schedule(buffer, mode: mode, callbacks: callbacks); return }
      system.schedule(buffer, mode: mode, callbacks: .init(resourcesReleased: { [weak self] in
        self?.lock.withLock { self?.counts["renderedCallbacks", default: 0] += 1 }; callbacks.resourcesReleased()
      }, playedBack: { [weak self] in
        self?.lock.withLock { self?.counts["playedCallbacks", default: 0] += 1 }
        if let probe = self?.eofProbe { probe.receive(callbacks.playedBack) } else { callbacks.playedBack() }
      }))
    }
    func play() throws {
      failureProbe?.record("playAttempt")
      if invalidateOnPlay { system.dispose() }
      do { try system.play(); failureProbe?.record("playSucceeded") }
      catch { failureProbe?.record("playFailed", error: error); throw error }
    }
    func pause() { system.pause() }
    func reset() { system.reset() }
    func dispose() { failureProbe?.record("disposed"); system.dispose() }
  }

  private final class DecodedAudioFactory: YlAudioRendererMaking {
    let engine = AVAudioEngine()
    let failureProbe = AudioFailureProbe()
    let wrapsCallbacks: Bool
    init(wrapsCallbacks: Bool = true) { self.wrapsCallbacks = wrapsCallbacks }
    lazy var output = IntegrationOutput(engine: engine, failureProbe: failureProbe, wrapsCallbacks: wrapsCallbacks)
    private let lock = NSLock()
    private var prefix: [[String: Any]] = []
    var submittedPrefix: [[String: Any]] { lock.withLock { prefix } }
    var renderers: [YlAudioRenderer] = []
    func makeRenderer(bufferBudget: YlFallbackBufferBudget) -> YlAudioRenderer {
      engine.mainMixerNode.outputVolume = 0
      output.onSubmit = { [weak self] buffer in
        guard let self, let pcm = buffer.payload as? AVAudioPCMBuffer else { return }
        self.lock.withLock {
          if self.prefix.count < 3 {
            self.prefix.append(["ptsUs": buffer.ptsUs, "durationUs": buffer.durationUs,
              "frames": Int(pcm.frameLength), "sampleRate": pcm.format.sampleRate,
              "channels": Int(pcm.format.channelCount), "float32": pcm.format.commonFormat == .pcmFormatFloat32,
              "interleaved": pcm.format.isInterleaved])
          }
        }
      }
      let renderer = YlAudioRenderer(bufferBudget: bufferBudget, output: output)
      renderers.append(renderer)
      return renderer
    }
    var nativePlaying: Bool { engine.attachedNodes.compactMap { $0 as? AVAudioPlayerNode }.contains { $0.isPlaying } }
  }
  private final class DecodedScheduler: YlPresentationScheduling {
    let actual = YlFrameScheduler(collectDropDiagnostics: true)
    var tickTrace: DecodedTickTrace?
    var videoFrames = 0, orderErrors = 0
    var awaitingPublish = false
    var selectedUptime: Double = 0
    var maxLagUs: Int64 = 0, positionUs: Int64 = 0, videoPTS: Int64 = -1
    var lateFrameDropCount: Int { actual.lateFrameDropCount }
    func setPaused(_ paused: Bool) { actual.setPaused(paused) }
    var dropDiagnostics: [String: Any] {
      let snapshot = actual.dropDiagnostics
      return ["total": snapshot.total, "waitingEnqueues": snapshot.waitingEnqueues, "counts": Dictionary(uniqueKeysWithValues: YlFrameDropReason.allCases.map { ($0.rawValue, snapshot.counts[$0] ?? 0) }),
        "events": snapshot.events.map { event -> [String: Any] in
          ["reason": event.reason.rawValue, "count": event.count, "total": event.total,
           "uptime": event.uptime, "generation": event.generation, "firstPTS": event.firstPTS,
           "lastPTS": event.lastPTS, "queueCount": event.queueCount,
           "positionUs": event.positionUs as Any? ?? NSNull(), "selectedPTS": event.selectedPTS as Any? ?? NSNull(),
           "previousPositionUs": event.previousPositionUs as Any? ?? NSNull(),
           "previousTickUptime": event.previousTickUptime as Any? ?? NSNull(), "enqueueWaitSeconds": event.enqueueWaitSeconds]
        }]
    }
    var pendingPTS: [Int64] { actual.pendingPTS }
    var bufferedDurationUs: Int64 { actual.bufferedDurationUs }
    func configureBounded(_ plan: YlBoundedBufferPlan?) { actual.configureBounded(plan) }
    func setRate(_ rate: Double) { actual.setRate(rate) }
    func enqueue(_ frame: YlFrameEnvelope) -> Bool { actual.enqueue(frame) }
    func frame(at positionUs: Int64, generation: UInt64) -> YlFrameEnvelope? {
      let frame = actual.frame(at: positionUs, generation: generation)
      tickTrace?.selected(position: positionUs, pts: frame?.ptsUs, drops: actual.lateFrameDropCount)
      if let frame {
        if frame.ptsUs <= videoPTS || frame.ptsUs > positionUs || frame.generation != generation { orderErrors += 1 }
        awaitingPublish = true; selectedUptime = ProcessInfo.processInfo.systemUptime
        videoPTS = frame.ptsUs; self.positionUs = positionUs
        maxLagUs = max(maxLagUs, positionUs - frame.ptsUs); videoFrames += 1
      }
      return frame
    }
    func flush(generation: UInt64) { actual.flush(generation: generation) }
    func dispose() { actual.dispose() }
  }
  private final class DecodedTexture: YlTextureOutput {
    let textureId: Int64 = 731
    let scheduler: DecodedScheduler
    init(scheduler: DecodedScheduler) { self.scheduler = scheduler }
    var published = 0, directPublished = 0
    func publish(_ pixelBuffer: CVPixelBuffer?) {
      guard pixelBuffer != nil else { return }
      published += 1
      if scheduler.awaitingPublish { scheduler.awaitingPublish = false }
      else { directPublished += 1 }
    }
    func resize(width: Int, height: Int) {}
    func clear() {}
    func dispose() {}
  }

  func testDisplayTimingSeparatesTickGapFromWorkAndCapsHistory() throws {
    var now = 1.0
    let probe = DisplayTimingProbe(enabled: true, clock: { now })
    probe.tick { now = 1.01 }
    now = 1.20
    probe.tick { now = 1.24 }
    let first = probe.snapshot
    let events = try XCTUnwrap(first["events"] as? [[String: Any]])
    XCTAssertEqual(events.compactMap { $0["kind"] as? String }, ["tickGap", "tickWork"])
    XCTAssertEqual(try XCTUnwrap(events.first?["seconds"] as? Double), 0.20, accuracy: 0.000001)
    XCTAssertEqual(try XCTUnwrap(events.last?["seconds"] as? Double), 0.04, accuracy: 0.000001)
    for _ in 0..<40 { now += 0.2; probe.tick {} }
    let bounded = probe.snapshot
    XCTAssertEqual(bounded["total"] as? Int, 42)
    XCTAssertEqual((bounded["events"] as? [[String: Any]])?.count, 32)
    XCTAssertEqual(bounded["tickCalls"] as? Int, 42)
    XCTAssertEqual((bounded["counts"] as? [String: Int])?["tickGap"], 41)
  }

  func testDisplayTimingLimitsPendingProbeAndFencesStop() throws {
    var now = 1.0, queued: [() -> Void] = []
    let probe = DisplayTimingProbe(enabled: true, clock: { now }, dispatchMain: { queued.append($0) })
    probe.pulse()
    now = 1.05; probe.pulse()
    XCTAssertEqual(queued.count, 1)
    now = 1.16; let delivered = try XCTUnwrap(queued.first); queued.removeFirst(); delivered()
    let row = probe.snapshot
    XCTAssertEqual(row["probeSent"] as? Int, 1)
    XCTAssertEqual(row["probeCompleted"] as? Int, 1)
    XCTAssertEqual(row["probeSkipped"] as? Int, 1)
    let event = try XCTUnwrap((row["events"] as? [[String: Any]])?.last)
    XCTAssertEqual(event["kind"] as? String, "mainQueue")
    XCTAssertEqual(try XCTUnwrap(event["seconds"] as? Double), 0.16, accuracy: 0.000001)
    now = 1.20; probe.pulse() // producer gap must be independently visible
    probe.stop()
    let stopped = try JSONSerialization.data(withJSONObject: probe.snapshot, options: [.sortedKeys])
    now = 2; let retired = try XCTUnwrap(queued.first); queued.removeFirst(); retired(); probe.pulse(); probe.tick {}
    XCTAssertEqual(try JSONSerialization.data(withJSONObject: probe.snapshot, options: [.sortedKeys]), stopped)
    XCTAssertEqual((probe.snapshot["counts"] as? [String: Int])?["producerGap"], 1)
    var forwarded = false
    let disabled = DisplayTimingProbe(enabled: false, clock: { now }, dispatchMain: { _ in XCTFail("Disabled probe scheduled work") })
    disabled.start(); disabled.pulse(); disabled.tick { forwarded = true }; disabled.stop()
    XCTAssertTrue(forwarded)
    XCTAssertEqual(disabled.snapshot["total"] as? Int, 0)
    XCTAssertEqual(disabled.snapshot["tickCalls"] as? Int, 0)
  }

  func testDisplayTimingAttributesCadenceRefreshAndBodySeparately() throws {
    var now = 1.0, queued: [() -> Void] = []
    let probe = DisplayTimingProbe(enabled: true, clock: { now }, dispatchMain: { queued.append($0) })
    probe.cadence { now = 1.002; probe.tick { now = 1.005 } }
    now = 1.01; probe.runLoop(activity: CFRunLoopActivity.beforeWaiting.rawValue)
    now = 1.02; probe.pulse()
    now = 1.021; try XCTUnwrap(queued.first)(); queued.removeFirst()
    now = 1.079; probe.runLoop(activity: CFRunLoopActivity.afterWaiting.rawValue)
    now = 1.08
    probe.cadence { now = 1.12; probe.tick { now = 1.125 } }
    let boundary = try XCTUnwrap(probe.snapshot["cadenceBoundary"] as? [String: Any])
    let event = try XCTUnwrap((boundary["events"] as? [[String: Any]])?.last)
    XCTAssertEqual(try XCTUnwrap(event["entryGap"] as? Double), 0.08, accuracy: 0.000001)
    XCTAssertEqual(try XCTUnwrap(event["refreshWork"] as? Double), 0.04, accuracy: 0.000001)
    XCTAssertEqual(try XCTUnwrap(event["bodyWork"] as? Double), 0.005, accuracy: 0.000001)
    let loop = try XCTUnwrap(event["runLoop"] as? [[String: Any]])
    XCTAssertEqual(loop.count, 2)
    XCTAssertEqual(try XCTUnwrap(loop.first?["uptime"] as? Double), 1.01, accuracy: 0.000001)
    XCTAssertEqual(try XCTUnwrap(loop.last?["uptime"] as? Double), 1.079, accuracy: 0.000001)
    let response = try XCTUnwrap((event["mainResponses"] as? [[String: Double]])?.first)
    XCTAssertEqual(try XCTUnwrap(response["requested"]), 1.02, accuracy: 0.000001)
    XCTAssertEqual(try XCTUnwrap(response["delivered"]), 1.021, accuracy: 0.000001)
    for _ in 0..<40 { now += 0.1; probe.cadence { probe.tick {} } }
    XCTAssertEqual(((probe.snapshot["cadenceBoundary"] as? [String: Any])?["events"] as? [[String: Any]])?.count, 32)
    probe.stop()
    let frozen = try JSONSerialization.data(withJSONObject: probe.snapshot, options: [.sortedKeys])
    now += 1; probe.cadence { probe.tick {} }
    XCTAssertEqual(try JSONSerialization.data(withJSONObject: probe.snapshot, options: [.sortedKeys]), frozen)
    let disabled = DisplayTimingProbe(enabled: false)
    var forwarded = false
    disabled.cadence { disabled.tick { forwarded = true } }
    XCTAssertTrue(forwarded)
    XCTAssertEqual((disabled.snapshot["cadenceBoundary"] as? [String: Any])?["calls"] as? Int, 0)
  }

  // Test-only observer. No frame payloads and at most one outstanding main-queue probe.
  private final class DisplayTimingProbe {
    private let enabled: Bool, clock: () -> Double
    private let dispatchMain: (@escaping () -> Void) -> Void
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private var stopped = false
    private var lastTick: Double?, lastPulse: Double?, pending: Double?
    private var total = 0, tickCalls = 0, sent = 0, completed = 0, skipped = 0, cancelled = 0
    private var counts = ["tickGap": 0, "tickWork": 0, "mainQueue": 0, "producerGap": 0]
    private var maxima = ["tickGap": 0.0, "tickWork": 0.0, "mainQueue": 0.0, "producerGap": 0.0]
    private var events: [[String: Any]] = []
    private var cadenceStart: Double?, cadenceBody: Double?, previousCadence: Double?
    private var cadenceCalls = 0, cadenceTotal = 0
    private var cadenceMaxima = ["entryGap": 0.0, "refreshWork": 0.0, "bodyWork": 0.0]
    private var cadenceEvents: [[String: Any]] = []
    private var mainResponses: [[String: Double]] = []
    private var runLoopObserver: CFRunLoopObserver?
    private var runLoopEvents: [[String: Any]] = []
    init(enabled: Bool, clock: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime },
         dispatchMain: @escaping (@escaping () -> Void) -> Void = { DispatchQueue.main.async(execute: $0) }) {
      self.enabled = enabled; self.clock = clock; self.dispatchMain = dispatchMain
    }
    // Called only while holding lock, with times from the same monotonic clock.
    private func record(_ kind: String, start: Double, end: Double) {
      let seconds = end - start
      maxima[kind] = max(maxima[kind, default: 0], seconds)
      guard seconds >= (kind == "producerGap" ? 0.1 : 0.03) else { return }
      total += 1; counts[kind, default: 0] += 1
      events.append(["sequence": total, "kind": kind, "start": start, "end": end, "seconds": seconds])
      if events.count > 32 { events.removeFirst() }
    }
    func start() {
      lock.withLock {
        guard enabled, !stopped, timer == nil else { return }
        let source = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "yl.tests.display-timing", qos: .utility))
        source.schedule(deadline: .now() + .milliseconds(50), repeating: .milliseconds(50))
        source.setEventHandler { [weak self] in self?.pulse() }
        timer = source; source.resume()
        let observer = CFRunLoopObserverCreateWithHandler(kCFAllocatorDefault,
          CFRunLoopActivity.allActivities.rawValue, true, 0) { [weak self] _, activity in
            self?.runLoop(activity: activity.rawValue)
          }
        runLoopObserver = observer
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
      }
    }
    func pulse() {
      let request: Double? = lock.withLock {
        guard enabled, !stopped else { return nil }
        let now = clock()
        if let lastPulse { record("producerGap", start: lastPulse, end: now) }
        lastPulse = now
        guard pending == nil else { skipped += 1; return nil }
        pending = now; sent += 1; return now
      }
      guard let request else { return }
      dispatchMain { [weak self] in
        guard let self else { return }
        self.lock.withLock {
          guard !self.stopped, self.pending == request else { return }
          let delivered = self.clock()
          self.record("mainQueue", start: request, end: delivered)
          self.mainResponses.append(["requested": request, "delivered": delivered])
          if self.mainResponses.count > 16 { self.mainResponses.removeFirst() }
          self.pending = nil; self.completed += 1
        }
      }
    }
    // Wrap the real cadence factory's callback, before YlDisplayTimer refreshes its screen.
    func runLoop(activity: CFOptionFlags) {
      lock.withLock {
        guard enabled, !stopped else { return }
        runLoopEvents.append(["uptime": clock(), "activity": activity])
        if runLoopEvents.count > 256 { runLoopEvents.removeFirst() }
      }
    }
    func cadence(_ action: () -> Void) {
      let entry: (Double, Double?)? = lock.withLock {
        guard enabled, !stopped else { return nil }
        let now = clock(), previous = previousCadence
        previousCadence = now; cadenceStart = now; cadenceBody = nil; cadenceCalls += 1
        return (now, previous)
      }
      action()
      guard let (start, previous) = entry else { return }
      lock.withLock {
        defer { cadenceStart = nil; cadenceBody = nil }
        guard !stopped, let body = cadenceBody else { return }
        let end = clock(), gap = previous.map { start - $0 } ?? 0
        let refresh = body - start, work = end - body
        for (key, value) in [("entryGap", gap), ("refreshWork", refresh), ("bodyWork", work)] {
          cadenceMaxima[key] = max(cadenceMaxima[key, default: 0], value)
        }
        guard max(gap, refresh, work) >= 0.03 else { return }
        cadenceTotal += 1
        let since = previous ?? start
        let priorIndex = runLoopEvents.lastIndex { ($0["uptime"] as? Double ?? 0) < since } ?? 0
        let loop = Array(runLoopEvents.suffix(from: priorIndex))
        cadenceEvents.append(["sequence": cadenceTotal, "previousEntry": previous as Any? ?? NSNull(),
          "entry": start, "body": body, "end": end, "entryGap": gap,
          "refreshWork": refresh, "bodyWork": work,
          "runLoop": loop, "runLoopHistoryTruncated": (loop.first?["uptime"] as? Double ?? since) > since,
          "mainResponses": mainResponses.filter { $0["delivered", default: 0] >= (previous ?? start) }])
        if cadenceEvents.count > 32 { cadenceEvents.removeFirst() }
      }
    }
    func tick(_ action: () -> Void) {
      let start: Double? = lock.withLock {
        guard enabled, !stopped else { return nil }
        let now = clock()
        if cadenceStart != nil { cadenceBody = now }
        if let lastTick { record("tickGap", start: lastTick, end: now) }
        lastTick = now; tickCalls += 1; return now
      }
      action()
      if let start { lock.withLock { if !stopped { record("tickWork", start: start, end: clock()) } } }
    }
    func stop() {
      lock.withLock {
        stopped = true; timer?.cancel(); timer = nil
        if let observer = runLoopObserver { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
        runLoopObserver = nil
        if pending != nil { pending = nil; cancelled += 1 }
      }
    }
    var snapshot: [String: Any] {
      lock.withLock {
        ["enabled": enabled, "stopped": stopped, "total": total, "counts": counts, "maxima": maxima,
         "events": events, "tickCalls": tickCalls, "probeSent": sent, "probeCompleted": completed,
         "probeSkipped": skipped, "probeCancelled": cancelled, "probePending": pending != nil,
         "cadenceBoundary": ["calls": cadenceCalls, "total": cadenceTotal,
           "maxima": cadenceMaxima, "events": cadenceEvents]]
      }
    }
    deinit {
      timer?.cancel()
      if let observer = runLoopObserver { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
    }
  }


  @MainActor
  func testActualTimedNativeActivationObservation() async throws {
    try await runTimedSurfaceObservation(stall: false)
  }

  @MainActor
  func testTimedUnequalTailsAndEOFReplay() async throws {
    guard #available(macOS 14.0, *) else { throw XCTSkip("Timed candidate requires macOS 14") }
    for name in ["timed-audio-short.mkv", "timed-video-short.mkv"] {
      let views = YlMacosVideoViewFactory()
      let native = YlMacosTextureOutput(textures: ApplePublicationRegistry(), nativeViews: views)
      let view = views.create(withViewIdentifier: 943, arguments: ["textureId": NSNumber(value: native.textureId)])
      let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 256, height: 144), styleMask: [.titled], backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false; window.contentView = view; window.orderFront(nil)
      defer { window.close() }
      let owner = YlAppleTextureOwner(output: native, onFrame: { _ in }); defer { owner.dispose() }
      let lease = owner.makeLease(identity: .init(sessionId: name, loadRequestId: name)); owner.commit(lease)
      let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("assets/test_media/format_matrix/\(name)")
      let ledger = YlManagedBufferLedger(), scope = try ledger.makeScope(maxBytes: nil)
      let prepared = try YlPreparedFallback(source: .init(uri: fixture.absoluteString, kind: .file, formatHint: .matroska, bufferScope: scope), requireHardwareProbe: true)
      var completions = 0, errors: [String] = []
      let instance = try YlManagedPlaybackSession(playerId: 943,
        services: YlPlatformServices(platform: .macos, textureOutput: native, makeDisplayDriver: { YlDisplayTimer(view: view, onTick: $0) }).borrowing(lease),
        configuration: .init(map: ["audioPolicy": "appManaged"]), prepared: prepared, generation: 1,
        emit: { callback in
          if case let .state(state) = callback.event, state.status == "completed" { completions += 1 }
          if case let .failure(error) = callback.event { errors.append(error.code) }
        }, timedVideoCandidateEnabled: true)
      defer { instance.dispose() }
      instance.setVolume(0); try instance.activate()
      for pass in 1...2 {
        if pass == 2 { try instance.seek(toMs: 0, cancellationToken: nil) }
        let start = ProcessInfo.processInfo.systemUptime
        try instance.play()
        func waitForPass(_ milestone: String, timeout: TimeInterval, until reached: () -> Bool) async throws -> Bool {
          let deadline = ProcessInfo.processInfo.systemUptime + timeout
          while !reached(), errors.isEmpty, ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
          }
          guard reached() else {
            XCTFail("\(name) pass \(pass) timed out waiting for \(milestone). Completions \(completions), errors \(errors), video \(String(describing: instance.timedVideoStatistics)), audio \(String(describing: instance.isolatedAudioClockStatistics))")
            return false
          }
          return true
        }
        guard try await waitForPass("12 submitted frames", timeout: 4, until: {
          (instance.timedVideoStatistics?.submitted ?? 0) >= 12
        }), try await waitForPass("EOF", timeout: 8, until: { completions == pass }) else { break }
        XCTAssertGreaterThan(ProcessInfo.processInfo.systemUptime - start, 3.5, "Must wait for the longer stream: \(name)")
        XCTAssertFalse(instance.timedVideoStatistics?.pending ?? true)
      }
      XCTAssertTrue(errors.isEmpty)
      instance.dispose(); owner.dispose()
      try await AppleHostCharacterizations.waitFor({ ledger.snapshot.currentBytes == 0 }, timeout: 3)
    }
  }

  @MainActor
  func testTimedVideoTailAdvancesWithoutUIDisplayTicks() async throws {
    guard #available(macOS 14.0, *) else { throw XCTSkip("Timed candidate requires macOS 14") }
    let views = YlMacosVideoViewFactory()
    let native = YlMacosTextureOutput(textures: ApplePublicationRegistry(), nativeViews: views)
    let view = views.create(withViewIdentifier: 944, arguments: ["textureId": NSNumber(value: native.textureId)])
    let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 256, height: 144), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false; window.contentView = view; window.orderFront(nil)
    defer { window.close() }
    let owner = YlAppleTextureOwner(output: native, onFrame: { _ in }); defer { owner.dispose() }
    let lease = owner.makeLease(identity: .init(sessionId: "no-ui-tail", loadRequestId: "no-ui-tail")); owner.commit(lease)
    let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("assets/test_media/video_tail_60fps_h264_aac.mkv")
    let ledger = YlManagedBufferLedger(), scope = try ledger.makeScope(maxBytes: nil)
    let prepared = try YlPreparedFallback(source: .init(uri: fixture.absoluteString, kind: .file, formatHint: .matroska, bufferScope: scope), requireHardwareProbe: true)
    let clock = YlMediaClock()
    var display: AppleClockDisplay?
    var ticks = 0, errors: [String] = []
    let instance = try YlManagedPlaybackSession(playerId: 944,
      services: YlPlatformServices(platform: .macos, textureOutput: native, makeDisplayDriver: { tick in
        let value = AppleClockDisplay(onTick: { ticks += 1; tick() }); display = value; return value
      }).borrowing(lease),
      configuration: .init(map: ["audioPolicy": "appManaged"]), prepared: prepared, generation: 1,
      mediaClock: clock,
      emit: { if case let .failure(error) = $0.event { errors.append(error.code) } },
      timedVideoCandidateEnabled: true)
    defer { instance.dispose() }
    instance.setVolume(0); try instance.activate(); try instance.play()
    try await AppleHostCharacterizations.waitFor({ (instance.timedVideoStatistics?.submitted ?? 0) >= 12 }, timeout: 4)
    display?.isPaused = true
    let stoppedAt = ticks
    try await Task.sleep(nanoseconds: 5_000_000_000)
    let position = clock.position(atHostTimeUs: Int64(ProcessInfo.processInfo.systemUptime * 1_000_000))
    let submitted = instance.timedVideoStatistics?.submitted ?? 0
    let observation = XCTAttachment(string: "uiTicksBefore=\(stoppedAt);uiTicksAfter=\(ticks);positionUs=\(position);submitted=\(submitted)")
    observation.lifetime = .keepAlways; add(observation)
    XCTAssertEqual(ticks, stoppedAt, "Only UI cadence was stopped; main remained available")
    XCTAssertGreaterThan(position, 3_500_000, "Audio starvation must not require a UI tick to advance the decoded video tail")
    XCTAssertGreaterThan(submitted, 80)
    XCTAssertTrue(errors.isEmpty)
    instance.dispose(); owner.dispose()
    try await AppleHostCharacterizations.waitFor({ ledger.snapshot.currentBytes == 0 }, timeout: 3)
  }

  @MainActor
  func testTimedClockRecoversAfterNativeReadDelay() async throws {
    guard #available(macOS 14.0, *) else { throw XCTSkip("Timed candidate requires macOS 14") }
    let views = YlMacosVideoViewFactory()
    let native = YlMacosTextureOutput(textures: ApplePublicationRegistry(), nativeViews: views)
    let view = views.create(withViewIdentifier: 944, arguments: ["textureId": NSNumber(value: native.textureId)])
    let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 256, height: 144), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false; window.contentView = view; window.orderFront(nil)
    defer { window.close() }
    let owner = YlAppleTextureOwner(output: native, onFrame: { _ in }); defer { owner.dispose() }
    let lease = owner.makeLease(identity: .init(sessionId: "read-delay", loadRequestId: "read-delay")); owner.commit(lease)
    let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("assets/test_media/format_matrix/continuous-avc-aac.mkv")
    let ledger = YlManagedBufferLedger(), scope = try ledger.makeScope(maxBytes: nil)
    let prepared = try YlPreparedFallback(source: .init(uri: fixture.absoluteString, kind: .file, formatHint: .matroska, bufferScope: scope), requireHardwareProbe: true)
    let clock = YlMediaClock()
    let factory = DelayedClockAudioFactory()
    var errors: [String] = []
    let instance = try YlManagedPlaybackSession(playerId: 944,
      services: YlPlatformServices(platform: .macos, textureOutput: native, makeDisplayDriver: { YlDisplayTimer(view: view, onTick: $0) }).borrowing(lease),
      configuration: .init(map: ["audioPolicy": "appManaged"]), prepared: prepared, generation: 1,
      mediaClock: clock, audioRendererFactory: factory,
      emit: { if case let .failure(error) = $0.event { errors.append(error.code) } },
      timedVideoCandidateEnabled: true)
    defer { instance.dispose() }
    instance.setVolume(0); try instance.activate(); try instance.play()
    try await AppleHostCharacterizations.waitFor({ (instance.timedVideoStatistics?.submitted ?? 0) >= 12 }, timeout: 4)
    let before = instance.timedVideoStatistics?.submitted ?? 0
    let positionBefore = clock.position(atHostTimeUs: Int64(ProcessInfo.processInfo.systemUptime * 1_000_000))
    factory.output.arm()
    try await Task.sleep(nanoseconds: 5_000_000_000)
    let position = clock.position(atHostTimeUs: Int64(ProcessInfo.processInfo.systemUptime * 1_000_000))
    let submitted = instance.timedVideoStatistics?.submitted ?? 0
    let stats = try XCTUnwrap(instance.isolatedAudioClockStatistics)
    let observation = XCTAttachment(string: "injected=\(factory.output.injected);positionBefore=\(positionBefore);positionAfter=\(position);submittedBefore=\(before);submittedAfter=\(submitted);stale=\(stats.staleEvents);read=\(stats.maximumReadSeconds);audioPending=\(factory.renderer?.hasPendingPlayback as Any);audioDuration=\(factory.renderer?.scheduledDurationUs as Any);clock=\(factory.renderer?.clockObservation(expectedGeneration: 1) as Any)")
    observation.lifetime = .keepAlways; add(observation)
    XCTAssertEqual(factory.output.injected, 1)
    XCTAssertGreaterThanOrEqual(stats.staleEvents, 1, "The test must cross the actual stale-clock gate")
    XCTAssertGreaterThan(position - positionBefore, 4_000_000, "A resumed native read must restore media progress")
    XCTAssertGreaterThan(submitted - before, 80, "Display submission must recover after a stale observation")
    XCTAssertTrue(errors.isEmpty)
    instance.dispose(); owner.dispose()
    try await AppleHostCharacterizations.waitFor({ ledger.snapshot.currentBytes == 0 }, timeout: 3)
  }

  private final class DelayedClockAudioFactory: YlAudioRendererMaking {
    let output = DelayedClockOutput()
    weak var renderer: YlAudioRenderer?
    func makeRenderer(bufferBudget: YlFallbackBufferBudget) -> YlAudioRenderer {
      let value = YlAudioRenderer(bufferBudget: bufferBudget, output: output)
      renderer = value; return value
    }
  }

  private final class DelayedClockOutput: YlAudioOutputDriving {
    private let base = YlSystemAudioOutput()
    private let lock = NSLock()
    private var armed = false
    private var count = 0
    func arm() { lock.withLock { armed = true } }
    var injected: Int { lock.withLock { count } }
    var presentationAudioTime: YlRenderedAudioTime? {
      let value = base.presentationAudioTime
      let isSamplerRead = lock.withLock { armed } && Thread.callStackSymbols.contains { $0.contains("clockObservation") }
      let delay = lock.withLock { () -> Bool in
        guard armed, isSamplerRead else { return false }; armed = false; count += 1; return true
      }
      // The real engine keeps playing; no renderer, main, or sampler state lock is held.
      if delay { Thread.sleep(forTimeInterval: 0.25) }
      return value
    }
    var renderedAudioTime: YlRenderedAudioTime? { base.renderedAudioTime }
    var supportsTerminalCompletion: Bool { base.supportsTerminalCompletion }
    var volume: Float { get { base.volume } set { base.volume = newValue } }
    var rate: Float { get { base.rate } set { base.rate = newValue } }
    func setClockInvalidationHandler(_ handler: (() -> Void)?) { base.setClockInvalidationHandler(handler) }
    func setInvalidationHandler(_ handler: (() -> Void)?) { base.setInvalidationHandler(handler) }
    func configure(sampleRate: Double, channelCount: Int) throws { try base.configure(sampleRate: sampleRate, channelCount: channelCount) }
    func configure(format: AVAudioFormat) throws { try base.configure(format: format) }
    func configure(format: AVAudioFormat, aligningClockDomains: Bool) throws { try base.configure(format: format, aligningClockDomains: aligningClockDomains) }
    func configure(sampleRate: Double, channelCount: Int, aligningClockDomains: Bool) throws { try base.configure(sampleRate: sampleRate, channelCount: channelCount, aligningClockDomains: aligningClockDomains) }
    func schedule(_ buffer: YlScheduledAudioBuffer, completion: @escaping () -> Void) { base.schedule(buffer, completion: completion) }
    func schedule(_ buffer: YlScheduledAudioBuffer, callbacks: YlAudioOutputCallbacks) { base.schedule(buffer, callbacks: callbacks) }
    func schedule(_ buffer: YlScheduledAudioBuffer, mode: YlAudioOutputCompletionMode, callbacks: YlAudioOutputCallbacks) { base.schedule(buffer, mode: mode, callbacks: callbacks) }
    func play() throws { try base.play() }
    func pause() { base.pause() }
    func reset() { base.reset() }
    func dispose() { base.dispose() }
  }

  @MainActor
  func testActualTimedSurfaceSurvivesMainThreadStall() async throws {
    try await runTimedSurfaceObservation(stall: true)
  }

  private final class TimedObservationAudioFactory: YlAudioRendererMaking {
    weak var renderer: YlAudioRenderer?
    func makeRenderer(bufferBudget: YlFallbackBufferBudget) -> YlAudioRenderer {
      let value = YlAudioRenderer(bufferBudget: bufferBudget)
      renderer = value
      return value
    }
  }

  @MainActor
  private func runTimedSurfaceObservation(stall: Bool) async throws {
    guard #available(macOS 14.4, *) else { throw XCTSkip("Native performance metrics require macOS 14.4") }
    let env = ProcessInfo.processInfo.environment
    let candidate = env["YL_TIMED_CANDIDATE"] != "0"
    let diagnostics = env["YL_TIMED_DIAGNOSTICS"] == "1"
    let transportDiagnostics = env["YL_TIMED_TRANSPORT_DIAGNOSTICS"] == "1"
    let images = (0..<_dyld_image_count()).compactMap { index -> String? in
      guard let name = _dyld_get_image_name(index) else { return nil }
      return URL(fileURLWithPath: String(cString: name)).lastPathComponent
    }
    let runtimeDiagnostics = ["threadPerformanceCheckerLoaded": images.contains("libRPAC.dylib"),
      "mainThreadCheckerLoaded": images.contains("libMainThreadChecker.dylib")]
    let views = YlMacosVideoViewFactory(), registry = ApplePublicationRegistry()
    let output = YlMacosTextureOutput(textures: registry, nativeViews: views)
    output.collectTimedDiagnostics = diagnostics
    let view = views.create(withViewIdentifier: 942, arguments: ["textureId": NSNumber(value: output.textureId)])
    let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 256, height: 144), styleMask: [.titled], backing: .buffered, defer: false)
    // Keep the measured layer visible when NSWorkspace selects the Flutter
    // host's other window/Space. No application activation is performed here.
    if env["YL_TIMED_ALLOW_OCCLUSION"] != "1" {
      window.level = .floating
      window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    }
    window.isReleasedWhenClosed = false; window.contentView = view; window.orderFront(nil)
    defer { window.close() }
    let owner = YlAppleTextureOwner(output: output, onFrame: { _ in }); defer { owner.dispose() }
    let lease = owner.makeLease(identity: .init(sessionId: "native-observation", loadRequestId: "native-observation")); owner.commit(lease)
    let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("assets/test_media/format_matrix/continuous-avc-aac.mkv")
    let ledger = YlManagedBufferLedger(), scope = try ledger.makeScope(maxBytes: nil)
    let prepared = try YlPreparedFallback(source: .init(uri: fixture.absoluteString, kind: .file, formatHint: .matroska, bufferScope: scope), requireHardwareProbe: true)
    let scheduler = YlFrameScheduler(collectDropDiagnostics: true)
    var failures: [String] = [], activations: [[String: Any]] = [], rows: [[String: Any]] = []
    let observers = [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification, NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification].map { name in
      NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
        activations.append(["name": name.rawValue, "uptime": ProcessInfo.processInfo.systemUptime])
        if activations.count > 16 { activations.removeFirst() }
      }
    }
    defer { observers.forEach(NotificationCenter.default.removeObserver) }
    let workspaceCenter = NSWorkspace.shared.notificationCenter
    let workspaceObservers = [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.screensDidSleepNotification,
      NSWorkspace.screensDidWakeNotification, NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification].map { name in
      workspaceCenter.addObserver(forName: name, object: nil, queue: .main) { _ in
        activations.append(["name": name.rawValue, "uptime": ProcessInfo.processInfo.systemUptime])
        if activations.count > 32 { activations.removeFirst() }
      }
    }
    defer { workspaceObservers.forEach(workspaceCenter.removeObserver) }
    let observationClock = transportDiagnostics && candidate ? YlMediaClock() : nil
    let observationAudio = TimedObservationAudioFactory()
    var timelineEvents = 0
    var timelinePositionMs: Int64?
    var timelineUptime: TimeInterval?
    let instance = try YlManagedPlaybackSession(playerId: 942,
      services: YlPlatformServices(platform: .macos, textureOutput: output, makeDisplayDriver: { YlDisplayTimer(view: view, onTick: $0) }).borrowing(lease),
      configuration: .init(map: ["audioPolicy": "appManaged"]), prepared: prepared, generation: 31,
      mediaClock: observationClock, audioRendererFactory: observationAudio,
      presentationScheduler: scheduler,
      emit: {
        switch $0.event {
        case let .failure(error): failures.append(error.code)
        case let .state(state) where transportDiagnostics:
          timelineEvents += 1; timelinePositionMs = state.positionMs
          timelineUptime = ProcessInfo.processInfo.systemUptime
        case let .delta(delta) where transportDiagnostics:
          timelineEvents += 1; timelinePositionMs = delta.positionMs
          timelineUptime = ProcessInfo.processInfo.systemUptime
        default: break
        }
      },
      timedVideoCandidateEnabled: candidate, timedVideoDiagnosticsEnabled: diagnostics)
    defer { instance.dispose() }
    instance.setVolume(0); try instance.activate()
    if let token = env["YL_TIMED_TRACE_TOKEN"] {
      let directory = URL(fileURLWithPath: try XCTUnwrap(env["YL_TIMED_DIRECTORY"]))
      try await awaitTimedTraceGate(directory: directory, token: token)
    }
    try instance.play()
    try await Task.sleep(nanoseconds: 2_000_000_000)
    XCTAssertEqual(observationAudio.renderer?.usesSubmissionAnchor, candidate,
      "Timed 48 kHz stereo AAC must keep played-back completion on the audio tail")
    let layer = try XCTUnwrap(view.layer?.sublayers?.compactMap { $0 as? AVSampleBufferDisplayLayer }.last)
    let renderer = layer.sampleBufferRenderer
    func metrics() async -> [String: Any]? {
      guard let m = await renderer.videoPerformanceMetrics else { return nil }
      return ["total": m.totalNumberOfFrames, "dropped": m.numberOfDroppedFrames,
        "corrupted": m.numberOfCorruptedFrames, "accumulatedDelay": m.totalAccumulatedFrameDelay]
    }
    func observe(_ phase: String, system: [String: Any]?) throws {
      let stats = instance.timedVideoStatistics, drops = scheduler.dropDiagnostics
      let clock = instance.isolatedAudioClockStatistics
      let clockRecord: [String: Any] = ["required": candidate && !prepared.audioStreams.isEmpty, "isolated": clock != nil,
        "samples": clock?.samples as Any? ?? NSNull(), "staleEvents": clock?.staleEvents as Any? ?? NSNull(),
        "rejectedObservations": clock?.rejectedObservations as Any? ?? NSNull(),
        "maximumReadSeconds": clock?.maximumReadSeconds as Any? ?? NSNull(),
        "maximumAgeSeconds": clock?.maximumAgeSeconds as Any? ?? NSNull(),
        "lastObservation": clock?.lastObservation.map { String(describing: $0) } as Any? ?? NSNull(),
        "lastReadHostTimeUs": clock?.lastReadHostTimeUs as Any? ?? NSNull()]
      var transport: [String: Any] = [:]
      if transportDiagnostics {
        let host = Int64(ProcessInfo.processInfo.systemUptime * 1_000_000)
        let snapshot = observationClock?.presentationSnapshot(atHostTimeUs: host)
        transport = ["audioObservation": clock?.lastObservation.map { String(describing: $0) } as Any? ?? NSNull(),
          "audioReadHostTimeUs": clock?.lastReadHostTimeUs as Any? ?? NSNull(),
          "positionUs": snapshot?.positionUs as Any? ?? NSNull(),
          "playing": snapshot?.playing as Any? ?? NSNull(),
          "waitingForClock": snapshot?.waitingForClock as Any? ?? NSNull(),
          "pendingPTS": scheduler.pendingPTS,
          "nativeTimeSeconds": layer.controlTimebase.map { CMTimeGetSeconds(CMTimebaseGetTime($0)) } as Any? ?? NSNull(),
          "nativeRate": layer.controlTimebase.map { CMTimebaseGetRate($0) } as Any? ?? NSNull(),
          "rendererStatus": renderer.status.rawValue,
          "rendererReady": renderer.isReadyForMoreMediaData,
          "requiresFlush": renderer.requiresFlushToResumeDecoding,
          "audioPending": observationAudio.renderer?.hasPendingPlayback as Any? ?? NSNull(),
          "audioDurationUs": observationAudio.renderer?.scheduledDurationUs as Any? ?? NSNull(),
          "audioBytes": observationAudio.renderer?.scheduledBytes as Any? ?? NSNull(),
          "timelineEvents": timelineEvents, "timelinePositionMs": timelinePositionMs as Any? ?? NSNull(),
          "timelineUptime": timelineUptime as Any? ?? NSNull()]
      }
      let row: [String: Any] = ["transport": transport, "audioClock": clockRecord, "phase": phase, "uptime": ProcessInfo.processInfo.systemUptime,
        "pid": ProcessInfo.processInfo.processIdentifier, "candidateRequested": candidate,
        "runtimeDiagnostics": runtimeDiagnostics,
        "transportDiagnosticsEnabled": transportDiagnostics, "diagnosticsEnabled": diagnostics, "nativeDiagnostics": (diagnostics ? output.timedDiagnostics : nil) as Any? ?? NSNull(),
        "applicationActive": NSApp.isActive, "windowVisible": window.isVisible,
        "windowOcclusionVisible": window.occlusionState.contains(.visible),
        "testWindowNumber": window.windowNumber, "onActiveSpace": window.isOnActiveSpace,
        "visibleWindowProtocol": env["YL_TIMED_ALLOW_OCCLUSION"] != "1",
        "ownedWindows": NSApp.windows.map { ["number": $0.windowNumber, "key": $0.isKeyWindow,
          "main": $0.isMainWindow, "frame": NSStringFromRect($0.frame), "level": $0.level.rawValue,
          "visible": $0.occlusionState.contains(.visible)] as [String: Any] },
        "candidateActuallyUsed": stats != nil && layer.controlTimebase != nil,
        "submitted": stats?.submitted as Any? ?? NSNull(), "rejected": stats?.rejected as Any? ?? NSNull(),
        "applicationDrops": drops.total,
        "dropEvents": drops.events.map { ["uptime": $0.uptime, "count": $0.count, "reason": $0.reason.rawValue] as [String: Any] },
        "systemMetrics": system as Any? ?? NSNull(),
        "workerMaxGapSeconds": stats?.maxWorkerGapSeconds as Any? ?? NSNull(),
        "workerDiagnostics": stats?.diagnostics as Any? ?? NSNull(),
        "activationEvents": activations, "failures": failures,
        "ledgerBytes": ledger.snapshot.currentBytes, "ledgerPeak": ledger.snapshot.peakBytes,
        "ledgerCategories": Dictionary(uniqueKeysWithValues: ledger.snapshot.categories.map { (String(describing: $0.key), $0.value) }),
        "pending": stats?.pending ?? false]
      rows.append(row)
      if let directory = env["YL_TIMED_DIRECTORY"] {
        let path = URL(fileURLWithPath: directory).appendingPathComponent("rows.jsonl")
        if !FileManager.default.fileExists(atPath: path.path) { FileManager.default.createFile(atPath: path.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: path); defer { try? handle.close() }
        try handle.seekToEnd(); try handle.write(contentsOf: JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]) + Data([10]))
      }
    }
    func progress(_ phase: String) throws {
      guard let directory = env["YL_TIMED_DIRECTORY"] else { return }
      let path = URL(fileURLWithPath: directory).appendingPathComponent("lifecycle.jsonl")
      if !FileManager.default.fileExists(atPath: path.path) { FileManager.default.createFile(atPath: path.path, contents: nil) }
      let handle = try FileHandle(forWritingTo: path); defer { try? handle.close() }
      let record: [String: Any] = ["phase": phase, "uptime": ProcessInfo.processInfo.systemUptime,
        "pid": ProcessInfo.processInfo.processIdentifier]
      try handle.seekToEnd(); try handle.write(contentsOf: JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]) + Data([10]))
    }
    let before = await metrics(); try observe("playing", system: before)
    let start = ProcessInfo.processInfo.systemUptime
    var stallSeconds = 0.0, submittedDuringStall = 0
    if stall {
      let submitted = instance.timedVideoStatistics?.submitted ?? 0
      // Deliberately block the UI thread only; decoder and timed worker remain runnable.
      usleep(250_000)
      stallSeconds = ProcessInfo.processInfo.systemUptime - start
      submittedDuringStall = (instance.timedVideoStatistics?.submitted ?? 0) - submitted
      try await Task.sleep(nanoseconds: 1_000_000_000)
    } else {
      let seconds = env["YL_TIMED_LONG"] == "1" ? 1200.0 : 30.0
      var revealed = false
      repeat {
        try await Task.sleep(nanoseconds: 1_000_000_000)
        if env["YL_TIMED_REVEAL"] == "1", !revealed, ProcessInfo.processInfo.systemUptime - start >= 20 {
          window.makeKeyAndOrderFront(nil); revealed = true
        }
        try observe("playing", system: await metrics())
      } while ProcessInfo.processInfo.systemUptime - start < seconds && failures.isEmpty
    }
    let after = await metrics(); try observe("activeEnd", system: after)
    let activeDrops = scheduler.lateFrameDropCount
    try progress("pause.begin")
    try instance.pause()
    try progress("pause.end")
    try await Task.sleep(nanoseconds: 100_000_000)
    try progress("pixel.begin")
    let pausedPixel = renderer.displayedPixelBuffer()
    try progress("pixel.end")
    let pixelPresent = pausedPixel != nil
    try progress("dispose.begin")
    instance.dispose()
    try progress("dispose.end")
    owner.dispose()
    try progress("ownerDispose.end")
    try await AppleHostCharacterizations.waitFor({ ledger.snapshot.currentBytes == 0 }, timeout: 3)
    try observe("disposed", system: nil)
    try await Task.sleep(nanoseconds: 100_000_000); try observe("disposedLater", system: nil)
    let record: [String: Any] = ["audioClockProtocol": 1, "audioClockRequired": candidate && !prepared.audioStreams.isEmpty, "rows": rows, "stallSeconds": stallSeconds, "submittedDuringStall": submittedDuringStall,
      "pausedPixelPresent": pixelPresent]
    let data = try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys])
    let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
    attachment.name = "timed-native-observation"; attachment.lifetime = .keepAlways; add(attachment)
    if let directory = env["YL_TIMED_DIRECTORY"] { try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent("observation.json")) }
    XCTAssertTrue(failures.isEmpty); XCTAssertTrue(pixelPresent)
    XCTAssertNotNil(before); XCTAssertNotNil(after)
    XCTAssertGreaterThan((after?["total"] as? Int ?? 0) - (before?["total"] as? Int ?? 0), 0)
    XCTAssertEqual((after?["dropped"] as? Int ?? -1) - (before?["dropped"] as? Int ?? 0), 0)
    XCTAssertEqual(activeDrops, 0)
    if stall {
      XCTAssertGreaterThanOrEqual(stallSeconds, 0.25)
      XCTAssertGreaterThanOrEqual(submittedDuringStall, 4)
    }
    XCTAssertEqual(ledger.snapshot.currentBytes, 0)
  }

  @MainActor
  func testActualTimedNativeSessionPauseSeekEOFAndClose() async throws {
    guard #available(macOS 14.0, *) else { throw XCTSkip("Timed native candidate requires macOS 14") }
    let views = YlMacosVideoViewFactory(), registry = ApplePublicationRegistry()
    let output = YlMacosTextureOutput(textures: registry, nativeViews: views)
    let view = views.create(withViewIdentifier: 941, arguments: ["textureId": NSNumber(value: output.textureId)])
    let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 256, height: 144), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false; window.contentView = view; window.orderFront(nil)
    defer { window.close() }
    let owner = YlAppleTextureOwner(output: output, onFrame: { _ in })
    defer { owner.dispose() }
    let lease = owner.makeLease(identity: .init(sessionId: "timed", loadRequestId: "timed")); owner.commit(lease)
    let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("assets/test_media/format_matrix/mkv-avc-aac.mkv")
    let ledger = YlManagedBufferLedger(), scope = try ledger.makeScope(maxBytes: nil)
    let prepared = try YlPreparedFallback(source: .init(uri: fixture.absoluteString, kind: .file, formatHint: .matroska, bufferScope: scope), requireHardwareProbe: true)
    let services = YlPlatformServices(platform: .macos, textureOutput: output,
      makeDisplayDriver: { YlDisplayTimer(view: view, onTick: $0) }).borrowing(lease)
    var errors: [String] = [], completions = 0, firstFrames = 0
    let instance = try YlManagedPlaybackSession(playerId: 941, services: services,
      configuration: .init(map: ["audioPolicy": "appManaged"]), prepared: prepared, generation: 1,
      emit: { callback in
        if case let .failure(error) = callback.event { errors.append(error.code) }
        if case let .state(state) = callback.event, state.status == "completed" { completions += 1 }
        if case .firstFrame = callback.event { firstFrames += 1 }
      }, timedVideoCandidateEnabled: true)
    defer { instance.dispose() }
    instance.setVolume(0); try instance.activate()
    try await AppleHostCharacterizations.waitFor({ firstFrames == 1 })
    XCTAssertNil(instance.timedVideoStatistics, "An initially paused preview must not be replaced with an empty timed layer")
    try instance.play()
    try await AppleHostCharacterizations.waitFor({ (instance.timedVideoStatistics?.submitted ?? 0) >= 12 }, timeout: 5)
    try instance.pause()
    try await Task.sleep(nanoseconds: 100_000_000)
    let paused = instance.timedVideoStatistics?.submitted
    try await Task.sleep(nanoseconds: 100_000_000)
    XCTAssertEqual(instance.timedVideoStatistics?.submitted, paused)
    if #available(macOS 14.4, *) {
      try instance.seek(toMs: 1000, cancellationToken: nil)
      try await Task.sleep(nanoseconds: 300_000_000)
      let preview = view.layer?.sublayers?.compactMap { $0 as? AVSampleBufferDisplayLayer }.last
      XCTAssertNotNil(preview?.sampleBufferRenderer.displayedPixelBuffer(), "Paused seek must display the new generation without play")
      XCTAssertNil(instance.timedVideoStatistics)
    }
    for rate: Float in [0.25, 1, 2, 4] {
      try instance.setPlaybackSpeed(rate)
      let before = instance.timedVideoStatistics?.submitted ?? 0
      try instance.play()
    try await AppleHostCharacterizations.waitFor({ (instance.timedVideoStatistics?.submitted ?? 0) >= before + 3 })
      try instance.pause()
    }
    try instance.setPlaybackSpeed(1); try instance.play()
    let layer = try XCTUnwrap(view.layer)
    output.detach(layer)
    try await Task.sleep(nanoseconds: 50_000_000)
    output.attach(layer)
    try await AppleHostCharacterizations.waitFor({ (instance.timedVideoStatistics?.submitted ?? 0) >= 3 })
    try instance.seek(toMs: 2000, cancellationToken: nil)
    try instance.play()
    try await AppleHostCharacterizations.waitFor({ (instance.timedVideoStatistics?.submitted ?? 0) >= 12 })
    try await AppleHostCharacterizations.waitFor({ completions == 1 }, timeout: 8)
    XCTAssertEqual(firstFrames, 1); XCTAssertTrue(errors.isEmpty)
    XCTAssertFalse(instance.timedVideoStatistics?.pending ?? true)
    instance.dispose(); owner.dispose()
    try await AppleHostCharacterizations.waitFor({ ledger.snapshot.currentBytes == 0 }, timeout: 3)
    XCTAssertEqual(ledger.snapshot.currentBytes, 0)
  }

  @MainActor
  func testActualDecodedTerminalContinuousObservation() async throws {
    let env = ProcessInfo.processInfo.environment
    let timing = DisplayTimingProbe(enabled: env["YL_DECODED_TIMING_DIAGNOSTICS"] == "1")
    timing.start(); defer { timing.stop() }
    let seconds = env["YL_DECODED_PROBE_KIND"] == "long" ? 1200.0 : 30.0
    XCTAssertNil(env["MallocStackLogging"]); XCTAssertNil(env["MallocStackLoggingNoCompact"])
    let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("assets/test_media/format_matrix/continuous-avc-aac.mkv")
    let ledger = YlManagedBufferLedger(), scope = try ledger.makeScope(maxBytes: nil)
    let prepared = try YlPreparedFallback(source: .init(uri: fixture.absoluteString, kind: .file,
      formatHint: .matroska, bufferScope: scope), requireHardwareProbe: true)
    let factory = DecodedAudioFactory(), scheduler = DecodedScheduler()
    let trace = DecodedTickTrace()
    factory.output.tickTrace = trace; scheduler.tickTrace = trace
    let output = DecodedTexture(scheduler: scheduler)
    let eventLock = NSLock(); var failures: [String] = []
    let instance = try YlManagedPlaybackSession(playerId: 731,
      services: .init(platform: .macos, textureOutput: output, makeDisplayDriver: { onTick in
        YlDisplayTimer(cadenceFactory: { screen, fps, callback in
          YlSystemDisplayCadence(screen: screen, fallbackFramesPerSecond: fps) {
            trace.cadence { timing.cadence(callback) }
          }
        }) { trace.tick { timing.tick(onTick) } }
      }),
      configuration: .init(map: ["audioPolicy": "appManaged"]), prepared: prepared, generation: 17,
      audioRendererFactory: factory, presentationScheduler: scheduler,
      emit: { callback in
        if case let .failure(error) = callback.event {
          eventLock.withLock { factory.failureProbe.record("rendererFailure", error: error); failures.append(error.code) }
        }
      }, audioTerminalCandidateEnabled: true)
    defer { instance.dispose() }
    let renderer = try XCTUnwrap(factory.renderers.first)
    var records: [[String: Any]] = []
    // Passive, bounded observation only; the external diagnostic owns activation.
    var activationEvents: [[String: Any]] = []
    let activationObservers = env["YL_DECODED_ACTIVATION_DIAGNOSTICS"] != "1" ? [] : [
      NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
      NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
    ].map { name in
      NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
        activationEvents.append(["name": name.rawValue, "uptime": ProcessInfo.processInfo.systemUptime])
        if activationEvents.count > 16 { activationEvents.removeFirst() }
      }
    }
    defer { activationObservers.forEach(NotificationCenter.default.removeObserver) }
    func observe(_ phase: String) throws {
      let diagnostics = scheduler.dropDiagnostics
      let failureState = eventLock.withLock { (failures, factory.failureProbe.snapshot) }
      let nativeAudio = factory.output.renderedAudioTime
      let nativeAudioUs = nativeAudio.map { Int64(Double($0.sampleTime) * 1_000_000 / $0.sampleRate) }
      let audio = renderer.renderedAudioTime
      let audioUs = audio.map { Int64(Double($0.sampleTime) * 1_000_000 / $0.sampleRate) }
      let row: [String: Any] = ["phase": phase, "pid": ProcessInfo.processInfo.processIdentifier,
        "activationEvents": activationEvents, "displayClockTrace": trace.snapshot,
        "applicationActive": NSApp.isActive, "activationPolicy": NSApp.activationPolicy().rawValue,
        "generation": 17, "uptime": ProcessInfo.processInfo.systemUptime,
        "audioUs": audioUs as Any? ?? NSNull(), "positionUs": scheduler.positionUs,
        "videoPTS": scheduler.videoPTS, "videoFrames": scheduler.videoFrames, "published": output.published,
        "directPublished": output.directPublished, "submittedPrefix": factory.submittedPrefix,
        "frameAgeUs": Int64((ProcessInfo.processInfo.systemUptime - scheduler.selectedUptime) * 1_000_000),
        "maxLagUs": scheduler.maxLagUs, "orderErrors": scheduler.orderErrors, "dropped": diagnostics["total"]!,
        "dropDiagnostics": diagnostics, "timingDiagnostics": timing.snapshot,
        "failures": failureState.0, "audioDiagnostics": failureState.1,
        "engineRunning": factory.engine.isRunning, "nativeAudioUs": nativeAudioUs as Any? ?? NSNull(),
        "candidate": renderer.usesSubmissionAnchor,
        "nativePlaying": factory.nativePlaying, "rendererCount": factory.renderers.count,
        "ledgerBytes": ledger.snapshot.currentBytes, "ledgerPeak": ledger.snapshot.peakBytes,
        "ledgerCategories": Dictionary(uniqueKeysWithValues: ledger.snapshot.categories.map { (String(describing: $0.key), $0.value) }),
        "audioOwnedBytes": renderer.scheduledBytes, "pending": renderer.hasPendingPlayback,
        "modes": factory.output.snapshot, "thermalState": ProcessInfo.processInfo.thermalState.rawValue]
      records.append(row)
      if let directory = env["YL_DECODED_PROBE_DIRECTORY"] {
        let path = URL(fileURLWithPath: directory).appendingPathComponent("rows.jsonl")
        if !FileManager.default.fileExists(atPath: path.path) { FileManager.default.createFile(atPath: path.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: path); defer { try? handle.close() }
        try handle.seekToEnd(); try handle.write(contentsOf: JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]) + Data([10]))
      }
    }
    try startObservedPlayback(probe: factory.failureProbe,
      start: { try instance.activate(); try instance.play() },
      cleanup: { instance.dispose(); timing.stop() }, observe: observe)
    let warmup = ProcessInfo.processInfo.systemUptime
    while (scheduler.videoFrames < 24 || scheduler.positionUs < 2_000_000) && ProcessInfo.processInfo.systemUptime - warmup < 10 {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertGreaterThanOrEqual(scheduler.videoFrames, 24); XCTAssertGreaterThanOrEqual(scheduler.positionUs, 2_000_000)
    let start = ProcessInfo.processInfo.systemUptime
    repeat {
      try observe("playing")
      if ProcessInfo.processInfo.systemUptime - start >= seconds { break }
      if !eventLock.withLock({ failures.isEmpty }) || !factory.nativePlaying { break }
      try await Task.sleep(nanoseconds: 5_000_000_000)
    } while true
    XCTAssertTrue(eventLock.withLock { failures.isEmpty })
    XCTAssertTrue(renderer.usesSubmissionAnchor, "Submission anchoring unexpectedly unavailable (actual modes validated separately)")
    XCTAssertEqual(scheduler.orderErrors, 0); XCTAssertEqual(scheduler.lateFrameDropCount, 0)
    XCTAssertLessThanOrEqual(scheduler.maxLagUs, 100_000)
    instance.dispose(); timing.stop(); try observe("disposed")
    try await Task.sleep(nanoseconds: 2_000_000_000); try observe("disposedLater")
    XCTAssertEqual(ledger.snapshot.currentBytes, 0); XCTAssertFalse(renderer.hasPendingPlayback)
    let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: records, options: [.sortedKeys]), uniformTypeIdentifier: "public.json")
    attachment.name = "decoded-continuity"; attachment.lifetime = .keepAlways; add(attachment)
  }

  func testPCMMarkerCapturePreservesErrorsAcrossBlockBoundaries() throws {
    let markers = IntegrationMarkers()
    let format = try XCTUnwrap(IntegrationPCM().pcmFormat)
    // Encoded values 1...8 correspond to marker IDs 0...7. Swap two
    // samples and insert silence between clean blocks.
    for values in [[0, 1, 2], [3, 4], [0, 6, 5], [7, 8], [0]] {
      let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(values.count)))
      pcm.frameLength = pcm.frameCapacity
      let channel = try XCTUnwrap(pcm.floatChannelData)[0]
      for (index, value) in values.enumerated() { channel[index] = Float(value) / 4194304 }
      markers.consume(pcm)
    }
    XCTAssertEqual(markers.snapshot, ["frames": 8, "interiorZeroFrames": 1, "errors": 2])
    let capture = markers.capture
    XCTAssertEqual(capture["leadingZeros"] as? Int, 1)
    XCTAssertEqual(capture["trailingZeros"] as? Int, 1)
    XCTAssertEqual(capture["markerJumps"] as? Int, 3)
    XCTAssertEqual(capture["lastMarker"] as? Int, 7)
  }

  func testActualTerminalAdapterFrameSequenceMatrix() throws {
    try withMatrixOutputBuffer {
      for candidate in [false, true] {
        for count in [0, 1, 3, 2000] { try runActualAdapter(count: count, candidate: candidate) }
        try runActualAdapter(count: 100, candidate: candidate, starvation: true)
        try runActualAdapter(count: 3, candidate: candidate, pausedEOF: true)
      }
    }
  }

  private func withMatrixOutputBuffer(_ run: () throws -> Void) throws {
    guard ProcessInfo.processInfo.environment["YL_HOSTED_PCM_BUFFER"] == "1" else {
      try run()
      return
    }
    func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
      AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    }
    var deviceKey = address(kAudioHardwarePropertyDefaultOutputDevice)
    var framesKey = address(kAudioDevicePropertyBufferFrameSize)
    var rangeKey = address(kAudioDevicePropertyBufferFrameSizeRange)
    var device = AudioDeviceID(kAudioObjectUnknown), original: UInt32 = 0
    var range = AudioValueRange(), size = UInt32(MemoryLayout<AudioDeviceID>.size)
    let deviceStatus = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),
      &deviceKey, 0, nil, &size, &device)
    size = UInt32(MemoryLayout<UInt32>.size)
    let framesStatus = AudioObjectGetPropertyData(device, &framesKey, 0, nil, &size, &original)
    size = UInt32(MemoryLayout<AudioValueRange>.size)
    let rangeStatus = AudioObjectGetPropertyData(device, &rangeKey, 0, nil, &size, &range)
    var setup = "device=\(deviceStatus) frames=\(framesStatus) range=\(rangeStatus) original=\(original)"
    var changed = false
    let scalarSize = UInt32(MemoryLayout<UInt32>.size)
    if deviceStatus == noErr, framesStatus == noErr, rangeStatus == noErr, original > 0,
       range.mMaximum.isFinite, range.mMaximum > Double(original), original < 4096 {
      var requested = UInt32(min(4096, range.mMaximum))
      let status = AudioObjectSetPropertyData(device, &framesKey, 0, nil, scalarSize, &requested)
      changed = status == noErr
      setup += " requested=\(requested) status=\(status)"
    }
    defer {
      if changed {
        let restore = AudioObjectSetPropertyData(device, &framesKey, 0, nil, scalarSize, &original)
        XCTAssertEqual(restore, noErr, "Restore the hosted device buffer after the matrix")
      }
      let attachment = XCTAttachment(string: setup)
      attachment.name = "hosted-device-buffer"
      attachment.lifetime = .keepAlways
      add(attachment)
    }
    // Each row's render trace independently records the actual slice sizes.
    try run()
  }

  func testActualTerminalAdapterContinuousObservation() throws {
    let env = ProcessInfo.processInfo.environment
    let kind = env["YL_AUDIO_PROBE_KIND"] ?? "short"
    XCTAssertNil(env["MallocStackLogging"]); XCTAssertNil(env["MallocStackLoggingNoCompact"])
    let afterDrain = kind == "resource-drained-1000" || kind == "resource-drained-2000"
    let count = kind == "long" ? 56485 : kind == "resource-drained-1000" ? 1000 :
      kind == "resource" || afterDrain ? 2000 : 8
    try runActualAdapter(count: count, candidate: env["YL_AUDIO_PROBE_ARM"] != "legacy",
      probeDirectory: env["YL_AUDIO_PROBE_DIRECTORY"], resourceProbe: kind == "resource" || afterDrain,
      captureAfterDrain: afterDrain)
  }

  func testActualTerminalAdapterResourceCaptureWaitsForEOF() throws {
    for candidate in [false, true] {
      let row = try runActualAdapter(count: 64, candidate: candidate, resourceProbe: true, captureAfterDrain: true)
      XCTAssertEqual(row["liveHeapCheckpointRequested"] as? Bool, false,
        "Post-drain resource mode must never request heap during playback")
      XCTAssertEqual((row["marker"] as? [String: Int])?["frames"], 65536)
      XCTAssertEqual((row["marker"] as? [String: Int])?["errors"], 0)
    }
  }

  private final class CountingOutputEngine: AVAudioEngine, @unchecked Sendable {
    var outputNodeReads = 0
    override var outputNode: AVAudioOutputNode {
      outputNodeReads += 1
      return super.outputNode
    }
  }

  func testPresentationClockDoesNotReenterEngineOutputNodeGetter() throws {
    let engine = CountingOutputEngine()
    let output = YlSystemAudioOutput(engine: engine)
    defer { output.dispose() }
    let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
    try output.configure(format: format, aligningClockDomains: true)
    let configuredReads = engine.outputNodeReads
    for _ in 0..<5 { _ = output.presentationAudioTime }
    XCTAssertEqual(engine.outputNodeReads, configuredReads,
      "Clock sampling must use the configured singleton instead of reentering the engine graph getter")
  }

  func testActualAudioGraphClockDomains() throws {
    var allRows: [[String: Double]] = []
    for normalized in [false, true] {
      let engine = AVAudioEngine()
      let rows: [[String: Double]] = try autoreleasepool {
        let output = YlSystemAudioOutput(engine: engine)
        defer { output.dispose() }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        try output.configure(format: format, aligningClockDomains: normalized); output.volume = 0; output.rate = 1
        let player = try autoreleasepool { try XCTUnwrap(engine.attachedNodes.compactMap { $0 as? AVAudioPlayerNode }.first) }
        // A single exact PCM interval eliminates container timestamps, packet duration rounding,
        // refills, and completion delivery from the native timeline comparison.
        let frames: AVAudioFrameCount = 48_000 * 75
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        pcm.frameLength = frames
        for channel in 0..<2 { memset(pcm.floatChannelData![channel], 0, Int(frames) * MemoryLayout<Float>.size) }
        output.schedule(.init(payload: pcm, ptsUs: 0, durationUs: 75_000_000,
          byteCount: Int(frames) * 8, generation: 1), completion: {})
        try output.play()
        let outputNode = engine.outputNode
        var rows: [[String: Double]] = []
        for index in 0...30 {
          Thread.sleep(forTimeInterval: 1)
          // Pin the observation to one output render cycle. Player-time conversion
          // and graph getters can span multiple slices on a busy audio device.
          var pair: (AVAudioTime, AVAudioTime)?
          for _ in 0..<8 {
            let before = try XCTUnwrap(outputNode.lastRenderTime)
            let node = try XCTUnwrap(player.lastRenderTime)
            let after = try XCTUnwrap(outputNode.lastRenderTime)
            if before.hostTime == after.hostTime && before.sampleTime == after.sampleTime {
              pair = (node, after)
              break
            }
          }
          let (node, out) = try XCTUnwrap(pair, "Could not sample both nodes in one output render cycle")
          XCTAssertTrue(node.isHostTimeValid); XCTAssertTrue(node.isSampleTimeValid)
          XCTAssertTrue(out.isHostTimeValid); XCTAssertTrue(out.isSampleTimeValid)
          let full = try XCTUnwrap(player.playerTime(forNodeTime: node))
          let hostOnly = try XCTUnwrap(player.playerTime(forNodeTime: AVAudioTime(hostTime: node.hostTime)))
          let production = try XCTUnwrap(output.presentationAudioTime)
          let fullUs = Double(full.sampleTime) * 1_000_000 / full.sampleRate
          let hostOnlyUs = Double(hostOnly.sampleTime) * 1_000_000 / hostOnly.sampleRate
          let nodeHostUs = AVAudioTime.seconds(forHostTime: node.hostTime) * 1_000_000
          let productionHostUs = Double(try XCTUnwrap(production.hostTimeUs))
          let expectedAtProductionHost = fullUs + productionHostUs - nodeHostUs
          let row: [String: Double] = ["normalized": normalized ? 1 : 0, "index": Double(index),
            "outputInputRate": engine.outputNode.inputFormat(forBus: 0).sampleRate,
            "outputHardwareRate": engine.outputNode.outputFormat(forBus: 0).sampleRate, "uptime": ProcessInfo.processInfo.systemUptime,
            "nodeSample": Double(node.sampleTime), "nodeRate": node.sampleRate, "nodeHostUs": nodeHostUs,
            "outputSample": Double(out.sampleTime), "outputRate": out.sampleRate,
            "outputHostUs": AVAudioTime.seconds(forHostTime: out.hostTime) * 1_000_000,
            "fullPlayerUs": fullUs, "hostOnlyPlayerUs": hostOnlyUs, "fullMinusHostOnlyUs": fullUs - hostOnlyUs,
            "productionUs": Double(production.sampleTime) * 1_000_000 / production.sampleRate,
            "productionHostUs": productionHostUs,
            "productionMinusLocalAnchorUs": Double(production.sampleTime) * 1_000_000 / production.sampleRate - expectedAtProductionHost]
          rows.append(row)
        }
        return rows
      }
      // Drain autoreleased attached-node collections before destroying the engine.
      withExtendedLifetime(engine) {}
      allRows.append(contentsOf: rows)
      if normalized {
        let first = try XCTUnwrap(rows.first), last = try XCTUnwrap(rows.last)
        let drift = (last["nodeHostUs"]! - last["outputHostUs"]!) - (first["nodeHostUs"]! - first["outputHostUs"]!)
        XCTAssertLessThan(abs(drift), 20_000, "A common graph format must keep the native node timelines aligned")
      }
    }
    let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: allRows, options: [.sortedKeys]), uniformTypeIdentifier: "public.json")
    attachment.name = "audio-graph-clock-domains"; attachment.lifetime = .keepAlways; add(attachment)
  }

  func testNativeClockAlignmentPreservesChannelsAndRestoresDefault() throws {
    for enabled in [false, true] {
      let driver = TestAudioOutput()
      let renderer = YlAudioRenderer(converter: TestAudioConverter(), output: driver)
      if enabled { renderer.onClockControlBegin = {} }
      try renderer.configure(stream: .init(codec: .dts, sampleRate: 48_000, channelCount: 6,
        magicCookie: Data(), generation: 1))
      XCTAssertEqual(driver.clockAlignmentRequests, [true], "Both legacy/live and timed macOS output must align the mixer")
      XCTAssertEqual(driver.configuredChannels, 2, "DTS keeps its established stereo output policy")
      renderer.dispose()

      let pcmDriver = TestAudioOutput()
      let pcm = LifetimePCMConverter()
      let pcmRenderer = YlAudioRenderer(converter: pcm, output: pcmDriver)
      if enabled { pcmRenderer.onClockControlBegin = {} }
      defer { pcmRenderer.dispose() }
      for rate in [48_000.0, 44_100.0] {
        pcm.format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2))
        try pcmRenderer.configure(stream: .init(codec: .aac, sampleRate: rate, channelCount: 2,
          magicCookie: Data(), generation: 1))
      }
      XCTAssertEqual(pcmDriver.clockAlignmentRequests, [true, true])
      XCTAssertEqual(pcmDriver.configuredRates, [48_000, 44_100])
    }
    let engine = AVAudioEngine()
    try autoreleasepool {
      let output = YlSystemAudioOutput(engine: engine)
      defer { output.dispose() }
      let hardware = engine.outputNode.outputFormat(forBus: 0)
      for channels: AVAudioChannelCount in [1, 2] {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: channels))
        try output.configure(format: format, aligningClockDomains: true)
        XCTAssertEqual(engine.outputNode.inputFormat(forBus: 0).sampleRate, 48_000)
        XCTAssertEqual(engine.outputNode.inputFormat(forBus: 0).channelCount, hardware.channelCount)
        XCTAssertEqual(engine.outputNode.outputFormat(forBus: 0), hardware)
        try output.configure(sampleRate: 48_000, channelCount: Int(channels), aligningClockDomains: true)
        XCTAssertEqual(engine.outputNode.inputFormat(forBus: 0).sampleRate, 48_000)
        XCTAssertEqual(engine.outputNode.inputFormat(forBus: 0).channelCount, hardware.channelCount)
        XCTAssertEqual(engine.outputNode.outputFormat(forBus: 0), hardware)
        try output.configure(format: format)
        XCTAssertEqual(engine.outputNode.inputFormat(forBus: 0).sampleRate, hardware.sampleRate)
        XCTAssertEqual(engine.outputNode.inputFormat(forBus: 0).channelCount, hardware.channelCount)
      }
    }
    withExtendedLifetime(engine) {}
  }

  func testActualTimestampedAudioClockAcrossRatesAndControls() throws {
    let output = YlSystemAudioOutput()
    defer { output.dispose() }
    let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
    try output.configure(format: format, aligningClockDomains: true); output.volume = 0
    var rows: [[String: Any]] = []
    func submit() throws {
      let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 96_000))
      pcm.frameLength = 96_000
      for channel in 0..<2 { memset(pcm.floatChannelData![channel], 0, 96_000 * MemoryLayout<Float>.size) }
      output.schedule(.init(payload: pcm, ptsUs: 0, durationUs: 2_000_000, byteCount: 768_000, generation: 1), completion: {})
    }
    for rate: Float in [0.25, 1, 2, 4] {
      output.reset(); output.rate = rate; try submit(); try output.play()
      for phase in ["playing", "resumed"] {
        Thread.sleep(forTimeInterval: 0.1)
        let before = ProcessInfo.processInfo.systemUptime
        let raw = try XCTUnwrap(output.presentationAudioTime)
        let after = ProcessInfo.processInfo.systemUptime
        let host = try XCTUnwrap(raw.hostTimeUs)
        XCTAssertTrue(raw.sampleRate.isFinite); XCTAssertGreaterThan(raw.sampleRate, 0)
        XCTAssertLessThan(abs(Double(host) / 1_000_000 - after), 0.1)
        rows.append(["rate": rate, "phase": phase, "before": before, "after": after,
          "hostTimeUs": host, "sampleTime": raw.sampleTime, "sampleRate": raw.sampleRate])
        output.pause()
        XCTAssertNil(output.presentationAudioTime)
        if phase == "playing" { try output.play() }
      }
    }
    output.reset(); XCTAssertNil(output.presentationAudioTime)
    output.dispose(); XCTAssertNil(output.presentationAudioTime)
    let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: rows, options: [.sortedKeys]), uniformTypeIdentifier: "public.json")
    attachment.name = "audio-clock-rates-controls"; attachment.lifetime = .keepAlways; add(attachment)
  }

  func testActualSystemOutputClockAfterDisposeIsUnavailable() throws {
    let output = YlSystemAudioOutput()
    XCTAssertNil(output.renderedAudioTime)
    try output.configure(sampleRate: 48000, channelCount: 2)
    output.dispose()
    XCTAssertNil(output.renderedAudioTime)
    output.dispose()
    XCTAssertNil(output.renderedAudioTime)
  }

  private final class ReloadAudioFactory: YlAudioRendererMaking {
    var wrapsCallbacks = true
    var onSubmissionMode: ((YlAudioOutputCompletionMode) -> Void)?
    var entries: [DecodedAudioFactory] = []
    var invalidateNextPlay = false
    var eofProbe: NaturalEOFProbe?
    func makeRenderer(bufferBudget: YlFallbackBufferBudget) -> YlAudioRenderer {
      let entry = DecodedAudioFactory(wrapsCallbacks: wrapsCallbacks)
      entry.output.eofProbe = eofProbe
      entry.output.onSubmissionMode = onSubmissionMode
      entry.output.invalidateOnPlay = invalidateNextPlay
      invalidateNextPlay = false
      entries.append(entry)
      return entry.makeRenderer(bufferBudget: bufferBudget)
    }
  }

  private enum ResourceProbeError: Error { case acknowledgementTimedOut, invalidFixtureDuration, invalidBoundaryMode }

  @MainActor
  private func waitForResourceAcknowledgement(_ exists: () -> Bool, timeout: TimeInterval = 30) async throws {
    let deadline = ProcessInfo.processInfo.systemUptime + timeout
    while !exists() {
      guard ProcessInfo.processInfo.systemUptime < deadline else {
        throw ResourceProbeError.acknowledgementTimedOut
      }
      try await Task.sleep(nanoseconds: 10_000_000)
    }
  }

  @MainActor
  func testResourceAcknowledgementTimeoutStopsBeforePlayback() async throws {
    var proceeded = false
    do {
      try await waitForResourceAcknowledgement({ false }, timeout: 0.01)
      proceeded = true
      XCTFail("Missing ACK must throw before playback can begin")
    } catch ResourceProbeError.acknowledgementTimedOut {}
    XCTAssertFalse(proceeded)
    try await waitForResourceAcknowledgement({ true }, timeout: 0)
  }

  @MainActor
  func testActualDecodedEOFResourceObservation() async throws {
    let env = ProcessInfo.processInfo.environment
    XCTAssertNil(env["MallocStackLogging"]); XCTAssertNil(env["MallocStackLoggingNoCompact"])
    let directory = env["YL_AUDIO_PROBE_DIRECTORY"].map { URL(fileURLWithPath: $0) }
    let arms = directory == nil ? [false, true] : [env["YL_AUDIO_PROBE_ARM"] != "legacy"]
    let expectedSeconds = try XCTUnwrap(Double(env["YL_AUDIO_PROBE_SECONDS"] ?? "4.021"))
    guard expectedSeconds > 0 && expectedSeconds <= 60 else { throw ResourceProbeError.invalidFixtureDuration }
    let boundary = env["YL_AUDIO_PROBE_STOP_BOUNDARY"] ?? "none"
    guard ["none", "hold", "stop"].contains(boundary) else { throw ResourceProbeError.invalidBoundaryMode }
    var configurations: [(candidate: Bool, wraps: Bool, boundary: String)]
    if directory == nil {
      configurations = [true, false].flatMap { wraps in arms.map { ($0, wraps, "none") } }
      configurations += [(false, false, "hold"), (false, false, "stop"), (true, false, "stop")]
    } else {
      configurations = [(arms[0], env["YL_AUDIO_PROBE_CALLBACK_WRAPPING"] != "transparent", boundary)]
    }
    for configuration in configurations {
      let candidate = configuration.candidate, wrapCallbacks = configuration.wraps
      let boundaryMode = configuration.boundary
      if boundaryMode != "none" { XCTAssertFalse(wrapCallbacks) }
      let longHold = env["YL_AUDIO_PROBE_STOP_TIMING"] == "1"
      let holdSeconds: UInt64 = longHold && boundaryMode == "hold" ? 30 : 2
      var boundaryTiming: [String: TimeInterval] = [:]
      var playerStopCalls = 0
      var interventionWaitSeconds: TimeInterval = 0
      let factory = ReloadAudioFactory(), ledger = YlManagedBufferLedger()
      factory.wrapsCallbacks = wrapCallbacks
      let registry = ApplePublicationRegistry(), callbacks = AppleRecordingCallbacks()
      var publicDeltaCount = 0
      // Count frequent progress events without retaining a history proportional to duration.
      callbacks.acknowledge = { [weak callbacks] in
        guard let callbacks else { return }
        publicDeltaCount += callbacks.deltas.count
        callbacks.deltas.removeAll(keepingCapacity: true)
        callbacks.order.removeAll(keepingCapacity: true)
      }
      var playbackStarted: TimeInterval?
      var playbackElapsed: TimeInterval = 0
      let host = YlApplePlayerHost(playerId: 743, suffix: "decoded-resource-743",
        options: .init(decoderPolicy: .systemDefault, audioPolicy: .appManaged, positionUpdateIntervalMs: 50),
        services: registry.services(), callbacks: callbacks, bufferLedger: ledger,
        audioRendererFactory: factory, audioTerminalCandidateEnabled: candidate)
      defer { host.close() }
      try host.attach(); try host.setVolume(volume: 0)
      let defaultFixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("assets/test_media/format_matrix/mkv-avc-aac.mkv")
      let fixture = env["YL_AUDIO_PROBE_FIXTURE"].map { URL(fileURLWithPath: $0) } ?? defaultFixture
      var request = AppleHostFixture.request("decoded-resource", url: fixture.path, format: .matroska, autoplay: false)
      request.source.kind = .file
      let session = try await host.load(request: request)
      let entry = try XCTUnwrap(factory.entries.first), renderer = try XCTUnwrap(entry.renderers.first)
      XCTAssertEqual(renderer.usesSubmissionAnchor, candidate)
      let originalNodes = entry.engine.attachedNodes
      let players = originalNodes.compactMap { $0 as? AVAudioPlayerNode }
      XCTAssertEqual(players.count, 1)
      let nativePlayer = try XCTUnwrap(players.first)
      func probe(_ phase: String, checkpoint: Bool = false) async throws {
        if phase == "intervened" { boundaryTiming["probeEntered"] = ProcessInfo.processInfo.systemUptime }
        // onState appends before its async acknowledgement; let that in-flight
        // acknowledgement finish before freezing the resource observation.
        try await waitForResourceAcknowledgement({ callbacks.deltas.isEmpty && callbacks.order.isEmpty }, timeout: 5)
        if phase == "intervened" { boundaryTiming["recorderSettled"] = ProcessInfo.processInfo.systemUptime }
        if checkpoint {
          XCTAssertFalse(entry.nativePlaying)
          if phase != "configured" {
            XCTAssertEqual(completionTransitions(callbacks.states), 1)
            XCTAssertFalse(renderer.hasPendingPlayback); XCTAssertEqual(renderer.scheduledBytes, 0)
          }
        }
        var info = task_vm_info_data_t()
        var size = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
          pointer.withMemoryRebound(to: integer_t.self, capacity: Int(size)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &size)
          }
        }
        if phase == "intervened" { boundaryTiming["memoryReadFinished"] = ProcessInfo.processInfo.systemUptime }
        var observedModes: [String: Any] = entry.output.snapshot.mapValues { $0 as Any }
        if !wrapCallbacks {
          observedModes["renderedCallbacks"] = NSNull(); observedModes["playedCallbacks"] = NSNull()
        }
        let rowUptime = ProcessInfo.processInfo.systemUptime
        if phase == "intervened" { boundaryTiming["rowCaptured"] = rowUptime }
        let row: [String: Any] = ["phase": phase, "uptime": rowUptime,
          "timingProfile": longHold ? "long-hold-v1" : "short-hold-v1", "boundaryTiming": boundaryTiming,
          "boundaryMode": boundaryMode, "playerStopCalls": playerStopCalls,
          "interventionWaitSeconds": interventionWaitSeconds,
          "attachedNodeCount": entry.engine.attachedNodes.count,
          "playerAttached": entry.engine.attachedNodes.contains(nativePlayer),
          "graphUnchanged": entry.engine.attachedNodes == originalNodes,
          "callbackWrapping": wrapCallbacks ? "wrapped" : "transparent",
          "callbackObservation": wrapCallbacks ? "native-wrapped" : "unobserved",
          "fixtureName": fixture.lastPathComponent, "playbackElapsedSeconds": playbackElapsed,
          "publicDeltaCount": publicDeltaCount, "retainedDeltaCount": callbacks.deltas.count,
          "retainedOrderCount": callbacks.order.count,
          "retainedEventCount": callbacks.states.count + callbacks.frames.count + callbacks.engines.count + callbacks.failures.count + callbacks.retries.count,
          "pid": ProcessInfo.processInfo.processIdentifier, "sessionId": session.sessionId,
          "candidate": candidate, "submissionAnchor": renderer.usesSubmissionAnchor, "pending": renderer.hasPendingPlayback,
          "nativePlaying": entry.nativePlaying, "engineRunning": entry.engine.isRunning,
          "ownedBytes": renderer.scheduledBytes, "ledgerBytes": ledger.snapshot.currentBytes,
          "ledgerPeak": ledger.snapshot.peakBytes, "modes": observedModes,
          "completed": completionTransitions(callbacks.states),
          "firstFrames": callbacks.frames.filter { $0.sessionId == session.sessionId }.count,
          "failures": callbacks.failures.map { $0.failure.code }, "audioDiagnostics": entry.failureProbe.snapshot,
          "rssBytes": status == KERN_SUCCESS ? info.resident_size as Any : NSNull(),
          "footprintBytes": status == KERN_SUCCESS ? info.phys_footprint as Any : NSNull()]
        let data = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = "decoded-resource-\(candidate)-\(phase)"; attachment.lifetime = .keepAlways; add(attachment)
        guard let directory else { return }
        let file = directory.appendingPathComponent("rows.jsonl")
        if !FileManager.default.fileExists(atPath: file.path) { FileManager.default.createFile(atPath: file.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd(); try handle.write(contentsOf: data + Data([10])); try handle.close()
        if checkpoint {
          let ack = directory.appendingPathComponent(phase + ".ack")
          try await waitForResourceAcknowledgement({ FileManager.default.fileExists(atPath: ack.path) })
        }
      }
      try await probe("configured", checkpoint: true)
      playbackStarted = ProcessInfo.processInfo.systemUptime
      try await host.play(command: .init(sessionId: session.sessionId))
      // Reducer completion precedes the asynchronously queued public state.
      // Keep the original deadline while waiting for the boundary asserted below.
      try await AppleHostCharacterizations.waitFor({
        host.initialState.status == .completed && callbacks.states.contains { $0.status == .completed }
      }, timeout: expectedSeconds + 10)
      playbackElapsed = ProcessInfo.processInfo.systemUptime - (playbackStarted ?? 0)
      XCTAssertEqual(completionTransitions(callbacks.states), 1)
      XCTAssertTrue(callbacks.failures.isEmpty)
      XCTAssertFalse(renderer.hasPendingPlayback); XCTAssertEqual(renderer.scheduledBytes, 0)
      let modes = entry.output.snapshot
      if wrapCallbacks {
        XCTAssertEqual(modes["renderedSubmissions"], modes["renderedCallbacks"])
        XCTAssertEqual(modes["playedSubmissions"], modes["playedCallbacks"])
      } else {
        // Counters must not run in transparent mode; no claim of zero native callbacks.
        XCTAssertEqual(modes["renderedCallbacks"], 0); XCTAssertEqual(modes["playedCallbacks"], 0)
      }
      XCTAssertEqual(callbacks.frames.filter { $0.sessionId == session.sessionId }.count, 1)
      if candidate {
        XCTAssertEqual(modes["playedSubmissions"], 1); XCTAssertGreaterThan(modes["renderedSubmissions", default: 0], 1)
      } else {
        XCTAssertEqual(modes["renderedSubmissions"], 0); XCTAssertGreaterThan(modes["playedSubmissions", default: 0], 1)
      }
      try await probe("completed")
      // Quiesce only after natural completion; retain the graph for the drained heap.
      renderer.pause()
      try await probe("drained", checkpoint: true)
      if boundaryMode != "none" {
        boundaryTiming["ackReturned"] = ProcessInfo.processInfo.systemUptime
        let waitStarted = ProcessInfo.processInfo.systemUptime
        boundaryTiming["sleepStarted"] = waitStarted
        try await Task.sleep(nanoseconds: holdSeconds * 1_000_000_000)
        let waitFinished = ProcessInfo.processInfo.systemUptime
        boundaryTiming["sleepFinished"] = waitFinished
        interventionWaitSeconds = waitFinished - waitStarted
        boundaryTiming["actionStarted"] = ProcessInfo.processInfo.systemUptime
        if boundaryMode == "stop" { nativePlayer.stop() }
        boundaryTiming["actionFinished"] = ProcessInfo.processInfo.systemUptime
        if boundaryMode == "stop" { playerStopCalls += 1 }
        XCTAssertEqual(playerStopCalls, boundaryMode == "stop" ? 1 : 0)
        XCTAssertTrue(entry.engine.isRunning)
        XCTAssertEqual(entry.engine.attachedNodes, originalNodes)
        XCTAssertEqual(entry.output.snapshot, modes)
        XCTAssertFalse(renderer.hasPendingPlayback); XCTAssertEqual(renderer.scheduledBytes, 0)
        boundaryTiming["assertionsFinished"] = ProcessInfo.processInfo.systemUptime
        try await probe("intervened", checkpoint: true)
      }
      host.close()
      XCTAssertFalse(entry.engine.attachedNodes.contains(nativePlayer))
      XCTAssertFalse(entry.engine.isRunning); XCTAssertEqual(ledger.snapshot.currentBytes, 0)
      try await probe("disposed", checkpoint: true)
      try await Task.sleep(nanoseconds: 2_000_000_000)
      XCTAssertEqual(entry.output.snapshot, modes)
      XCTAssertEqual(ledger.snapshot.currentBytes, 0); XCTAssertTrue(callbacks.failures.isEmpty)
      try await probe("disposedLater")
    }
  }

  // onState is a complete snapshot, not a one-shot completion event. Count entry
  // into completed, preserving replay/new-session edges and every publication.
  private struct CompletionTransitions {
    var count = 0
    private var previous: (String?, ApplePlaybackStatus)?
    mutating func observe(_ state: AppleStateMessage) {
      if state.status == .completed && (previous == nil || previous!.0 != state.sessionId || previous!.1 != .completed) {
        count += 1
      }
      previous = (state.sessionId, state.status)
    }
  }
  private func completionTransitions(_ states: [AppleStateMessage]) -> Int {
    var result = CompletionTransitions()
    for state in states { result.observe(state) }
    return result.count
  }

  private final class LifecycleCounters: ApplePlayerFlutterApiProtocol {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    private var completions = CompletionTransitions()
    func record(_ key: String) { lock.withLock { counts[key, default: 0] += 1 } }
    var snapshot: [String: Int] { lock.withLock { counts } }
    func onNetworkBytesReceived(loadRequestId: String, bytes: Int64?) async throws {}
    func onState(state: AppleStateMessage) async throws {
      lock.withLock {
        counts["publications", default: 0] += 1
        completions.observe(state)
        counts["completed"] = completions.count
      }
    }
    func onStateDelta(delta: AppleStateDeltaMessage) async throws { record("publications") }
    func onFirstFrame(event: AppleFirstFrameMessage) async throws { record("publications"); record("firstFrames") }
    func onRetryScheduled(event: AppleRetryScheduledMessage) async throws { record("publications"); record("retries") }
    func onEngineChanged(event: AppleEngineChangedMessage) async throws { record("publications") }
    func onPlaybackFailed(event: ApplePlaybackFailedMessage) async throws { record("publications"); record("failures") }
  }

  @MainActor
  func testLifecycleCountsCompletionTransitionsAcrossRepeatedSnapshotsReplayAndSessions() async throws {
    let fixture = AppleHostFixture(); defer { fixture.host.close() }
    let counters = LifecycleCounters()
    var state = fixture.host.initialState
    state.sessionId = "first"; state.status = .completed
    for _ in 0..<3 { try await counters.onState(state: state) }
    XCTAssertEqual(counters.snapshot["completed"], 1)
    state.status = .playing; try await counters.onState(state: state)
    state.status = .completed; try await counters.onState(state: state)
    XCTAssertEqual(counters.snapshot["completed"], 2)
    state.sessionId = "second"; try await counters.onState(state: state)
    XCTAssertEqual(counters.snapshot["completed"], 3)
    XCTAssertEqual(counters.snapshot["publications"], 6)
  }

  @MainActor
  func testLifecycleCheckpointReadsCountersAfterLateEvents() async throws {
    let counters = LifecycleCounters()
    let before = counters.snapshot
    let late = Task { @MainActor in
      try await Task.sleep(nanoseconds: 10_000_000)
      for key in ["completed", "firstFrames", "failures", "playedSubmissions", "renderedSubmissions", "publications"] { counters.record(key) }
    }
    try await late.value
    let after = counters.snapshot
    for key in ["completed", "firstFrames", "failures", "playedSubmissions", "renderedSubmissions", "publications"] {
      XCTAssertEqual(before[key, default: 0], 0)
      XCTAssertEqual(after[key, default: 0], 1, "A post-settlement read must see late \(key)")
    }
  }

  @MainActor
  func testActualDecodedRepeatedLifecycleResources() async throws {
    let env = ProcessInfo.processInfo.environment
    XCTAssertNil(env["MallocStackLogging"]); XCTAssertNil(env["MallocStackLoggingNoCompact"])
    let directory = env["YL_AUDIO_PROBE_DIRECTORY"].map { URL(fileURLWithPath: $0) }
    let arms = directory == nil ? [false, true] : [env["YL_AUDIO_PROBE_ARM"] == "candidate"]
    let kinds = directory == nil ? ["seek", "load-close"] : [env["YL_AUDIO_LIFECYCLE_KIND"] ?? "invalid"]
    let rounds = directory == nil ? 2 : 6
    let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("assets/test_media/format_matrix/mkv-avc-aac.mkv")
    for candidate in arms { for kind in kinds {
      guard ["seek", "load-close"].contains(kind) else { throw ResourceProbeError.invalidBoundaryMode }
      let ledger = YlManagedBufferLedger()
      let counters = LifecycleCounters(), registry = ApplePublicationRegistry()
      var sessions = 0
      weak var retiredEntry: DecodedAudioFactory?
      func observe(_ phase: String, cycle: Int, entry: DecodedAudioFactory? = nil) async throws {
        let before = counters.snapshot, framesBefore = registry.positivePublicFrames
        try await Task.sleep(nanoseconds: 2_000_000_000)
        let renderer = entry?.renderers.first
        let live = counters.snapshot
        for key in ["completed", "firstFrames", "failures", "retries", "playedSubmissions", "renderedSubmissions"] {
          XCTAssertEqual(live[key, default: 0], before[key, default: 0], "Late event during settlement: \(key)")
        }
        XCTAssertEqual(registry.positivePublicFrames, framesBefore)
        XCTAssertFalse(entry?.nativePlaying ?? false)
        XCTAssertFalse(renderer?.hasPendingPlayback ?? false)
        XCTAssertEqual(renderer?.scheduledBytes ?? 0, 0)
        if entry == nil { XCTAssertNil(retiredEntry); XCTAssertEqual(ledger.snapshot.currentBytes, 0) }
        let row: [String: Any] = ["phase": phase, "cycle": cycle, "rounds": rounds,
          "pid": ProcessInfo.processInfo.processIdentifier, "uptime": ProcessInfo.processInfo.systemUptime,
          "candidate": candidate, "kind": kind, "completed": live["completed", default: 0], "firstFrames": live["firstFrames", default: 0],
          "sessions": sessions, "playedSubmissions": live["playedSubmissions", default: 0], "renderedSubmissions": live["renderedSubmissions", default: 0],
          "videoFrames": registry.positivePublicFrames, "failures": live["failures", default: 0],
          "publications": live["publications", default: 0], "retries": live["retries", default: 0],
          "callbackObservation": "unobserved", "playedCallbacks": NSNull(), "renderedCallbacks": NSNull(),
          "nativePlaying": entry?.nativePlaying ?? false, "pending": renderer?.hasPendingPlayback ?? false,
          "ownedBytes": renderer?.scheduledBytes ?? 0, "ledgerBytes": ledger.snapshot.currentBytes,
          "retiredEntryAlive": retiredEntry != nil, "activeGraph": entry != nil,
          "attachedNodes": entry?.engine.attachedNodes.count ?? 0,
          "engineRunning": entry?.engine.isRunning ?? false,
          "submissionAnchor": renderer?.usesSubmissionAnchor ?? false]
        let data = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = "lifecycle-resource-\(candidate)-\(kind)-\(phase)"; attachment.lifetime = .keepAlways; add(attachment)
        guard let directory else { return }
        let file = directory.appendingPathComponent("rows.jsonl")
        if !FileManager.default.fileExists(atPath: file.path) { FileManager.default.createFile(atPath: file.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd(); try handle.write(contentsOf: data + Data([10])); try handle.close()
        if ["baseline", "cycle1", "cycle3", "cycle6", "disposed"].contains(phase) {
          try await waitForResourceAcknowledgement({ FileManager.default.fileExists(atPath: directory.appendingPathComponent(phase + ".ack").path) })
        }
      }
      func playHost(passes: Int, firstCycle: Int) async throws {
        let factory = ReloadAudioFactory(); factory.wrapsCallbacks = false
        factory.onSubmissionMode = { mode in
          counters.record(mode == .playedBack ? "playedSubmissions" : "renderedSubmissions")
        }
        let host = YlApplePlayerHost(playerId: Int64(751 + firstCycle), suffix: "lifecycle-resource-\(firstCycle)",
          options: .init(decoderPolicy: .systemDefault, audioPolicy: .appManaged, positionUpdateIntervalMs: 50),
          services: registry.services(), callbacks: counters, bufferLedger: ledger,
          audioRendererFactory: factory, audioTerminalCandidateEnabled: candidate)
        defer { host.close() }
        try host.attach(); try host.setVolume(volume: 0)
        var request = AppleHostFixture.request("lifecycle-resource", url: fixture.path, format: .matroska, autoplay: false)
        request.source.kind = .file
        let session = try await host.load(request: request); sessions += 1
        let entry = try XCTUnwrap(factory.entries.first), renderer = try XCTUnwrap(entry.renderers.first)
        let nodes = entry.engine.attachedNodes
        let native = try XCTUnwrap(nodes.compactMap { $0 as? AVAudioPlayerNode }.first)
        for pass in 0..<passes {
          let cycle = firstCycle + pass
          if pass > 0 { try host.seekTo(command: .init(sessionId: session.sessionId, positionMs: 0)) }
          let previousFrames = registry.positivePublicFrames
          try await host.play(command: .init(sessionId: session.sessionId))
          try await AppleHostCharacterizations.waitFor({
            host.initialState.timeline.positionMs >= 200 && (entry.output.renderedAudioTime?.sampleTime ?? 0) > 0
          }, timeout: 5)
          try await AppleHostCharacterizations.waitFor({ host.initialState.status == .completed }, timeout: 10)
          try await waitForResourceAcknowledgement({ counters.snapshot["completed", default: 0] == cycle }, timeout: 5)
          XCTAssertEqual(counters.snapshot["firstFrames", default: 0], sessions)
          XCTAssertGreaterThan(registry.positivePublicFrames, previousFrames)
          XCTAssertEqual(counters.snapshot["failures", default: 0], 0)
          XCTAssertFalse(renderer.hasPendingPlayback); XCTAssertEqual(renderer.scheduledBytes, 0)
          XCTAssertEqual(renderer.usesSubmissionAnchor, candidate)
          let modes = entry.output.snapshot
          let expectedPlayed = candidate ? pass + 1 : modes["playedSubmissions", default: 0]
          XCTAssertEqual(modes["playedSubmissions"], expectedPlayed)
          if candidate { XCTAssertGreaterThan(modes["renderedSubmissions", default: 0], pass + 1) }
          else { XCTAssertEqual(modes["renderedSubmissions"], 0); XCTAssertGreaterThan(expectedPlayed, 1) }
          native.pause() // Sampling-only intervention after software drain, no direct stop.
          XCTAssertEqual(host.sessionId, session.sessionId); XCTAssertEqual(factory.entries.count, 1)
          XCTAssertEqual(entry.engine.attachedNodes, nodes)
          if kind == "seek" { try await observe("cycle\(cycle)", cycle: cycle, entry: entry) }
        }
        host.close(); host.close()
        XCTAssertEqual(ledger.snapshot.currentBytes, 0); XCTAssertFalse(entry.engine.isRunning)
        XCTAssertFalse(entry.engine.attachedNodes.contains(native))
        retiredEntry = entry
      }
      try await observe("baseline", cycle: 0)
      if kind == "seek" { try await playHost(passes: rounds, firstCycle: 1) }
      else {
        for cycle in 1...rounds {
          try await playHost(passes: 1, firstCycle: cycle)
          try await observe("cycle\(cycle)", cycle: cycle)
        }
      }
      try await observe("disposed", cycle: rounds)
      try await observe("disposedLater", cycle: rounds)
    } }
  }

  @MainActor
  func testActualDecodedLegacyEOFStopSeekReplay() async throws {
    try await verifyEOFStopSeekReplay(candidate: false)
  }

  @MainActor
  func testActualDecodedCandidateEOFStopSeekReplay() async throws {
    try await verifyEOFStopSeekReplay(candidate: true)
  }

  @MainActor
  func testActualDecodedLegacyEOFSeekReplayWithoutManualStop() async throws {
    try await verifyEOFStopSeekReplay(candidate: false, stopBeforeSeek: false)
  }

  @MainActor
  func testActualDecodedCandidateEOFSeekReplayWithoutManualStop() async throws {
    try await verifyEOFStopSeekReplay(candidate: true, stopBeforeSeek: false)
  }

  @MainActor
  private func verifyEOFStopSeekReplay(candidate: Bool, stopBeforeSeek: Bool = true) async throws {
    let factory = ReloadAudioFactory(), ledger = YlManagedBufferLedger()
    factory.wrapsCallbacks = false
    let registry = ApplePublicationRegistry(), callbacks = AppleRecordingCallbacks()
    let host = YlApplePlayerHost(playerId: 745, suffix: "eof-replay-745",
      options: .init(decoderPolicy: .systemDefault, audioPolicy: .appManaged, positionUpdateIntervalMs: 50),
      services: registry.services(), callbacks: callbacks, bufferLedger: ledger,
      audioRendererFactory: factory, audioTerminalCandidateEnabled: candidate)
    defer { host.close(); factory.entries.forEach { $0.output.capturedPlayedCompletion = nil } }
    try host.attach(); try host.setVolume(volume: 0)
    let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("assets/test_media/format_matrix/mkv-avc-aac.mkv")
    var request = AppleHostFixture.request("eof-replay", url: fixture.path, format: .matroska, autoplay: false)
    request.source.kind = .file
    let session = try await host.load(request: request)
    let entry = try XCTUnwrap(factory.entries.first), renderer = try XCTUnwrap(entry.renderers.first)
    let nodes = entry.engine.attachedNodes
    let players = nodes.compactMap { $0 as? AVAudioPlayerNode }
    XCTAssertEqual(players.count, 1)
    let native = try XCTUnwrap(players.first)
    entry.output.captureNextPlayedCompletion = true
    var observations: [[String: Any]] = []
    var completedCount = 0
    func completions() -> Int { callbacks.states.filter { $0.status == .completed }.count }
    for (cycle, target) in [Int64(0), 0, 2000].enumerated() {
      let before = entry.output.snapshot
      let framesBefore = registry.positivePublicFrames
      if cycle > 0 {
        let stopStart = ProcessInfo.processInfo.systemUptime
        if stopBeforeSeek { native.stop() }
        let stopSeconds = ProcessInfo.processInfo.systemUptime - stopStart
        XCTAssertEqual(entry.engine.attachedNodes, nodes); XCTAssertTrue(entry.engine.isRunning)
        if stopBeforeSeek { XCTAssertFalse(native.isPlaying) }
        try host.seekTo(command: .init(sessionId: session.sessionId, positionMs: target))
        XCTAssertEqual(host.initialState.status, .paused)
        let late = try XCTUnwrap(entry.output.capturedPlayedCompletion)
        late(); late()
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(completions(), completedCount)
        XCTAssertEqual(host.initialState.status, .paused)
        XCTAssertTrue(callbacks.failures.isEmpty)
        observations.append(["phase": "seek", "cycle": cycle, "targetMs": target,
          "manualStop": stopBeforeSeek, "stopSeconds": stopBeforeSeek ? stopSeconds as Any : NSNull(),
          "completedAfterRetiredCallback": completions()])
      }
      try await host.play(command: .init(sessionId: session.sessionId))
      try await AppleHostCharacterizations.waitFor({
        (entry.output.renderedAudioTime?.sampleTime ?? 0) > 0 &&
          host.initialState.timeline.positionMs >= target + 200
      }, timeout: 5)
      let position = host.initialState.timeline.positionMs
      let audioTime = try XCTUnwrap(entry.output.renderedAudioTime).sampleTime
      if cycle > 0 { entry.output.capturedPlayedCompletion?() }
      try await AppleHostCharacterizations.waitFor({ host.initialState.timeline.positionMs >= position + 200 }, timeout: 3)
      let advancedAudioTime = try XCTUnwrap(entry.output.renderedAudioTime).sampleTime
      XCTAssertGreaterThan(advancedAudioTime, audioTime)
      XCTAssertGreaterThan(registry.positivePublicFrames, framesBefore, "Replay must publish real video frames")
      XCTAssertEqual(completions(), completedCount)
      XCTAssertEqual(host.initialState.status, .playing)
      XCTAssertEqual(host.sessionId, session.sessionId)
      XCTAssertEqual(factory.entries.count, 1, "Seek/replay must reuse the same native output")
      XCTAssertEqual(entry.engine.attachedNodes, nodes)
      XCTAssertEqual(renderer.usesSubmissionAnchor, candidate)
      let expectedCompletedCount = completedCount + 1
      // The state snapshot updates before the outbound MainActor callback runs.
      // Wait for both under the same deadline; missing/duplicate events still fail.
      try await AppleHostCharacterizations.waitFor({
        host.initialState.status == .completed && completions() == expectedCompletedCount
      }, timeout: 10)
      completedCount = expectedCompletedCount
      XCTAssertEqual(completions(), completedCount)
      XCTAssertEqual(callbacks.frames.filter { $0.sessionId == session.sessionId }.count, 1,
        "First-frame publication is once per session, including replay")
      XCTAssertTrue(callbacks.failures.isEmpty)
      XCTAssertFalse(renderer.hasPendingPlayback); XCTAssertEqual(renderer.scheduledBytes, 0)
      XCTAssertEqual(renderer.usesSubmissionAnchor, candidate)
      let after = entry.output.snapshot
      let played = after["playedSubmissions", default: 0] - before["playedSubmissions", default: 0]
      let rendered = after["renderedSubmissions", default: 0] - before["renderedSubmissions", default: 0]
      if candidate { XCTAssertEqual(played, 1); XCTAssertGreaterThan(rendered, 1) }
      else { XCTAssertGreaterThan(played, 1); XCTAssertEqual(rendered, 0) }
      observations.append(["phase": "completed", "cycle": cycle, "targetMs": target,
        "positionBeforeMs": position, "positionAfterMs": host.initialState.timeline.positionMs,
        "videoFramesBefore": framesBefore, "videoFramesAfter": registry.positivePublicFrames,
        "audioSampleBefore": audioTime, "audioSampleAfter": advancedAudioTime,
        "playedSubmissions": played, "renderedSubmissions": rendered,
        "completed": completions(), "firstFrames": callbacks.frames.count,
        "submissionAnchor": renderer.usesSubmissionAnchor, "ownedBytes": renderer.scheduledBytes,
        "pending": renderer.hasPendingPlayback])
    }
    host.close(); host.close()
    try await Task.sleep(nanoseconds: 150_000_000)
    func counts() -> [Int] { [callbacks.states.count, callbacks.deltas.count, callbacks.frames.count,
                            callbacks.failures.count, callbacks.engines.count, callbacks.retries.count] }
    let closedCounts = counts(), closedModes = entry.output.snapshot
    let closedFrames = registry.positivePublicFrames
    entry.output.capturedPlayedCompletion?(); entry.output.capturedPlayedCompletion?()
    try await Task.sleep(nanoseconds: 150_000_000)
    XCTAssertEqual(counts(), closedCounts); XCTAssertEqual(entry.output.snapshot, closedModes)
    XCTAssertEqual(registry.positivePublicFrames, closedFrames)
    XCTAssertEqual(ledger.snapshot.currentBytes, 0); XCTAssertEqual(renderer.scheduledBytes, 0)
    XCTAssertFalse(renderer.hasPendingPlayback); XCTAssertFalse(entry.engine.isRunning)
    XCTAssertFalse(entry.engine.attachedNodes.contains(native)); XCTAssertTrue(host.disposed)
    let data = try JSONSerialization.data(withJSONObject: ["candidate": candidate,
      "sessionId": session.sessionId, "outputsCreated": factory.entries.count,
      "manualStop": stopBeforeSeek, "observations": observations, "ledgerAfterClose": ledger.snapshot.currentBytes,
      "publicationsBeforeLateCallback": closedCounts, "publicationsAfterLateCallback": counts(),
      "callbackObservation": "unobserved", "productionAdmission": false,
      "audioDiagnostics": entry.failureProbe.snapshot], options: [.sortedKeys])
    let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
    attachment.name = "decoded-eof-replay-\(candidate)-manual-stop-\(stopBeforeSeek)"; attachment.lifetime = .keepAlways; add(attachment)
  }

  @MainActor
  func testActualDecodedLegacyEOFSuspendResumeDoesNotAutoplay() async throws {
    try await verifyEOFSuspendResume(candidate: false)
  }

  @MainActor
  func testActualDecodedCandidateEOFSuspendResumeDoesNotAutoplay() async throws {
    try await verifyEOFSuspendResume(candidate: true)
  }

  @MainActor
  private func verifyEOFSuspendResume(candidate: Bool) async throws {
    let factory = ReloadAudioFactory(), ledger = YlManagedBufferLedger()
    factory.wrapsCallbacks = false
    let registry = ApplePublicationRegistry(), callbacks = AppleRecordingCallbacks()
    let host = YlApplePlayerHost(playerId: 747, suffix: "eof-background-747",
      options: .init(decoderPolicy: .systemDefault, audioPolicy: .appManaged, positionUpdateIntervalMs: 50),
      services: registry.services(), callbacks: callbacks, bufferLedger: ledger,
      audioRendererFactory: factory, audioTerminalCandidateEnabled: candidate)
    defer { host.close(); factory.entries.forEach { $0.output.capturedPlayedCompletion = nil } }
    try host.attach(); try host.setVolume(volume: 0)
    let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("assets/test_media/format_matrix/mkv-avc-aac.mkv")
    var request = AppleHostFixture.request("eof-background", url: fixture.path, format: .matroska, autoplay: false)
    request.source.kind = .file
    let session = try await host.load(request: request)
    let retired = try XCTUnwrap(factory.entries.first), oldRenderer = try XCTUnwrap(retired.renderers.first)
    retired.output.captureNextPlayedCompletion = true
    try await host.play(command: .init(sessionId: session.sessionId))
    // Public state is delivered asynchronously after the internal transition.
    try await AppleHostCharacterizations.waitFor({
      host.initialState.status == .completed && callbacks.states.contains { $0.status == .completed }
    }, timeout: 10)
    func completions() -> Int { completionTransitions(callbacks.states) }
    XCTAssertEqual(completions(), 1); XCTAssertFalse(host.playbackIntent)
    // Traffic refresh and explicit reads may republish the completed snapshot.
    // Preserve every publication while counting the EOF transition only once.
    let snapshotsAtEOF = callbacks.states.filter { $0.status == .completed }.count
    host.refreshState(); host.refreshState()
    try await AppleHostCharacterizations.waitFor({
      callbacks.states.filter { $0.status == .completed }.count >= snapshotsAtEOF + 2
    })
    XCTAssertEqual(completions(), 1)
    XCTAssertFalse(oldRenderer.hasPendingPlayback); XCTAssertEqual(oldRenderer.scheduledBytes, 0)
    XCTAssertEqual(oldRenderer.usesSubmissionAnchor, candidate)
    let atEOF = retired.output.snapshot
    if candidate { XCTAssertEqual(atEOF["playedSubmissions"], 1); XCTAssertGreaterThan(atEOF["renderedSubmissions", default: 0], 1) }
    else { XCTAssertEqual(atEOF["renderedSubmissions"], 0); XCTAssertGreaterThan(atEOF["playedSubmissions", default: 0], 1) }
    let late = try XCTUnwrap(retired.output.capturedPlayedCompletion)
    let eofPosition = host.initialState.timeline.positionMs
    host.suspend(); host.suspend()
    XCTAssertFalse(host.isActive); XCTAssertFalse(retired.engine.isRunning)
    XCTAssertFalse(retired.engine.attachedNodes.contains { $0 is AVAudioPlayerNode })
    XCTAssertEqual(ledger.snapshot.currentBytes, 0)
    late(); late()
    try await Task.sleep(nanoseconds: 150_000_000)
    XCTAssertEqual(completions(), 1); XCTAssertTrue(callbacks.failures.isEmpty)
    host.resume(); host.resume()
    try await AppleHostCharacterizations.waitFor({ host.isActive && host.initialState.status == .paused }, timeout: 10)
    XCTAssertEqual(host.sessionId, session.sessionId)
    XCTAssertEqual(factory.entries.count, 2, "Foreground reuses session but rebuilds retired output once")
    let fresh = try XCTUnwrap(factory.entries.last), renderer = try XCTUnwrap(fresh.renderers.first)
    XCTAssertFalse(fresh === retired); XCTAssertFalse(host.playbackIntent)
    XCTAssertFalse(fresh.nativePlaying); XCTAssertEqual(completions(), 1)
    XCTAssertGreaterThanOrEqual(host.initialState.timeline.positionMs, eofPosition - 100)
    try await Task.sleep(nanoseconds: 150_000_000)
    let pausedPosition = host.initialState.timeline.positionMs
    let pausedModes = fresh.output.snapshot
    let pausedFrames = registry.positivePublicFrames
    late(); late()
    try await Task.sleep(nanoseconds: 200_000_000)
    XCTAssertEqual(host.initialState.status, .paused); XCTAssertFalse(host.playbackIntent)
    XCTAssertEqual(host.initialState.timeline.positionMs, pausedPosition)
    XCTAssertFalse(fresh.nativePlaying); XCTAssertEqual(fresh.output.snapshot, pausedModes)
    XCTAssertEqual(registry.positivePublicFrames, pausedFrames)
    XCTAssertEqual(completions(), 1); XCTAssertTrue(callbacks.failures.isEmpty)
    XCTAssertEqual(retired.output.snapshot, atEOF)
    let beforeReplay = fresh.output.snapshot
    try host.seekTo(command: .init(sessionId: session.sessionId, positionMs: 0))
    XCTAssertEqual(host.initialState.status, .paused)
    late()
    try await host.play(command: .init(sessionId: session.sessionId))
    try await AppleHostCharacterizations.waitFor({
      (fresh.output.renderedAudioTime?.sampleTime ?? 0) > 0 && host.initialState.timeline.positionMs >= 200
    }, timeout: 5)
    let position = host.initialState.timeline.positionMs
    let audioTime = try XCTUnwrap(fresh.output.renderedAudioTime).sampleTime
    late()
    try await AppleHostCharacterizations.waitFor({ host.initialState.timeline.positionMs >= position + 200 }, timeout: 3)
    let advancedAudioTime = try XCTUnwrap(fresh.output.renderedAudioTime).sampleTime
    XCTAssertGreaterThan(advancedAudioTime, audioTime)
    XCTAssertGreaterThan(registry.positivePublicFrames, pausedFrames)
    XCTAssertEqual(completions(), 1); XCTAssertEqual(host.initialState.status, .playing)
    XCTAssertTrue(callbacks.failures.isEmpty); XCTAssertEqual(renderer.usesSubmissionAnchor, candidate)
    try await AppleHostCharacterizations.waitFor({
      host.initialState.status == .completed && completions() >= 2
    }, timeout: 10)
    XCTAssertEqual(completions(), 2,
      "states=\(callbacks.states.map { "\($0.sequence):\($0.revision):\($0.status):\($0.timeline.positionMs)" })")
    XCTAssertEqual(callbacks.frames.count, 1)
    XCTAssertTrue(callbacks.frames.allSatisfy { $0.sessionId == session.sessionId })
    XCTAssertEqual(host.sessionId, session.sessionId); XCTAssertEqual(factory.entries.count, 2)
    XCTAssertFalse(renderer.hasPendingPlayback); XCTAssertEqual(renderer.scheduledBytes, 0)
    XCTAssertFalse(retired.engine.isRunning); XCTAssertEqual(retired.output.snapshot, atEOF)
    XCTAssertTrue(callbacks.failures.isEmpty)
    let afterReplay = fresh.output.snapshot
    let played = afterReplay["playedSubmissions", default: 0] - beforeReplay["playedSubmissions", default: 0]
    let rendered = afterReplay["renderedSubmissions", default: 0] - beforeReplay["renderedSubmissions", default: 0]
    if candidate { XCTAssertEqual(played, 1); XCTAssertGreaterThan(rendered, 1) }
    else { XCTAssertGreaterThan(played, 1); XCTAssertEqual(rendered, 0) }
    XCTAssertEqual(renderer.usesSubmissionAnchor, candidate)
    host.close(); host.close()
    try await Task.sleep(nanoseconds: 150_000_000)
    func publications() -> [Int] { [callbacks.states.count, callbacks.deltas.count, callbacks.frames.count,
      callbacks.failures.count, callbacks.engines.count, callbacks.retries.count, registry.positivePublicFrames] }
    let beforeLate = publications()
    late(); late(); host.resume()
    try await Task.sleep(nanoseconds: 200_000_000)
    XCTAssertEqual(publications(), beforeLate); XCTAssertEqual(fresh.output.snapshot, afterReplay)
    XCTAssertTrue(host.disposed); XCTAssertEqual(ledger.snapshot.currentBytes, 0)
    XCTAssertEqual(renderer.scheduledBytes, 0); XCTAssertFalse(renderer.hasPendingPlayback)
    XCTAssertTrue(factory.entries.allSatisfy { !$0.engine.isRunning && !$0.engine.attachedNodes.contains { $0 is AVAudioPlayerNode } })
    let data = try JSONSerialization.data(withJSONObject: ["candidate": candidate,
      "sessionId": session.sessionId, "outputsCreated": factory.entries.count,
      "initialModes": atEOF, "replayPlayedSubmissions": played, "replayRenderedSubmissions": rendered,
      "eofPositionMs": eofPosition, "foregroundPausedPositionMs": pausedPosition,
      "positionBeforeMs": position, "audioSampleBefore": audioTime, "audioSampleAfter": advancedAudioTime,
      "framesBeforeReplay": pausedFrames, "framesAfterReplay": registry.positivePublicFrames,
      "completed": completions(), "firstFrames": callbacks.frames.count,
      "completedSnapshots": callbacks.states.filter { $0.status == .completed }.count,
      "ledgerAfterClose": ledger.snapshot.currentBytes,
      "publicationsBeforeLateCallback": beforeLate, "publicationsAfterLateCallback": publications(),
      "callbackObservation": "unobserved", "productionAdmission": false,
      "audioDiagnostics": factory.entries.map { $0.failureProbe.snapshot }], options: [.sortedKeys])
    let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
    attachment.name = "decoded-eof-background-\(candidate)"; attachment.lifetime = .keepAlways; add(attachment)
  }

  @MainActor
  func testActualDecodedNaturalEOFFollowsNativeTailAndResourceRelease() async throws {
    try await verifyNaturalEOF(holdTail: false)
  }

  @MainActor
  func testActualDecodedEOFWaitsForHeldTailAndPausedResume() async throws {
    try await verifyNaturalEOF(holdTail: true)
  }

  @MainActor
  private func verifyNaturalEOF(holdTail: Bool) async throws {
    let probe = NaturalEOFProbe(hold: holdTail), factory = ReloadAudioFactory()
    factory.eofProbe = probe
    let ledger = YlManagedBufferLedger(), registry = ApplePublicationRegistry(), callbacks = AppleRecordingCallbacks()
    let host = YlApplePlayerHost(playerId: 741, suffix: "natural-eof-741",
      options: .init(decoderPolicy: .systemDefault, audioPolicy: .appManaged, positionUpdateIntervalMs: 50),
      services: registry.services(), callbacks: callbacks, bufferLedger: ledger,
      audioRendererFactory: factory, audioTerminalCandidateEnabled: true)
    var atCompletion: [String: Any]?
    callbacks.acknowledge = { [weak callbacks, weak factory] in
      guard atCompletion == nil, callbacks?.states.last?.status == .completed,
            let entry = factory?.entries.first, let renderer = entry.renderers.first else { return }
      atCompletion = ["uptime": ProcessInfo.processInfo.systemUptime,
        "audioOwnedBytes": renderer.scheduledBytes, "pending": renderer.hasPendingPlayback,
        "modes": entry.output.snapshot, "tail": probe.snapshot]
    }
    defer { callbacks.acknowledge = nil; host.close() }
    try host.attach(); try host.setVolume(volume: 0)
    let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("assets/test_media/format_matrix/mkv-avc-aac.mkv")
    var request = AppleHostFixture.request("natural-eof", url: fixture.path, format: .matroska, autoplay: true)
    request.source.kind = .file
    let session = try await host.load(request: request)
    let entry = try XCTUnwrap(factory.entries.first), renderer = try XCTUnwrap(entry.renderers.first)
    XCTAssertTrue(renderer.usesSubmissionAnchor)
    var late: (() -> Void)?
    if holdTail {
      try await AppleHostCharacterizations.waitFor({ probe.hasHeldCallback }, timeout: 10)
      XCTAssertEqual(entry.output.snapshot["playedSubmissions"], 1)
      XCTAssertEqual(entry.output.snapshot["playedCallbacks"], 1, "Tail was actually played natively before gating")
      try await Task.sleep(nanoseconds: 150_000_000)
      XCTAssertTrue(renderer.hasPendingPlayback)
      XCTAssertGreaterThan(renderer.scheduledBytes, 0)
      XCTAssertFalse(callbacks.states.contains { $0.status == .completed })
      try host.pause(command: .init(sessionId: session.sessionId))
      late = try XCTUnwrap(probe.release())
      try await AppleHostCharacterizations.waitFor({ !renderer.hasPendingPlayback })
      try await Task.sleep(nanoseconds: 150_000_000)
      XCTAssertEqual(renderer.scheduledBytes, 0)
      XCTAssertEqual(host.initialState.status, .paused)
      XCTAssertFalse(callbacks.states.contains { $0.status == .completed }, "Drain while paused must not invent completion")
      try await host.play(command: .init(sessionId: session.sessionId))
    }
    try await AppleHostCharacterizations.waitFor({ atCompletion != nil }, timeout: 10)
    let completed = try XCTUnwrap(atCompletion)
    let modes = try XCTUnwrap(completed["modes"] as? [String: Int])
    XCTAssertGreaterThan(modes["renderedSubmissions", default: 0], 1)
    XCTAssertEqual(modes["renderedCallbacks"], modes["renderedSubmissions"])
    XCTAssertEqual(modes["playedSubmissions"], 1)
    XCTAssertEqual(modes["playedCallbacks"], 1)
    XCTAssertEqual(completed["audioOwnedBytes"] as? Int, 0)
    XCTAssertEqual(completed["pending"] as? Bool, false)
    let tail = try XCTUnwrap(completed["tail"] as? [String: Any])
    let nativeTimes = try XCTUnwrap(tail["nativePlayedTimes"] as? [Double])
    let forwarded = try XCTUnwrap(tail["forwardedPlayedTimes"] as? [Double])
    XCTAssertEqual(nativeTimes.count, 1); XCTAssertEqual(forwarded.count, 1)
    XCTAssertLessThanOrEqual(try XCTUnwrap(nativeTimes.first), try XCTUnwrap(forwarded.first))
    XCTAssertLessThanOrEqual(try XCTUnwrap(forwarded.first), try XCTUnwrap(completed["uptime"] as? Double))
    XCTAssertEqual(callbacks.states.filter { $0.status == .completed }.count, 1)
    XCTAssertEqual(callbacks.frames.filter { $0.sessionId == session.sessionId }.count, 1)
    XCTAssertTrue(callbacks.failures.isEmpty)
    XCTAssertTrue(renderer.usesSubmissionAnchor)
    XCTAssertEqual(host.initialState.status, .completed)
    let afterCompletion = entry.output.snapshot
    late?(); late?()
    try await Task.sleep(nanoseconds: 150_000_000)
    XCTAssertEqual(callbacks.states.filter { $0.status == .completed }.count, 1)
    XCTAssertEqual(entry.output.snapshot, afterCompletion)
    XCTAssertFalse(renderer.hasPendingPlayback)
    XCTAssertEqual(renderer.scheduledBytes, 0)
    XCTAssertEqual(host.initialState.status, .completed)
    XCTAssertTrue(callbacks.failures.isEmpty)
    host.close()
    try await Task.sleep(nanoseconds: 150_000_000)
    func publicationCounts() -> [Int] {
      [callbacks.states.count, callbacks.deltas.count, callbacks.frames.count,
       callbacks.retries.count, callbacks.engines.count, callbacks.failures.count]
    }
    let closedPublications = publicationCounts()
    late?()
    try await Task.sleep(nanoseconds: 150_000_000)
    XCTAssertEqual(publicationCounts(), closedPublications, "Retired callback must not publish after close")
    XCTAssertTrue(host.disposed)
    XCTAssertEqual(renderer.scheduledBytes, 0)
    XCTAssertEqual(ledger.snapshot.currentBytes, 0)
    XCTAssertFalse(renderer.hasPendingPlayback)
    XCTAssertFalse(entry.engine.isRunning)
    let data = try JSONSerialization.data(withJSONObject: ["holdTail": holdTail,
      "completion": completed, "completedPublications": callbacks.states.filter { $0.status == .completed }.count,
      "ledgerAfterClose": ledger.snapshot.currentBytes,
      "publicationsBeforeRetiredCallback": closedPublications, "publicationsAfterRetiredCallback": publicationCounts(),
      "audioDiagnostics": entry.failureProbe.snapshot], options: [.sortedKeys])
    let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
    attachment.name = "decoded-natural-eof"; attachment.lifetime = .keepAlways; add(attachment)
  }

  @MainActor
  func testActualHostReloadRebuildsInvalidAudioAndFencesRetiredSession() async throws {
    try await verifyHostAudioReload(rejectFirstReload: false)
  }

  @MainActor
  func testActualHostRejectedAudioReloadStaysSafeAndLaterReloadRecovers() async throws {
    try await verifyHostAudioReload(rejectFirstReload: true)
  }

  @MainActor
  private func verifyHostAudioReload(rejectFirstReload: Bool) async throws {
    let factory = ReloadAudioFactory(), ledger = YlManagedBufferLedger()
    let registry = ApplePublicationRegistry(), callbacks = AppleRecordingCallbacks()
    let host = YlApplePlayerHost(playerId: 739, suffix: "audio-reload-739",
      options: .init(decoderPolicy: .systemDefault, audioPolicy: .appManaged, positionUpdateIntervalMs: 100),
      services: registry.services(), callbacks: callbacks, bufferLedger: ledger,
      audioRendererFactory: factory, audioTerminalCandidateEnabled: true)
    defer { host.close() }
    try host.attach(); try host.setVolume(volume: 0)
    let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("assets/test_media/format_matrix/continuous-avc-aac.mkv")
    func request(_ id: String, start: Int64 = 0) -> AppleLoadRequest {
      var value = AppleHostFixture.request(id, url: fixture.path,
        format: .matroska, autoplay: true, start: start)
      value.source.kind = .file
      return value
    }
    func loadExpected(_ value: AppleLoadRequest) async throws -> AppleLoadReply {
      do { return try await host.load(request: value) }
      catch {
        let failure = YlAppleSafeDiagnostics.failure(error, scope: .command)
        XCTFail("Explicit audio reload phase \(value.loadRequestId) failed with \(failure.code)")
        throw error
      }
    }
    let first = try await loadExpected(request("initial"))
    let retired = try XCTUnwrap(factory.entries.first)
    let renderer = try XCTUnwrap(retired.renderers.first)
    XCTAssertTrue(renderer.usesSubmissionAnchor)
    try await AppleHostCharacterizations.waitFor({
      retired.output.snapshot["renderedSubmissions", default: 0] > 0 &&
        (retired.output.renderedAudioTime?.sampleTime ?? 0) > 0 &&
        callbacks.frames.contains { $0.sessionId == first.sessionId }
    })
    let lateFailure = try XCTUnwrap(renderer.onOutputFailure)
    NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: retired.engine)
    try await AppleHostCharacterizations.waitFor({ callbacks.failures.count == 1 && !retired.engine.isRunning })
    XCTAssertEqual(callbacks.failures[0].sessionId, first.sessionId)
    XCTAssertEqual(callbacks.failures[0].failure.code, "render.audio_engine_failed")
    XCTAssertEqual(callbacks.failures[0].failure.category, .render)
    XCTAssertFalse(callbacks.failures[0].failure.retryable)
    XCTAssertTrue(callbacks.failures[0].failure.message.contains("reload the media"))
    XCTAssertEqual(host.initialState.status, .failed)
    XCTAssertThrowsError(try renderer.play())
    XCTAssertEqual(renderer.scheduledBytes, 0)
    XCTAssertNil(retired.output.renderedAudioTime)
    XCTAssertEqual(factory.entries.count, 1, "Failure must not automatically rebuild output")

    if rejectFirstReload {
      factory.invalidateNextPlay = true
      do {
        _ = try await host.load(request: request("rejected", start: 1000))
        XCTFail("A native output that cannot start must not commit")
      } catch let error as PigeonError {
        XCTAssertEqual(error.code, "render.audio_engine_failed")
        let failure = try XCTUnwrap(error.details as? AppleFailureMessage)
        XCTAssertEqual(failure.category, .render)
        XCTAssertFalse(failure.retryable)
        XCTAssertTrue(failure.message.contains("reload the media"))
      }
      XCTAssertEqual(host.sessionId, first.sessionId)
      XCTAssertEqual(factory.entries.count, 2, "Rejected Load must not silently reconstruct the failed prior graph")
      XCTAssertFalse(retired.engine.isRunning)
      let rejected = try XCTUnwrap(factory.entries.dropFirst().first,
        "Rejected audio reload did not reach output construction")
      XCTAssertFalse(rejected.engine.isRunning)
    }
    let next = try await loadExpected(request("reloaded", start: 1000))
    let fresh = try XCTUnwrap(factory.entries.last)
    XCTAssertFalse(fresh === retired)
    XCTAssertNotEqual(next.sessionId, first.sessionId)
    XCTAssertTrue(try XCTUnwrap(fresh.renderers.first).usesSubmissionAnchor)
    try await AppleHostCharacterizations.waitFor({
      fresh.output.snapshot["renderedSubmissions", default: 0] > 0 &&
        (fresh.output.renderedAudioTime?.sampleTime ?? 0) > 0 &&
        callbacks.frames.contains { $0.sessionId == next.sessionId } && host.initialState.timeline.positionMs >= 1000
    })
    let position = host.initialState.timeline.positionMs
    let nativeTime = try XCTUnwrap(fresh.output.renderedAudioTime).sampleTime
    let submissions = retired.output.snapshot
    NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: retired.engine)
    lateFailure(NativePlayerError(category: "render", code: "render.audio_engine_failed", message: "retired output"))
    do {
      try await host.play(command: .init(sessionId: first.sessionId))
      XCTFail("Old session command reached the replacement")
    } catch let error as PigeonError { XCTAssertEqual(error.code, "session.stale") }
    try await AppleHostCharacterizations.waitFor({ host.initialState.timeline.positionMs > position + 200 })
    XCTAssertGreaterThan(try XCTUnwrap(fresh.output.renderedAudioTime).sampleTime, nativeTime)
    XCTAssertEqual(callbacks.failures.count, 1)
    XCTAssertEqual(host.sessionId, next.sessionId)
    XCTAssertEqual(host.initialState.status, .playing)
    XCTAssertNil(host.initialState.failure)
    XCTAssertEqual(retired.output.snapshot["renderedSubmissions"], submissions["renderedSubmissions"])
    XCTAssertEqual(retired.output.snapshot["playedSubmissions"], submissions["playedSubmissions"])
    XCTAssertFalse(retired.engine.isRunning)
    XCTAssertTrue(fresh.engine.isRunning)
    let recoveredPosition = host.initialState.timeline.positionMs
    host.close()
    XCTAssertTrue(factory.entries.allSatisfy { !$0.engine.isRunning })
    XCTAssertEqual(ledger.snapshot.currentBytes, 0)
    let data = try JSONSerialization.data(withJSONObject: [
      "rejectedFirstReload": rejectFirstReload, "outputsCreated": factory.entries.count,
      "distinctSession": first.sessionId != next.sessionId, "positionBeforeLateCallbackMs": position, "positionAfterLateCallbackMs": recoveredPosition,
      "ledgerAfterClose": ledger.snapshot.currentBytes,
      "audioDiagnostics": factory.entries.map { $0.failureProbe.snapshot }
    ], options: [.sortedKeys])
    let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
    attachment.name = "explicit-audio-reload"; attachment.lifetime = .keepAlways; add(attachment)
  }

  func testActualTerminalAdapterGraphNotificationAndNativeStartFailure() throws {
    let graphProbe = AudioFailureProbe(), startProbe = AudioFailureProbe()
    let engine = AVAudioEngine(), output = IntegrationOutput(engine: AVAudioEngine(), failureProbe: startProbe)
    let driver = IntegrationOutput(engine: engine, failureProbe: graphProbe), ledger = YlManagedBufferLedger()
    let renderer = YlAudioRenderer(bufferScope: try ledger.makeScope(maxBytes: nil), converter: IntegrationPCM(), output: driver)
    renderer.setCompletionContext(terminalContext())
    try renderer.configure(stream: .init(codec: .aac, sampleRate: 48000, channelCount: 2, magicCookie: Data(), generation: 1))
    engine.mainMixerNode.outputVolume = 0
    let failed = expectation(description: "Native graph notification enters renderer failure chain")
    renderer.onOutputFailure = { graphProbe.record("rendererFailure", error: $0); XCTAssertEqual($0.code, "render.audio_engine_failed"); failed.fulfill() }
    NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
    wait(for: [failed], timeout: 3)
    renderer.onOutputFailure = nil
    XCTAssertThrowsError(try renderer.play()) { XCTAssertEqual(($0 as? NativePlayerError)?.code, "render.audio_engine_failed") }
    XCTAssertEqual(ledger.snapshot.currentBytes, 0)
    // This is an actual system adapter in an invalid native lifecycle, not a fake throw.
    let unavailable = YlAudioRenderer(converter: IntegrationPCM(), output: output)
    try unavailable.configure(stream: .init(codec: .aac, sampleRate: 48000, channelCount: 2, magicCookie: Data(), generation: 1))
    output.dispose()
    unavailable.onOutputFailure = { startProbe.record("rendererFailure", error: $0) }
    var startupRows: [[String: Any]] = []
    XCTAssertThrowsError(try startObservedPlayback(probe: startProbe, start: { try unavailable.play() },
      cleanup: { unavailable.dispose() }, observe: { phase in
        startupRows.append(["phase": phase, "audioDiagnostics": startProbe.snapshot])
      })) { error in
      XCTAssertEqual((error as? NativePlayerError)?.code, "render.audio_engine_failed")
      let attachment = XCTAttachment(string: "category=render; code=render.audio_engine_failed; nativeOutputDisposed=true")
      attachment.lifetime = .keepAlways; self.add(attachment)
    }
    XCTAssertEqual(startupRows.compactMap { $0["phase"] as? String }, ["startupFailure", "disposed"])
    let savedStartup = try XCTUnwrap(startupRows.first?["audioDiagnostics"] as? [String: Any])
    let savedEvents = try XCTUnwrap(savedStartup["events"] as? [[String: Any]])
    XCTAssertEqual(savedEvents.last?["kind"] as? String, "startupFailure")
    XCTAssertEqual(savedEvents.last?["reason"] as? String, "startFailed")
    unavailable.dispose(); renderer.dispose()
    let graphEvents = try XCTUnwrap(graphProbe.snapshot["events"] as? [[String: Any]])
    let startEvents = try XCTUnwrap(startProbe.snapshot["events"] as? [[String: Any]])
    XCTAssertNotNil(graphEvents.first { $0["kind"] as? String == "configurationInvalidated" })
    XCTAssertFalse(graphEvents.contains { $0["kind"] as? String == "playFailed" })
    let graphFailure = try XCTUnwrap(graphEvents.first { $0["kind"] as? String == "rendererFailure" })
    let startFailure = try XCTUnwrap(startEvents.first { $0["kind"] as? String == "rendererFailure" })
    XCTAssertEqual(graphFailure["reason"] as? String, "configurationChanged")
    XCTAssertEqual(startFailure["reason"] as? String, "startFailed")
    XCTAssertNotEqual(graphFailure["message"] as? String, startFailure["message"] as? String)
    let notified = try XCTUnwrap(graphEvents.first { $0["kind"] as? String == "configurationInvalidated" })
    XCTAssertLessThan(try XCTUnwrap(notified["sequence"] as? Int), try XCTUnwrap(graphFailure["sequence"] as? Int))
    let failedStart = try XCTUnwrap(startEvents.first { $0["kind"] as? String == "playFailed" })
    XCTAssertLessThan(try XCTUnwrap(failedStart["sequence"] as? Int), try XCTUnwrap(startFailure["sequence"] as? Int))
    XCTAssertFalse(startEvents.contains { $0["kind"] as? String == "configurationInvalidated" })
    let data = try JSONSerialization.data(withJSONObject: ["configuration": graphProbe.snapshot, "start": startProbe.snapshot], options: [.sortedKeys])
    let detail = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
    detail.name = "audio-failure-branches"; detail.lifetime = .keepAlways; add(detail)
  }

  func testAudioFailureProbeBoundsHistoryAndDoesNotPublishUntrustedErrorText() throws {
    let probe = AudioFailureProbe()
    for _ in 0..<40 { probe.record("playAttempt") }
    probe.record("playFailed", error: NSError(domain: "https://secret.invalid/token", code: -50,
      userInfo: [NSLocalizedDescriptionKey: "password-secret"]))
    probe.record("rendererFailure", error: NativePlayerError(category: "render", code: "render.audio_engine_failed",
      message: "https://secret.invalid/token", diagnostic: "password-secret"))
    let snapshot = probe.snapshot
    let events = try XCTUnwrap(snapshot["events"] as? [[String: Any]])
    XCTAssertEqual(snapshot["total"] as? Int, 42)
    XCTAssertEqual((snapshot["counts"] as? [String: Int])?["playAttempt"], 40)
    XCTAssertEqual(events.count, 32); XCTAssertEqual(events.first?["sequence"] as? Int, 11)
    XCTAssertEqual(events.last?["sequence"] as? Int, 42)
    XCTAssertEqual(events.last?["reason"] as? String, "unclassified")
    XCTAssertEqual(events.dropLast().last?["nativeDomain"] as? String, "other")
    XCTAssertEqual(events.dropLast().last?["nativeCode"] as? Int, -50)
    let text = String(decoding: try JSONSerialization.data(withJSONObject: snapshot), as: UTF8.self)
    XCTAssertFalse(text.contains("secret")); XCTAssertFalse(text.contains("password"))
  }

  @discardableResult
  private func runActualAdapter(count: Int, candidate: Bool, starvation: Bool = false,
                                pausedEOF: Bool = false, probeDirectory: String? = nil, resourceProbe: Bool = false,
                                captureAfterDrain: Bool = false) throws -> [String: Any] {
    let ledger = YlManagedBufferLedger(maxBytes: 196608), engine = AVAudioEngine()
    let captureDiagnostics = probeDirectory == nil && !resourceProbe
    let output = IntegrationOutput(engine: engine), converter = IntegrationPCM(), markers = IntegrationMarkers(diagnostics: captureDiagnostics)
    let submittedMarkers = IntegrationMarkers()
    if captureDiagnostics {
      output.onSubmit = { buffer in
        if let pcm = buffer.payload as? AVAudioPCMBuffer { submittedMarkers.consume(pcm) }
      }
    }
    let renderer = YlAudioRenderer(maxScheduledDurationUs: 512016, maxScheduledBytes: 196608,
      bufferScope: try ledger.makeScope(maxBytes: 196608), converter: converter, output: output)
    renderer.setCompletionContext(terminalContext(enabled: candidate))
    try renderer.configure(stream: .init(codec: .aac, sampleRate: 48000, channelCount: 2, magicCookie: Data(), generation: 1))
    let player = try XCTUnwrap(engine.attachedNodes.compactMap { $0 as? AVAudioPlayerNode }.first)
    let renderTrace = try captureDiagnostics ? NativeRenderTrace(
      node: XCTUnwrap(engine.attachedNodes.compactMap { $0 as? AVAudioUnitTimePitch }.first)) : nil
    engine.mainMixerNode.outputVolume = 0
    player.installTap(onBus: 0, bufferSize: 1024, format: converter.pcmFormat) { pcm, time in markers.consume(pcm, at: time) }
    var tapInstalled = true
    defer { if tapInstalled { player.removeTap(onBus: 0) }; renderer.dispose(); engine.stop(); renderTrace?.close() }
    let eventsLock = NSLock(); var failures: [String] = []; var anchors: [[Int64]] = []
    renderer.onOutputFailure = { error in eventsLock.withLock { failures.append(error.code) } }
    renderer.onFirstPCMSubmitted = { generation, pts in eventsLock.withLock { anchors.append([Int64(generation), pts]) } }
    var accepted = 0, finished = false, resumed = false
    var stalledAt: TimeInterval?
    let probeURL = probeDirectory.map { URL(fileURLWithPath: $0) }
    var nextSampleAt = ProcessInfo.processInfo.systemUptime + 2
    var recordedMidpoint = false
    var lostNativePlayback = false
    var resourcePhase = "configured"
    func probe(_ phase: String, waitForCollector: Bool = false) throws {
      guard let probeURL else { return }
      var info = task_vm_info_data_t()
      var size = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
      let status = withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: integer_t.self, capacity: Int(size)) {
          task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &size)
        }
      }
      let row: [String: Any] = ["phase": phase, "uptime": ProcessInfo.processInfo.systemUptime,
        "pid": ProcessInfo.processInfo.processIdentifier, "generation": 1, "candidate": candidate,
        "accepted": accepted, "marker": markers.snapshot, "modes": output.snapshot,
        "captureAfterDrain": captureAfterDrain,
        "pending": renderer.hasPendingPlayback, "nativePlaying": player.isPlaying, "engineRunning": engine.isRunning,
        "ownedBytes": renderer.scheduledBytes,
        "ledgerBytes": ledger.snapshot.currentBytes, "ledgerPeak": ledger.snapshot.peakBytes,
        "ledgerCategories": Dictionary(uniqueKeysWithValues: ledger.snapshot.categories.map { (String(describing: $0.key), $0.value) }),
        "mediaUs": renderer.renderedAudioTime?.sampleTime as Any? ?? NSNull(),
        "failures": eventsLock.withLock { failures }, "anchors": eventsLock.withLock { anchors },
        "thermalState": ProcessInfo.processInfo.thermalState.rawValue,
        "rssBytes": status == KERN_SUCCESS ? info.resident_size as Any : NSNull(),
        "footprintBytes": status == KERN_SUCCESS ? info.phys_footprint as Any : NSNull()]
      let file = probeURL.appendingPathComponent("rows.jsonl")
      if !FileManager.default.fileExists(atPath: file.path) { FileManager.default.createFile(atPath: file.path, contents: nil) }
      let handle = try FileHandle(forWritingTo: file); defer { try? handle.close() }
      try handle.seekToEnd(); try handle.write(contentsOf: JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]) + Data([10]))
      if waitForCollector {
        let deadline = ProcessInfo.processInfo.systemUptime + 30
        let ack = probeURL.appendingPathComponent(phase + ".ack")
        while !FileManager.default.fileExists(atPath: ack.path) && ProcessInfo.processInfo.systemUptime < deadline {
          RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: ack.path), "Missing resource collector acknowledgement: \(phase)")
      }
    }
    try probe("configured", waitForCollector: resourceProbe)
    func pump(_ limit: Int) throws {
      while accepted < limit {
        var ordinal = Int64(accepted)
        let bytes = withUnsafeBytes(of: &ordinal) { Data($0) }
        let result = try autoreleasepool { try renderer.enqueue(packet: .init(data: bytes,
          ptsUs: Int64(accepted) * 1024 * 1_000_000 / 48000, durationUs: 21334, generation: 1)) }
        if result == .wouldExceedBytes || result == .wouldExceedDuration { break }
        XCTAssertTrue(result == .scheduled || result == .buffered); accepted += 1
      }
    }
    try pump(starvation ? 40 : count)
    try renderer.play()
    if pausedEOF {
      RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01))
      renderer.pause(); renderer.finishInput(); finished = true
      RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.15))
      XCTAssertTrue(renderer.hasPendingPlayback)
      try renderer.play()
    }
    let start = ProcessInfo.processInfo.systemUptime
    nextSampleAt = start + 2
    repeat {
      let now = ProcessInfo.processInfo.systemUptime
      if !lostNativePlayback && (!player.isPlaying || !engine.isRunning) {
        lostNativePlayback = true
        eventsLock.withLock { failures.append("probe.native_playback_stopped") }
      }
      if starvation && accepted == 40 && renderer.scheduledBytes <= 8192 && stalledAt == nil { stalledAt = now }
      if let stalledAt, now - stalledAt >= 0.3 { resumed = true }
      try pump(starvation && !resumed ? 40 : count)
      if resourceProbe && !captureAfterDrain && accepted >= count / 2 && !recordedMidpoint {
        recordedMidpoint = true; resourcePhase = "mid"; try probe(resourcePhase)
      }
      if now >= nextSampleAt { try probe("playing"); nextSampleAt = now + 5 }
      if accepted == count && !finished { renderer.finishInput(); finished = true }
      RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.002))
    } while ProcessInfo.processInfo.systemUptime - start < Double(count * 1024) / 48000 + 10
      && (!finished || renderer.hasPendingPlayback || markers.snapshot["frames"]! < count * 1024)
    renderer.pause()
    try probe("drained", waitForCollector: resourceProbe)
    let row: [String: Any] = ["candidate": candidate, "buffers": count, "starvation": starvation,
      "pausedEOF": pausedEOF, "liveHeapCheckpointRequested": recordedMidpoint, "marker": markers.snapshot, "modes": output.snapshot,
      "captureDiagnosticsEnabled": captureDiagnostics,
      "capture": markers.capture, "submittedMarker": submittedMarkers.snapshot, "submittedCapture": submittedMarkers.capture,
      "anchors": eventsLock.withLock { anchors }, "failures": eventsLock.withLock { failures },
      "peakBytes": ledger.snapshot.peakBytes, "pending": renderer.hasPendingPlayback,
      "timerMaximumGapUs": renderer.tailObservationGapUs, "elapsedSeconds": ProcessInfo.processInfo.systemUptime - start]
    let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]), uniformTypeIdentifier: "public.json")
    attachment.lifetime = .keepAlways; add(attachment)
    XCTAssertEqual(accepted, count); XCTAssertEqual(markers.snapshot["frames"], count * 1024)
    XCTAssertEqual(markers.snapshot["errors"], 0)
    if !starvation && !pausedEOF && !resourceProbe { XCTAssertEqual(markers.snapshot["interiorZeroFrames"], 0) }
    XCTAssertFalse(renderer.hasPendingPlayback); XCTAssertTrue(eventsLock.withLock { failures.isEmpty })
    XCTAssertLessThanOrEqual(ledger.snapshot.peakBytes, 196608)
    if candidate && !starvation && !resourceProbe {
      XCTAssertEqual(output.snapshot["playedSubmissions"], count == 0 ? 0 : 1)
      XCTAssertEqual(output.snapshot["renderedSubmissions"], max(0, count - 1))
    }
    if candidate && starvation { XCTAssertGreaterThan(output.snapshot["playedSubmissions"]!, 1) }
    player.removeTap(onBus: 0); tapInstalled = false
    renderer.dispose(); XCTAssertEqual(ledger.snapshot.currentBytes, 0)
    if let renderTrace {
      engine.stop(); renderTrace.close()
      try attachRenderTrace(renderTrace, identity: ["buffers": count, "candidate": candidate,
        "starvation": starvation, "pausedEOF": pausedEOF, "path": "matrix"])
    }
    try probe("disposed", waitForCollector: resourceProbe)
    if probeURL != nil { RunLoop.current.run(until: Date(timeIntervalSinceNow: 2)); try probe("disposedLater") }
    if probeURL == nil && !resourceProbe &&
        (markers.snapshot["frames"] != count * 1024 || markers.snapshot["errors"] != 0) {
      // Keep the failed assertion above. This additional observation bypasses
      // YlAudioRenderer and YlSystemAudioOutput, with all PCM queued in advance,
      // to distinguish a package scheduling failure from native output/capture.
      do { try observeDirectNativeAudio(count: count) }
      catch {
        let attachment = XCTAttachment(string: "directNativeControl failed; buffers=\(count); code=\((error as NSError).code)")
        attachment.name = "direct-native-audio-control-error"; attachment.lifetime = .keepAlways; add(attachment)
      }
    }
    return row
  }

  private func observeDirectNativeAudio(count: Int) throws {
    let engine = AVAudioEngine(), player = AVAudioPlayerNode(), pitch = AVAudioUnitTimePitch()
    let converter = IntegrationPCM(), markers = IntegrationMarkers(), submitted = IntegrationMarkers()
    engine.attach(player); engine.attach(pitch)
    engine.connect(player, to: pitch, format: converter.pcmFormat)
    engine.connect(pitch, to: engine.mainMixerNode, format: converter.pcmFormat)
    engine.mainMixerNode.outputVolume = 0
    engine.prepare()
    let renderTrace = try NativeRenderTrace(node: pitch)
    player.installTap(onBus: 0, bufferSize: 1024, format: converter.pcmFormat) { pcm, time in markers.consume(pcm, at: time) }
    defer { player.removeTap(onBus: 0); player.stop(); engine.stop(); renderTrace.close() }
    let lock = NSLock(); var completed = 0
    // Retain input independently of completion timing; this is a diagnostic
    // control, not the bounded production renderer or a replacement gate.
    var retained: [AVAudioPCMBuffer] = []
    for ordinal in 0..<count {
      var value = Int64(ordinal)
      let buffer = try XCTUnwrap(converter.convert(packet: .init(data: withUnsafeBytes(of: &value) { Data($0) },
        ptsUs: Int64(ordinal) * 1024 * 1_000_000 / 48000, durationUs: 21334, generation: 1)))
      let pcm = try XCTUnwrap(buffer.payload as? AVAudioPCMBuffer)
      retained.append(pcm); submitted.consume(pcm)
      player.scheduleBuffer(pcm, completionCallbackType: .dataPlayedBack) { _ in lock.withLock { completed += 1 } }
    }
    try engine.start(); player.play()
    let start = ProcessInfo.processInfo.systemUptime
    repeat {
      RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.002))
    } while ProcessInfo.processInfo.systemUptime - start < Double(count * 1024) / 48000 + 10 &&
      (lock.withLock { completed } < count || markers.snapshot["frames"]! < count * 1024)
    player.pause()
    let row: [String: Any] = ["kind": "directNativeControl", "buffers": count,
      "marker": markers.snapshot, "capture": markers.capture, "submittedMarker": submitted.snapshot,
      "completedBuffers": lock.withLock { completed }, "retainedBuffers": retained.count,
      "elapsedSeconds": ProcessInfo.processInfo.systemUptime - start]
    let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]), uniformTypeIdentifier: "public.json")
    attachment.name = "direct-native-audio-control"; attachment.lifetime = .keepAlways; add(attachment)
    player.stop(); engine.stop(); renderTrace.close()
    try attachRenderTrace(renderTrace, identity: ["buffers": count, "path": "directNativeControl"])
    withExtendedLifetime(retained) {}
  }

  private final class TerminalOutput: YlAudioOutputDriving {
    var supportsTerminalCompletion = true
    var volume: Float = 1
    var rate: Float = 1
    var renderedAudioTime: YlRenderedAudioTime?
    var modes: [YlAudioOutputCompletionMode] = []
    var timestamps: [Int64] = []
    var callbacks: [YlAudioOutputCallbacks] = []
    var onReset: (() -> Void)?
    var invalidation: (() -> Void)?
    var onInvalidationChange: (() -> Void)?
    func setInvalidationHandler(_ handler: (() -> Void)?) { invalidation = handler; onInvalidationChange?() }
    var synchronouslyComplete = false
    var onBuffer: ((YlScheduledAudioBuffer) -> Void)?
    var onSchedule: (() -> Void)?
    var playCount = 0
    func configure(sampleRate: Double, channelCount: Int) throws {}
    func schedule(_ buffer: YlScheduledAudioBuffer, completion: @escaping () -> Void) {
      onBuffer?(buffer)
      completion()
    }
    func schedule(_ buffer: YlScheduledAudioBuffer, mode: YlAudioOutputCompletionMode,
                  callbacks: YlAudioOutputCallbacks) {
      onBuffer?(buffer)
      modes.append(mode); timestamps.append(buffer.ptsUs); self.callbacks.append(callbacks)
      onSchedule?()
      if synchronouslyComplete {
        switch mode {
        case .renderedResource: callbacks.resourcesReleased()
        case .playedBack: callbacks.playedBack()
        }
      }
    }
    func play() throws { playCount += 1 }
    func pause() {}
    func reset() { onReset?() }
    func dispose() { reset() }
  }

  private func terminalRenderer(_ output: TerminalOutput, _ converter: LifetimePCMConverter,
    _ scope: YlManagedBufferScope, bytes: Int = 32768) throws -> YlAudioRenderer {
    let renderer = YlAudioRenderer(maxScheduledBytes: bytes, bufferScope: scope,
      converter: converter, output: output)
    renderer.setCompletionContext(terminalContext())
    try renderer.configure(stream: .init(codec: .aac, sampleRate: 48000,
      channelCount: 2, magicCookie: Data(), generation: 1))
    return renderer
  }

  private func enqueueTerminal(_ renderer: YlAudioRenderer, _ index: Int,
                               generation: UInt64 = 1) throws -> YlAudioEnqueueResult {
    try renderer.enqueue(packet: .init(data: Data(), ptsUs: Int64(index) * 21333,
      durationUs: 21333, generation: generation))
  }

  private func awaitTerminal(_ condition: @escaping () -> Bool,
                            file: StaticString = #filePath, line: UInt = #line) {
    let done = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
    XCTAssertEqual(XCTWaiter.wait(for: [done], timeout: 3), .completed, file: file, line: line)
  }

  func testTerminalInitialPrerollTrimsSamplesAndKeepsAllocation() throws {
    for reserved in [false, true] {
      for (pts, removed, firstPTS) in [(Int64(-21000), 1008, Int64(0)), (-1, 1, 19)] {
        let ledger = YlManagedBufferLedger(), scope = try ledger.makeScope(maxBytes: nil)
        let converter = LifetimePCMConverter(), output = TerminalOutput()
        converter.markSamples = true; converter.reservedScope = reserved ? scope : nil
        var firstSamples: [[Float]] = [], lengths: [Int] = [], bytes: [Int] = [], durations: [Int64] = []
        output.onBuffer = { buffer in
          let pcm = buffer.payload as! AVAudioPCMBuffer
          lengths.append(Int(pcm.frameLength)); bytes.append(buffer.byteCount); durations.append(buffer.durationUs)
          if firstSamples.isEmpty { firstSamples = (0..<2).map { Array(UnsafeBufferPointer(start: pcm.floatChannelData![$0], count: Int(pcm.frameLength))) } }
        }
        let renderer = try terminalRenderer(output, converter, scope)
        defer { renderer.dispose() }
        XCTAssertEqual(try renderer.enqueue(packet: .init(data: Data(), ptsUs: pts, durationUs: 21333, generation: 1)), .buffered)
        XCTAssertTrue(output.modes.isEmpty); XCTAssertEqual(ledger.snapshot.currentBytes, 8192)
        _ = try enqueueTerminal(renderer, 0)
        XCTAssertEqual(output.modes, [.renderedResource]); XCTAssertEqual(output.timestamps, [firstPTS])
        XCTAssertEqual(lengths, [1024-removed]); XCTAssertEqual(bytes, [8192])
        XCTAssertEqual(durations, [Int64(1024-removed)*1_000_000/48000])
        for channel in 0..<2 { XCTAssertEqual(firstSamples[channel], (removed..<1024).map { Float(channel*10000+$0) }) }
        XCTAssertEqual(ledger.snapshot.currentBytes, 16384)
        output.callbacks[0].resourcesReleased(); awaitTerminal { ledger.snapshot.currentBytes == 8192 }
        renderer.finishInput(); XCTAssertEqual(output.modes, [.renderedResource,.playedBack])
        output.callbacks[1].playedBack(); awaitTerminal { !renderer.hasPendingPlayback }
        XCTAssertEqual(ledger.snapshot.currentBytes, 0)
      }
    }
  }

  func testTerminalFullyNegativePrerollDoesNotSubmitOrAnchor() throws {
    for pts in [Int64(-21333), -21334] {
      let ledger = YlManagedBufferLedger(), output = TerminalOutput(), converter = LifetimePCMConverter()
      let renderer = try terminalRenderer(output, converter, ledger.makeScope(maxBytes: nil))
      let anchorLock = NSLock(); var anchors: [Int64] = []
      renderer.onFirstPCMSubmitted = { _, pts in anchorLock.withLock { anchors.append(pts) } }
      XCTAssertEqual(try renderer.enqueue(packet: .init(data: Data(), ptsUs: pts, durationUs: 21333, generation: 1)), .buffered)
      XCTAssertTrue(output.modes.isEmpty); XCTAssertTrue(anchorLock.withLock { anchors.isEmpty })
      XCTAssertFalse(renderer.hasPendingPlayback); XCTAssertEqual(ledger.snapshot.currentBytes, 0)
      XCTAssertNil(converter.buffers[0].value)
      _ = try enqueueTerminal(renderer, 0); _ = try enqueueTerminal(renderer, 1)
      awaitTerminal { anchorLock.withLock { anchors == [0] } }
      XCTAssertEqual(output.modes, [.renderedResource])
      renderer.dispose(); XCTAssertEqual(ledger.snapshot.currentBytes, 0)
    }
  }

  func testTerminalPrerollRejectsLaterAndOversizedNegativePrefix() throws {
    for priorPTS in [nil, Int64(0), Int64(-21333)] {
      let ledger = YlManagedBufferLedger(), output = TerminalOutput(), converter = LifetimePCMConverter()
      let renderer = try terminalRenderer(output, converter, ledger.makeScope(maxBytes: nil))
      if let priorPTS { _ = try renderer.enqueue(packet: .init(data: Data(), ptsUs: priorPTS, durationUs: 21333, generation: 1)) }
      let pts: Int64 = priorPTS == nil ? -21335 : -1
      _ = try renderer.enqueue(packet: .init(data: Data(), ptsUs: pts, durationUs: 21333, generation: 1))
      XCTAssertEqual(output.modes, priorPTS == 0 ? [.playedBack,.playedBack] : [.playedBack])
      renderer.reset(generation: 2)
      let priorCount = output.modes.count
      _ = try renderer.enqueue(packet: .init(data: Data(), ptsUs: -21333, durationUs: 21333, generation: 2))
      XCTAssertEqual(output.modes.count, priorCount)
      XCTAssertEqual(ledger.snapshot.currentBytes, 0)
      renderer.dispose(); XCTAssertEqual(ledger.snapshot.currentBytes, 0)
    }
  }

  func testDisabledCandidatePreservesNegativePCM() throws {
    let converter = LifetimePCMConverter(), output = TerminalOutput()
    var pts: Int64?, frames: UInt32?
    output.onBuffer = { buffer in pts = buffer.ptsUs; frames = (buffer.payload as? AVAudioPCMBuffer)?.frameLength }
    let renderer = YlAudioRenderer(converter: converter, output: output)
    try renderer.configure(stream: .init(codec: .aac, sampleRate: 48000, channelCount: 2, magicCookie: Data(), generation: 1))
    _ = try renderer.enqueue(packet: .init(data: Data(), ptsUs: -21000, durationUs: 21333, generation: 1))
    XCTAssertEqual(pts, -21000); XCTAssertEqual(frames, 1024)
    renderer.dispose()
  }

  func testTerminalTimerSubmitsTailWithoutDisplayTicksAndCancelsOnPause() throws {
    let ledger = YlManagedBufferLedger(); let output = TerminalOutput()
    let renderer = try terminalRenderer(output, LifetimePCMConverter(), ledger.makeScope(maxBytes: nil))
    defer { renderer.dispose() }
    _ = try enqueueTerminal(renderer, 0)
    try renderer.play(); renderer.pause()
    let paused = expectation(description: "Pause holds the tail")
    paused.isInverted = true
    output.onSchedule = { paused.fulfill() }
    wait(for: [paused], timeout: 0.16)
    output.onSchedule = nil
    XCTAssertTrue(output.modes.isEmpty)
    let submitted = expectation(description: "Timer submits without display tick")
    let started = DispatchTime.now().uptimeNanoseconds
    output.onSchedule = {
      XCTAssertGreaterThanOrEqual(DispatchTime.now().uptimeNanoseconds - started, 100_000_000)
      submitted.fulfill()
    }
    try renderer.play()
    wait(for: [submitted], timeout: 3)
    renderer.pause() // Serializes with the timer before reading the fake output.
    XCTAssertEqual(output.modes, [.playedBack])
    XCTAssertGreaterThan(renderer.tailObservationGapUs, 0)
    let observation = XCTAttachment(string: "maximumTailObservationGapUs=\(renderer.tailObservationGapUs); targetIntervalUs=10000; thresholdUs=100000; noDisplayTicks=true")
    observation.lifetime = .keepAlways; add(observation)
    XCTAssertTrue(renderer.hasPendingPlayback)
    output.callbacks.first?.playedBack()
    awaitTerminal { !renderer.hasPendingPlayback }
  }

  func testTerminalEOFDuringPauseSubmitsWithoutStartingAndWaitsForPlayback() throws {
    let output = TerminalOutput(), ledger = YlManagedBufferLedger()
    let renderer = try terminalRenderer(output, LifetimePCMConverter(), ledger.makeScope(maxBytes: nil))
    defer { renderer.dispose() }
    _ = try enqueueTerminal(renderer, 0)
    try renderer.play(); renderer.pause()
    let starts = output.playCount
    renderer.finishInput()
    XCTAssertEqual(output.modes, [.playedBack]); XCTAssertEqual(output.playCount, starts)
    output.callbacks[0].resourcesReleased()
    XCTAssertTrue(renderer.hasPendingPlayback)
    try renderer.play()
    output.callbacks[0].playedBack()
    awaitTerminal { !renderer.hasPendingPlayback }
    XCTAssertEqual(ledger.snapshot.currentBytes, 0)
  }

  func testTerminalTimerDoesNotRetainRendererAndDisposalReleasesHeldPCM() throws {
    let output = TerminalOutput(), ledger = YlManagedBufferLedger()
    var renderer: YlAudioRenderer? = try terminalRenderer(output, LifetimePCMConverter(), ledger.makeScope(maxBytes: nil))
    weak var weakRenderer = renderer
    _ = try enqueueTerminal(renderer!, 0); try renderer!.play()
    renderer = nil
    XCTAssertNil(weakRenderer); XCTAssertEqual(ledger.snapshot.currentBytes, 0)
    let unexpected = expectation(description: "Disposed timer cannot submit")
    unexpected.isInverted = true
    output.onSchedule = { unexpected.fulfill() }
    wait(for: [unexpected], timeout: 0.15)
  }

  func testTerminalInvalidationStopsBeforeReleaseAndCannotSilentlyPlayAgain() throws {
    let output = TerminalOutput(), ledger = YlManagedBufferLedger()
    let renderer = try terminalRenderer(output, LifetimePCMConverter(), ledger.makeScope(maxBytes: nil))
    defer { renderer.dispose() }
    _ = try enqueueTerminal(renderer, 0); _ = try enqueueTerminal(renderer, 1)
    let oldCallbacks = output.callbacks
    output.onInvalidationChange = { [weak renderer] in
      let read = DispatchSemaphore(value: 0)
      DispatchQueue.global().async { _ = renderer?.hasPendingPlayback; read.signal() }
      XCTAssertEqual(read.wait(timeout: .now() + 0.2), .success,
        "Output hooks must run outside the renderer state lock")
    }
    let stopped = expectation(description: "Invalid graph stopped with owners retained")
    output.onReset = {
      XCTAssertEqual(ledger.snapshot.currentBytes, 16384)
      stopped.fulfill()
    }
    let failed = expectation(description: "Invalid graph reports existing failure")
    renderer.onOutputFailure = { error in
      XCTAssertEqual(error.code, "render.audio_engine_failed")
      failed.fulfill()
    }
    try XCTUnwrap(output.invalidation)()
    wait(for: [stopped, failed], timeout: 3)
    output.onReset = nil
    renderer.onOutputFailure = nil
    XCTAssertEqual(output.modes, [.renderedResource], "Never submit held PCM on a broken graph")
    XCTAssertEqual(ledger.snapshot.currentBytes, 0)
    XCTAssertThrowsError(try renderer.play()) { XCTAssertEqual(($0 as? NativePlayerError)?.code, "render.audio_engine_failed") }
    oldCallbacks.forEach { $0.resourcesReleased(); $0.playedBack() }
    XCTAssertFalse(renderer.hasPendingPlayback)
  }

  func testTerminalRendererHoldsTailAnchorsSubmissionAndWaitsForFence() throws {
    let ledger = YlManagedBufferLedger(); let scope = try ledger.makeScope(maxBytes: nil)
    let converter = LifetimePCMConverter(); let output = TerminalOutput()
    let renderer = try terminalRenderer(output, converter, scope)
    defer { renderer.dispose() }
    let anchored = expectation(description: "First actual PCM submitted")
    renderer.onFirstPCMSubmitted = { generation, pts in
      XCTAssertEqual(generation, 1); XCTAssertEqual(pts, 21333); anchored.fulfill()
    }
    XCTAssertTrue(renderer.usesSubmissionAnchor)
    XCTAssertEqual(try enqueueTerminal(renderer, 1), .buffered)
    XCTAssertEqual(output.timestamps, [])
    XCTAssertNil(renderer.renderedAudioTime)
    XCTAssertEqual(ledger.snapshot.currentBytes, 8192)
    XCTAssertTrue(renderer.hasPendingPlayback)
    XCTAssertEqual(try enqueueTerminal(renderer, 2), .scheduled)
    wait(for: [anchored], timeout: 3)
    XCTAssertEqual(output.timestamps, [21333])
    XCTAssertEqual(output.modes, [.renderedResource])
    renderer.finishInput()
    XCTAssertEqual(output.modes, [.renderedResource, .playedBack])
    XCTAssertEqual(try enqueueTerminal(renderer, 3), .staleGeneration)
    guard output.callbacks.count == 2 else { return XCTFail("Both real PCM submissions required") }
    output.callbacks[1].resourcesReleased() // Wrong type cannot retire the fence.
    output.callbacks[0].playedBack() // Wrong type cannot retire ordinary PCM.
    output.callbacks[0].resourcesReleased(); output.callbacks[0].resourcesReleased()
    awaitTerminal { renderer.scheduledBytes == 8192 }
    XCTAssertNil(converter.buffers[0].value)
    XCTAssertNotNil(converter.buffers[1].value)
    XCTAssertEqual(ledger.snapshot.currentBytes, 8192)
    XCTAssertTrue(renderer.hasPendingPlayback)
    output.callbacks[1].playedBack(); output.callbacks[1].playedBack()
    awaitTerminal { !renderer.hasPendingPlayback }
    XCTAssertEqual(ledger.snapshot.currentBytes, 0)
    XCTAssertNil(converter.buffers[1].value)
  }

  func testTerminalRendererOutOfOrderFenceDoesNotHideOutstandingResources() throws {
    let ledger = YlManagedBufferLedger(); let output = TerminalOutput()
    let renderer = try terminalRenderer(output, LifetimePCMConverter(), ledger.makeScope(maxBytes: nil))
    defer { renderer.dispose() }
    _ = try enqueueTerminal(renderer, 0); _ = try enqueueTerminal(renderer, 1)
    renderer.finishInput()
    output.callbacks[1].playedBack()
    awaitTerminal { renderer.scheduledBytes == 8192 }
    XCTAssertTrue(renderer.hasPendingPlayback)
    output.callbacks[0].resourcesReleased()
    awaitTerminal { !renderer.hasPendingPlayback }
  }

  func testTerminalTextureClockProjectsRenderQuantumToDisplayTick() throws {
    let ledger = YlManagedBufferLedger(), output = TerminalOutput()
    let renderer = try terminalRenderer(output, LifetimePCMConverter(), ledger.makeScope(maxBytes: nil),
      bytes: 65536)
    defer { renderer.dispose() }
    let base: Int64 = 15_360_000
    for index in 0..<5 {
      _ = try renderer.enqueue(packet: .init(data: Data(), ptsUs: base + Int64(index) * 21333,
        durationUs: 21333, generation: 1))
    }
    renderer.finishInput(); try renderer.play()
    let scheduler = YlFrameScheduler()
    for pts: Int64 in [15_375_000, 15_417_000] {
      XCTAssertTrue(scheduler.enqueue(.init(payload: NSObject(), ptsUs: pts, durationUs: 41_667,
        keyframe: false, generation: 1)))
    }
    // Replay the two media positions and tick interval from CI #150 with a
    // synthetic, continuous 48 kHz node/host pair for each render quantum.
    output.renderedAudioTime = .init(sampleTime: 440, sampleRate: 48_000, hostTimeUs: 1_000_000)
    let first = try XCTUnwrap(renderer.renderedAudioTime(atHostTimeUs: 1_000_000)).sampleTime
    XCTAssertEqual(first, 15_369_166)
    XCTAssertNil(scheduler.frame(at: first, generation: 1))
    output.renderedAudioTime = .init(sampleTime: 3200, sampleRate: 48_000, hostTimeUs: 1_057_500)
    let second = try XCTUnwrap(renderer.renderedAudioTime(atHostTimeUs: 1_025_465)).sampleTime
    XCTAssertEqual(second - first, 25_465)
    XCTAssertEqual(scheduler.frame(at: second, generation: 1)?.ptsUs, 15_375_000)
    let third = try XCTUnwrap(renderer.renderedAudioTime(atHostTimeUs: 1_057_500)).sampleTime
    XCTAssertEqual(scheduler.frame(at: third, generation: 1)?.ptsUs, 15_417_000)
    XCTAssertEqual(scheduler.lateFrameDropCount, 0)
    XCTAssertTrue(renderer.hasPendingPlayback)
  }

  func testTerminalRendererPauseAndNodeTimeCannotCompletePlayback() throws {
    let ledger = YlManagedBufferLedger(); let output = TerminalOutput()
    output.renderedAudioTime = .init(sampleTime: 0, sampleRate: 1_000_000)
    let renderer = try terminalRenderer(output, LifetimePCMConverter(), ledger.makeScope(maxBytes: nil))
    defer { renderer.dispose() }
    _ = try enqueueTerminal(renderer, 0); _ = try enqueueTerminal(renderer, 1)
    renderer.finishInput(); try renderer.play()
    output.renderedAudioTime = .init(sampleTime: 42666, sampleRate: 1_000_000)
    XCTAssertEqual(renderer.renderedAudioTime?.sampleTime, 42666)
    XCTAssertTrue(renderer.hasPendingPlayback)
    renderer.pause()
    output.renderedAudioTime = .init(sampleTime: 999999, sampleRate: 1_000_000)
    output.callbacks[0].resourcesReleased()
    awaitTerminal { renderer.scheduledBytes == 8192 }
    XCTAssertEqual(renderer.renderedAudioTime?.sampleTime, 42666)
    XCTAssertTrue(renderer.hasPendingPlayback)
    output.callbacks[1].playedBack()
    awaitTerminal { !renderer.hasPendingPlayback }
  }

  func testTerminalRendererCapacityFallbackAndEOFAlreadyPlayed() throws {
    let ledger = YlManagedBufferLedger(); let output = TerminalOutput()
    let renderer = try terminalRenderer(output, LifetimePCMConverter(), ledger.makeScope(maxBytes: nil), bytes: 8192)
    defer { renderer.dispose() }
    XCTAssertEqual(try enqueueTerminal(renderer, 0), .buffered)
    XCTAssertEqual(try enqueueTerminal(renderer, 1), .wouldExceedBytes)
    XCTAssertEqual(output.modes, [.playedBack])
    XCTAssertEqual(ledger.snapshot.currentBytes, 8192)
    output.callbacks[0].playedBack()
    awaitTerminal { renderer.scheduledBytes == 0 }
    XCTAssertEqual(try enqueueTerminal(renderer, 1), .scheduled)
    XCTAssertEqual(output.modes, [.playedBack, .playedBack])
    output.callbacks[1].playedBack()
    awaitTerminal { !renderer.hasPendingPlayback }
    renderer.finishInput()
    XCTAssertFalse(renderer.hasPendingPlayback)
  }

  func testTerminalRendererEmptySingleAndTimedFallback() throws {
    let ledger = YlManagedBufferLedger(); let output = TerminalOutput()
    let renderer = try terminalRenderer(output, LifetimePCMConverter(), ledger.makeScope(maxBytes: nil))
    defer { renderer.dispose() }
    renderer.finishInput(); XCTAssertFalse(renderer.hasPendingPlayback)
    renderer.reset(generation: 2)
    XCTAssertEqual(try enqueueTerminal(renderer, 0, generation: 2), .buffered)
    renderer.observeTailWait(playing: true, nowUs: 0)
    renderer.observeTailWait(playing: true, nowUs: 99999)
    XCTAssertTrue(output.modes.isEmpty)
    renderer.observeTailWait(playing: true, nowUs: 100000)
    XCTAssertEqual(output.modes, [.playedBack])
    renderer.finishInput(); XCTAssertTrue(renderer.hasPendingPlayback)
    output.callbacks[0].playedBack()
    awaitTerminal { !renderer.hasPendingPlayback }
  }

  func testTerminalRendererStopRetainsPCMUntilOutputStopsAndIsolatesOldCallbacks() throws {
    let ledger = YlManagedBufferLedger(); let output = TerminalOutput()
    let converter = LifetimePCMConverter()
    let renderer = try terminalRenderer(output, converter, ledger.makeScope(maxBytes: nil))
    _ = try enqueueTerminal(renderer, 0); _ = try enqueueTerminal(renderer, 1)
    let old = output.callbacks[0]
    output.onReset = {
      XCTAssertEqual(ledger.snapshot.currentBytes, 16384)
      XCTAssertNotNil(converter.buffers[0].value)
      old.resourcesReleased() // Must return without waiting for operations.
    }
    renderer.reset(generation: 2)
    XCTAssertEqual(ledger.snapshot.currentBytes, 0)
    XCTAssertEqual(try enqueueTerminal(renderer, 0, generation: 2), .buffered)
    old.playedBack(); old.resourcesReleased()
    output.onReset = nil
    renderer.finishInput()
    output.callbacks.last!.playedBack()
    awaitTerminal { !renderer.hasPendingPlayback }
    XCTAssertEqual(ledger.snapshot.currentBytes, 0)
    renderer.dispose()
  }

  func testTerminalRendererFormatChangeFallsBackWithoutLosingPCM() throws {
    for duration: Int64 in [0, 21333] {
      let ledger = YlManagedBufferLedger(); let output = TerminalOutput()
      let converter = LifetimePCMConverter()
      let renderer = try terminalRenderer(output, converter, ledger.makeScope(maxBytes: nil))
      defer { renderer.dispose() }
      _ = try enqueueTerminal(renderer, 0)
      converter.outputDuration = duration
      converter.outputFrames = duration == 0 ? 1024 : 2048
      XCTAssertEqual(try enqueueTerminal(renderer, 1), .scheduled)
      XCTAssertEqual(output.timestamps, [0, 21333])
      XCTAssertEqual(output.modes, [.playedBack, .playedBack])
      renderer.finishInput()
      output.callbacks[0].playedBack(); output.callbacks[1].playedBack()
      awaitTerminal { !renderer.hasPendingPlayback }
    }
  }

  func testTerminalRendererAdoptsConverterReservationWithoutDoubleCharging() throws {
    let ledger = YlManagedBufferLedger(); let scope = try ledger.makeScope(maxBytes: 8192)
    let converter = LifetimePCMConverter(); converter.reservedScope = scope
    let output = TerminalOutput(); let renderer = try terminalRenderer(output, converter, scope)
    defer { renderer.dispose() }
    XCTAssertEqual(try enqueueTerminal(renderer, 0), .buffered)
    XCTAssertEqual(ledger.snapshot.currentBytes, 8192)
    XCTAssertEqual(ledger.snapshot.peakBytes, 8192)
    renderer.finishInput(); output.callbacks[0].playedBack()
    awaitTerminal { !renderer.hasPendingPlayback }
    XCTAssertEqual(ledger.snapshot.currentBytes, 0)
  }

  func testTerminalRendererSynchronousCallbacksCanReenterControls() throws {
    let ledger = YlManagedBufferLedger(); let output = TerminalOutput()
    output.synchronouslyComplete = true
    let renderer = try terminalRenderer(output, LifetimePCMConverter(), ledger.makeScope(maxBytes: nil))
    defer { renderer.dispose() }
    let anchored = expectation(description: "Anchor delivered outside renderer locks")
    renderer.onFirstPCMSubmitted = { _, _ in renderer.pause(); anchored.fulfill() }
    _ = try enqueueTerminal(renderer, 0); _ = try enqueueTerminal(renderer, 1)
    renderer.finishInput()
    wait(for: [anchored], timeout: 3)
    awaitTerminal { !renderer.hasPendingPlayback }
    XCTAssertEqual(ledger.snapshot.currentBytes, 0)
  }


  func testTerminalRendererHeldPCMDoesNotCountAsSubmittedAudio() throws {
    let ledger = YlManagedBufferLedger(); let output = TerminalOutput()
    let renderer = try terminalRenderer(output, LifetimePCMConverter(), ledger.makeScope(maxBytes: nil))
    defer { renderer.dispose() }
    _ = try enqueueTerminal(renderer, 0)
    try renderer.play()
    XCTAssertNil(renderer.renderedAudioTime)
    XCTAssertEqual(renderer.underrunCount, 1)
    XCTAssertTrue(output.timestamps.isEmpty)
    renderer.finishInput()
    XCTAssertEqual(output.modes, [.playedBack])
    output.callbacks[0].playedBack()
    awaitTerminal { !renderer.hasPendingPlayback }
  }

  func testTerminalRendererRejectsBoundedTimelineAndUnsupportedOutput() throws {
    for bounded in [false, true] {
      let ledger = YlManagedBufferLedger(); let scope = try ledger.makeScope(maxBytes: nil)
      let output = TerminalOutput(); output.supportsTerminalCompletion = bounded
      if bounded {
        scope.configureTimeline(try .init(minDurationMs: 0, maxDurationMs: 500, maxBytes: 4 * 1024 * 1024))
      }
      let renderer = try terminalRenderer(output, LifetimePCMConverter(), scope)
      defer { renderer.dispose() }
      XCTAssertFalse(renderer.usesSubmissionAnchor)
    }
  }

  func testTerminalRendererReentrantPauseCancelsAutomaticRestart() throws {
    let ledger = YlManagedBufferLedger(); let output = TerminalOutput()
    let renderer = try terminalRenderer(output, LifetimePCMConverter(), ledger.makeScope(maxBytes: nil))
    defer { renderer.dispose() }
    try renderer.play()
    XCTAssertEqual(output.playCount, 1)
    _ = try enqueueTerminal(renderer, 0)
    output.onSchedule = { renderer.pause() }
    _ = try enqueueTerminal(renderer, 1)
    XCTAssertEqual(output.playCount, 1, "A completed pause must cancel the candidate automatic restart")
    XCTAssertTrue(renderer.hasPendingPlayback)
    XCTAssertEqual(ledger.snapshot.currentBytes, 16384, "Pause retains both owned PCM buffers")
    output.onSchedule = nil
    try renderer.play()
    XCTAssertEqual(output.playCount, 2, "Only explicit resume can start output again")
  }

  func testTerminalRendererReentrantResetCannotRestartStaleOutput() throws {
    let ledger = YlManagedBufferLedger(); let output = TerminalOutput()
    let renderer = try terminalRenderer(output, LifetimePCMConverter(), ledger.makeScope(maxBytes: nil))
    defer { renderer.dispose() }
    try renderer.play()
    XCTAssertEqual(output.playCount, 1)
    _ = try enqueueTerminal(renderer, 0)
    output.onSchedule = { renderer.reset(generation: 2) }
    _ = try enqueueTerminal(renderer, 1)
    XCTAssertEqual(output.playCount, 1, "The old submission cannot restart output after reset")
    XCTAssertFalse(renderer.hasPendingPlayback)
    XCTAssertEqual(ledger.snapshot.currentBytes, 0)
  }

  func testTerminalRendererPauseResetsTailWaitAndRateFallbackIsOneWay() throws {
    let ledger = YlManagedBufferLedger(); let output = TerminalOutput()
    let renderer = try terminalRenderer(output, LifetimePCMConverter(), ledger.makeScope(maxBytes: nil))
    defer { renderer.dispose() }
    _ = try enqueueTerminal(renderer, 0)
    renderer.observeTailWait(playing: true, nowUs: 0)
    renderer.pause()
    renderer.observeTailWait(playing: true, nowUs: 100000)
    XCTAssertTrue(output.modes.isEmpty)
    renderer.setRate(2)
    XCTAssertEqual(output.modes, [.playedBack])
    renderer.setRate(1)
    _ = try enqueueTerminal(renderer, 1)
    XCTAssertEqual(output.modes, [.playedBack, .playedBack])
    renderer.finishInput()
    output.callbacks.forEach { $0.playedBack() }
    awaitTerminal { !renderer.hasPendingPlayback }
  }

  func testTerminalRendererFormatAndTimestampMatrixFallsBack() throws {
    let formats = [
      AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44100, channels: 2, interleaved: false)!,
      AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 1, interleaved: false)!,
      AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 2, interleaved: true)!,
      AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48000, channels: 2, interleaved: false)!
    ]
    for format in formats {
      let ledger = YlManagedBufferLedger(); let output = TerminalOutput()
      let converter = LifetimePCMConverter()
      let renderer = try terminalRenderer(output, converter, ledger.makeScope(maxBytes: nil))
      _ = try enqueueTerminal(renderer, 0)
      converter.format = format
      _ = try enqueueTerminal(renderer, 1)
      XCTAssertEqual(output.modes, [.playedBack, .playedBack])
      renderer.dispose()
      XCTAssertEqual(ledger.snapshot.currentBytes, 0)
    }
    for pts in [Int64.min, Int64(-21335), Int64.max] {
      let ledger = YlManagedBufferLedger(); let output = TerminalOutput()
      let renderer = try terminalRenderer(output, LifetimePCMConverter(), ledger.makeScope(maxBytes: nil))
      _ = try renderer.enqueue(packet: .init(data: Data(), ptsUs: pts, durationUs: 21333, generation: 1))
      XCTAssertEqual(output.modes, [.playedBack])
      renderer.dispose()
    }
  }

  func testTerminalRendererRealConverterKeepsOneReservation() throws {
    let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("assets/test_media/benchmark_sdr.mkv")
    var context: YLFMediaContextRef?; var info = YLFMediaInfo()
    XCTAssertEqual(fixture.withUnsafeFileSystemRepresentation { ylf_open_local($0, &context, &info) }, Int32(YLFResultOK))
    let opened = try XCTUnwrap(context)
    defer { ylf_close(&context) }
    var audio: YLFStreamInfo?
    for index in 0..<info.stream_count {
      var stream = YLFStreamInfo()
      if ylf_copy_stream_info(opened, index, &stream) == 0,
         Int(stream.kind) == YLFStreamAudio, Int(stream.codec) == YLFCodecAAC { audio = stream; break }
    }
    let stream = try XCTUnwrap(audio)
    XCTAssertEqual(stream.sample_rate, 48000); XCTAssertEqual(stream.channel_count, 2)
    var cookie = [UInt8](repeating: 0, count: ylf_stream_codec_config_size(opened, stream.index))
    XCTAssertEqual(ylf_copy_stream_codec_config(opened, stream.index, &cookie, cookie.count), 0)
    let ledger = YlManagedBufferLedger(); let scope = try ledger.makeScope(maxBytes: nil)
    let output = TerminalOutput(); let converter = YlAppleCompressedAudioConverter()
    let renderer = YlAudioRenderer(bufferScope: scope, converter: converter, output: output)
    defer { renderer.dispose() }
    renderer.setCompletionContext(terminalContext())
    try renderer.configure(stream: .init(codec: .aac, sampleRate: 48000,
      channelCount: 2, magicCookie: Data(cookie), generation: 1))
    for _ in 0..<256 {
      var packet: YLFPacketRef?
      guard ylf_read_packet(opened, &packet) == Int32(YLFResultOK), let item = packet else { break }
      defer { ylf_packet_release(&packet) }
      guard ylf_packet_stream_index(item) == stream.index, let bytes = ylf_packet_data(item) else { continue }
      _ = try renderer.enqueue(packet: .init(data: Data(bytes: bytes, count: ylf_packet_size(item)),
        ptsUs: ylf_packet_pts_us(item), durationUs: ylf_packet_duration_us(item), generation: 1))
      if renderer.scheduledBytes > 0 { break }
    }
    XCTAssertTrue(renderer.usesSubmissionAnchor)
    XCTAssertEqual(renderer.scheduledBytes, 8192)
    XCTAssertEqual(ledger.snapshot.categories[.scheduledAudio], 8192)
    XCTAssertTrue(output.modes.isEmpty, "Real converter output is held and charged once")
    renderer.finishInput()
    guard let completed = output.callbacks.first else { return XCTFail("Missing terminal PCM") }
    completed.playedBack()
    awaitTerminal { !renderer.hasPendingPlayback }
    XCTAssertEqual(ledger.snapshot.categories[.scheduledAudio] ?? 0, 0)
  }

  private final class WeakCompletionPayload {
    weak var value: NSObject?
    init(_ value: NSObject) { self.value = value }
  }

  func testCompletionGroupDropsUndeliveredPayloadIndependently() {
    var group: YlAudioCompletionGroup? = YlAudioCompletionGroup()
    var first: NSObject? = NSObject()
    var second: NSObject? = NSObject()
    weak var firstWeak = first
    weak var secondWeak = second
    var firstCompletion: (() -> Void)? = group!.makeCompletion { [value = first!] in
      withExtendedLifetime(value) {}
    }
    let secondCompletion = group!.makeCompletion { [value = second!] in
      withExtendedLifetime(value) {}
    }
    first = nil
    second = nil
    group = nil // Escaped callbacks keep only their own work alive.
    XCTAssertNotNil(firstWeak)
    XCTAssertNotNil(secondWeak)
    withExtendedLifetime(firstCompletion) {}
    firstCompletion = nil
    XCTAssertNil(firstWeak)
    XCTAssertNotNil(secondWeak)
    secondCompletion()
    XCTAssertNil(secondWeak)
    secondCompletion()
  }

  func testCompletionGroupConcurrentDuplicateDeliveryCanReenter() {
    let group = YlAudioCompletionGroup()
    let counterLock = NSLock()
    var deliveries = 0
    let completion = group.makeCompletion {
      counterLock.lock()
      deliveries += 1
      counterLock.unlock()
      let nested = group.makeCompletion {
        counterLock.lock()
        deliveries += 1
        counterLock.unlock()
      }
      nested()
      nested()
    }
    let finished = expectation(description: "Concurrent delivery finishes without lock reentry deadlock")
    DispatchQueue.global().async {
      DispatchQueue.concurrentPerform(iterations: 200) { _ in completion() }
      finished.fulfill()
    }
    wait(for: [finished], timeout: 5)
    counterLock.lock()
    let actual = deliveries
    counterLock.unlock()
    XCTAssertEqual(actual, 2)
  }

  func testCompletionGroupRetiresBodiesWhileAllCallbacksStayAlive() {
    let group = YlAudioCompletionGroup()
    var callbacks: [() -> Void] = []
    var references: [WeakCompletionPayload] = []
    for _ in 0..<1000 {
      let value = NSObject()
      references.append(WeakCompletionPayload(value))
      callbacks.append(group.makeCompletion { withExtendedLifetime(value) {} })
    }
    XCTAssertEqual(references.filter { $0.value != nil }.count, 1000)
    for callback in callbacks { callback() }
    XCTAssertEqual(references.filter { $0.value != nil }.count, 0)
    for callback in callbacks { callback() }
    withExtendedLifetime(callbacks) {}
  }

  private func builtInOutputDevice() throws -> AudioDeviceID? {
    var devicesKey = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
      mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    let system = AudioObjectID(kAudioObjectSystemObject)
    var size: UInt32 = 0
    var status = AudioObjectGetPropertyDataSize(system, &devicesKey, 0, nil, &size)
    guard status == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    guard size > 0 else { return nil }
    let stride = MemoryLayout<AudioDeviceID>.stride
    var devices = [AudioDeviceID](repeating: kAudioObjectUnknown, count: Int(size) / stride)
    status = devices.withUnsafeMutableBytes { bytes in
      AudioObjectGetPropertyData(system, &devicesKey, 0, nil, &size, bytes.baseAddress!)
    }
    guard status == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }

    var transportKey = devicesKey
    transportKey.mSelector = kAudioDevicePropertyTransportType
    var streamsKey = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams,
      mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
    return devices.prefix(Int(size) / stride).first { device in
      var transport: UInt32 = 0, propertySize = UInt32(MemoryLayout<UInt32>.size)
      guard AudioObjectGetPropertyData(device, &transportKey, 0, nil, &propertySize, &transport) == noErr,
            transport == kAudioDeviceTransportTypeBuiltIn else { return false }
      return AudioObjectGetPropertyDataSize(device, &streamsKey, 0, nil, &propertySize) == noErr
        && propertySize > 0
    }
  }

  func testPlayedSystemAudioReleasesPCMAndLedgerWhileOutputRemainsAlive() throws {
    let ledger = YlManagedBufferLedger()
    let scope = try ledger.makeScope(maxBytes: nil)
    let converter = LifetimePCMConverter()
    let engine = AVAudioEngine()
    // Pin this graph before configuring it so a disappearing default Bluetooth
    // route cannot interrupt the real played-back callbacks under test.
    let device = try builtInOutputDevice()
    if let device { try engine.outputNode.auAudioUnit.setDeviceID(device) }
    let output = YlSystemAudioOutput(engine: engine)
    let renderer = YlAudioRenderer(bufferScope: scope, converter: converter, output: output)
    defer { renderer.dispose() }
    try renderer.configure(stream: .init(codec: .aac, sampleRate: 48000,
      channelCount: 2, magicCookie: Data(), generation: 1))
    for index in 0..<20 {
      try autoreleasepool {
        XCTAssertEqual(try renderer.enqueue(packet: .init(data: Data(),
          ptsUs: Int64(index) * 21333, durationUs: 21333, generation: 1)), .scheduled)
      }
    }
    XCTAssertEqual(converter.buffers.filter { $0.value != nil }.count, 20)
    XCTAssertEqual(ledger.snapshot.currentBytes, 20 * 8192)
    try renderer.play()
    if let device { XCTAssertEqual(engine.outputNode.auAudioUnit.deviceID, device) }
    let deadline = Date(timeIntervalSinceNow: 4)
    while renderer.scheduledDurationUs > 0 && Date() < deadline {
      RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01))
    }
    XCTAssertEqual(renderer.scheduledDurationUs, 0, "Real system completion callbacks must run")
    // Keep the output and its node alive; stop/dispose must not be required
    // to release PCM that has already completed playback.
    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
    XCTAssertEqual(ledger.snapshot.currentBytes, 0)
    XCTAssertEqual(converter.buffers.filter { $0.value != nil }.count, 0)
    withExtendedLifetime(output) {}
  }

  func testRetainedAudioCompletionReleasesPayloadAndCannotCompleteAnotherBuffer() throws {
    let ledger = YlManagedBufferLedger()
    let converter = LifetimePCMConverter()
    let output = TestAudioOutput()
    let renderer = YlAudioRenderer(bufferScope: try ledger.makeScope(maxBytes: nil),
      converter: converter, output: output)
    defer { renderer.dispose() }
    try renderer.configure(stream: .init(codec: .aac, sampleRate: 48000,
      channelCount: 2, magicCookie: Data(), generation: 1))
    XCTAssertEqual(try renderer.enqueue(packet: .init(data: Data(), ptsUs: 0,
      durationUs: 21333, generation: 1)), .scheduled)
    let first = output.retainedCompletion(at: 0)
    XCTAssertNotNil(converter.buffers[0].value)
    XCTAssertEqual(ledger.snapshot.currentBytes, 8192)
    first()
    XCTAssertNil(converter.buffers[0].value)
    XCTAssertEqual(ledger.snapshot.currentBytes, 0)
    XCTAssertEqual(try renderer.enqueue(packet: .init(data: Data(), ptsUs: 21333,
      durationUs: 21333, generation: 1)), .scheduled)
    first() // The system may retain a callback; our completion must be one-shot.
    XCTAssertEqual(renderer.scheduledDurationUs, 21333)
    XCTAssertEqual(renderer.scheduledBytes, 8192)
    XCTAssertEqual(ledger.snapshot.currentBytes, 8192)
    output.retainedCompletion(at: 1)()
    XCTAssertNil(converter.buffers[1].value)
    XCTAssertEqual(ledger.snapshot.currentBytes, 0)
  }

  func testStaleAudioCompletionReleasesOnlyItsOwnPayloadAfterFlush() throws {
    let ledger = YlManagedBufferLedger()
    let converter = LifetimePCMConverter()
    let output = TestAudioOutput()
    let renderer = YlAudioRenderer(bufferScope: try ledger.makeScope(maxBytes: nil),
      converter: converter, output: output)
    defer { renderer.dispose() }
    try renderer.configure(stream: .init(codec: .aac, sampleRate: 48000,
      channelCount: 2, magicCookie: Data(), generation: 1))
    XCTAssertEqual(try renderer.enqueue(packet: .init(data: Data(), ptsUs: 0,
      durationUs: 21333, generation: 1)), .scheduled)
    renderer.flush()
    // A delayed output still owns its pending completion; flushing counters
    // is not permission to release memory that completion still retains.
    XCTAssertEqual(ledger.snapshot.currentBytes, 8192)
    XCTAssertEqual(try renderer.enqueue(packet: .init(data: Data(), ptsUs: 500000,
      durationUs: 21333, generation: 1)), .scheduled)
    XCTAssertEqual(ledger.snapshot.currentBytes, 16384)
    output.retainedCompletion(at: 0)()
    XCTAssertNil(converter.buffers[0].value)
    XCTAssertEqual(ledger.snapshot.currentBytes, 8192)
    XCTAssertEqual(renderer.scheduledBytes, 8192)
    XCTAssertEqual(renderer.scheduledDurationUs, 21333)
    renderer.dispose()
    output.retainedCompletion(at: 1)()
    XCTAssertNil(converter.buffers[1].value)
    XCTAssertEqual(ledger.snapshot.currentBytes, 0)
  }

  func testRenderedClockAtEndDoesNotDrainPendingPlayback() throws {
    let output = TestAudioOutput()
    let renderer = YlAudioRenderer(converter: TestAudioConverter(), output: output)
    defer { renderer.dispose() }
    output.renderedAudioTime = .init(sampleTime: 0, sampleRate: 48000)
    try renderer.configure(stream: .init(codec: .aac, sampleRate: 48000,
      channelCount: 2, magicCookie: Data(), generation: 1))
    XCTAssertEqual(try renderer.enqueue(packet: .init(data: Data(), ptsUs: 0,
      durationUs: 250000, generation: 1)), .scheduled)
    try renderer.play()
    renderer.finishInput()
    output.renderedAudioTime = .init(sampleTime: 48000, sampleRate: 48000)
    XCTAssertEqual(renderer.renderedAudioTime?.sampleTime, 250000)
    XCTAssertTrue(renderer.hasPendingPlayback, "Rendered position is not an output completion")
    XCTAssertEqual(renderer.scheduledDurationUs, 250000)
    output.completeNextBuffer()
    XCTAssertFalse(renderer.hasPendingPlayback)
    XCTAssertNil(renderer.renderedAudioTime, "Finished input may leave the audio clock only after drain")
  }

  func testPausedPlaybackCompletionReleasesCapacityWithoutAdvancingPosition() throws {
    let output = TestAudioOutput()
    let renderer = YlAudioRenderer(converter: TestAudioConverter(), output: output)
    defer { renderer.dispose() }
    output.renderedAudioTime = .init(sampleTime: 0, sampleRate: 48000)
    try renderer.configure(stream: .init(codec: .aac, sampleRate: 48000,
      channelCount: 2, magicCookie: Data(), generation: 1))
    XCTAssertEqual(try renderer.enqueue(packet: .init(data: Data(), ptsUs: 0,
      durationUs: 250000, generation: 1)), .scheduled)
    try renderer.play()
    output.renderedAudioTime = .init(sampleTime: 4800, sampleRate: 48000)
    renderer.pause()
    renderer.setRate(2)
    output.renderedAudioTime = nil
    XCTAssertEqual(renderer.renderedAudioTime?.sampleTime, 100000)
    XCTAssertTrue(renderer.hasPendingPlayback)
    output.completeNextBuffer()
    XCTAssertFalse(renderer.hasPendingPlayback)
    XCTAssertEqual(renderer.scheduledBytes, 0)
    XCTAssertEqual(renderer.renderedAudioTime?.sampleTime, 100000,
      "In-flight completion during pause must not move the media position")
  }

  func testZeroDurationStillRequiresCurrentGenerationPlaybackCompletion() throws {
    let output = TestAudioOutput()
    let converter = TestAudioConverter()
    converter.durationUs = 0
    let renderer = YlAudioRenderer(converter: converter, output: output)
    defer { renderer.dispose() }
    try renderer.configure(stream: .init(codec: .aac, sampleRate: 48000,
      channelCount: 2, magicCookie: Data(), generation: 1))
    XCTAssertEqual(try renderer.enqueue(packet: .init(data: Data(), ptsUs: 0,
      durationUs: 0, generation: 1)), .scheduled)
    XCTAssertEqual(renderer.scheduledDurationUs, 0)
    XCTAssertTrue(renderer.hasPendingPlayback, "Duration statistics cannot prove output drain")
    let stale = output.retainedCompletion(at: 0)
    renderer.flush()
    XCTAssertFalse(renderer.hasPendingPlayback)
    XCTAssertEqual(try renderer.enqueue(packet: .init(data: Data(), ptsUs: 100000,
      durationUs: 0, generation: 1)), .scheduled)
    stale()
    XCTAssertTrue(renderer.hasPendingPlayback, "Old completion must not drain the new generation")
    output.retainedCompletion(at: 1)()
    XCTAssertFalse(renderer.hasPendingPlayback)
  }

  func testResourceRetirementDoesNotCompletePlaybackOrReleaseTimingBudget() throws {
    let ledger = YlManagedBufferLedger()
    let scope = try ledger.makeScope(maxBytes: nil)
    scope.configureTimeline(try YlBoundedBufferPlan(minDurationMs: 0, maxDurationMs: 500, maxBytes: 16 * 1024 * 1024))
    let converter = LifetimePCMConverter()
    let output = SplitAudioOutput()
    let renderer = YlAudioRenderer(bufferScope: scope, converter: converter, output: output)
    defer { renderer.dispose() }
    try renderer.configure(stream: .init(codec: .aac, sampleRate: 48000,
      channelCount: 2, magicCookie: Data(), generation: 1))
    XCTAssertEqual(try renderer.enqueue(packet: .init(data: Data(), ptsUs: 0,
      durationUs: 21333, generation: 1)), .scheduled)
    try renderer.play()
    let underruns = renderer.underrunCount
    XCTAssertEqual(scope.bufferedDurationUs, 21333)
    output.callbacks[0].resourcesReleased()
    output.callbacks[0].resourcesReleased()
    XCTAssertEqual(scope.bufferedDurationUs, 21333)
    XCTAssertNil(converter.buffers[0].value, "Payload must not remain in playback-only metadata")
    XCTAssertEqual(renderer.scheduledBytes, 0)
    XCTAssertEqual(renderer.scheduledDurationUs, 21333)
    XCTAssertTrue(renderer.hasPendingPlayback)
    XCTAssertEqual(renderer.renderedAudioTime?.sampleTime, 0)
    XCTAssertEqual(renderer.underrunCount, underruns)
    XCTAssertEqual(ledger.snapshot.currentBytes, 8192,
      "Conservative budget reservation must outlive early payload retirement")
    output.callbacks[0].playedBack()
    XCTAssertEqual(ledger.snapshot.currentBytes, 0)
    XCTAssertEqual(scope.bufferedDurationUs, 0)
    XCTAssertEqual(renderer.scheduledDurationUs, 0)
    XCTAssertFalse(renderer.hasPendingPlayback)
    XCTAssertEqual(renderer.renderedAudioTime?.sampleTime, 21333)
    output.callbacks[0].playedBack()
    XCTAssertEqual(renderer.underrunCount, underruns + 1)
  }

  func testSplitCompletionKeepsOldGenerationIsolatedAndDisposesOwnPayload() throws {
    let ledger = YlManagedBufferLedger()
    let converter = LifetimePCMConverter()
    let output = SplitAudioOutput()
    let renderer = YlAudioRenderer(bufferScope: try ledger.makeScope(maxBytes: nil),
      converter: converter, output: output)
    try renderer.configure(stream: .init(codec: .aac, sampleRate: 48000,
      channelCount: 2, magicCookie: Data(), generation: 1))
    XCTAssertEqual(try renderer.enqueue(packet: .init(data: Data(), ptsUs: 0,
      durationUs: 21333, generation: 1)), .scheduled)
    renderer.flush()
    XCTAssertEqual(try renderer.enqueue(packet: .init(data: Data(), ptsUs: 500000,
      durationUs: 21333, generation: 1)), .scheduled)
    output.callbacks[0].resourcesReleased()
    XCTAssertNil(converter.buffers[0].value)
    XCTAssertEqual(renderer.scheduledBytes, 8192)
    XCTAssertEqual(ledger.snapshot.currentBytes, 16384)
    output.callbacks[0].playedBack()
    XCTAssertEqual(ledger.snapshot.currentBytes, 8192)
    XCTAssertTrue(renderer.hasPendingPlayback)
    XCTAssertEqual(renderer.scheduledDurationUs, 21333)
    renderer.dispose()
    output.callbacks[1].playedBack() // Complete directly, without a resource notification.
    XCTAssertNil(converter.buffers[1].value)
    XCTAssertEqual(ledger.snapshot.currentBytes, 0)
    output.callbacks[1].resourcesReleased()
    XCTAssertFalse(renderer.hasPendingPlayback)
  }

  func testSplitResourceRetirementWhilePausedDoesNotAdvanceMediaTime() throws {
    let output = SplitAudioOutput()
    let renderer = YlAudioRenderer(converter: TestAudioConverter(), output: output)
    defer { renderer.dispose() }
    output.renderedAudioTime = .init(sampleTime: 0, sampleRate: 48000)
    try renderer.configure(stream: .init(codec: .aac, sampleRate: 48000,
      channelCount: 2, magicCookie: Data(), generation: 1))
    XCTAssertEqual(try renderer.enqueue(packet: .init(data: Data(), ptsUs: 0,
      durationUs: 250000, generation: 1)), .scheduled)
    try renderer.play()
    output.renderedAudioTime = .init(sampleTime: 4800, sampleRate: 48000)
    renderer.pause(); renderer.setRate(2); output.renderedAudioTime = nil
    output.callbacks[0].resourcesReleased()
    XCTAssertTrue(renderer.hasPendingPlayback)
    XCTAssertEqual(renderer.renderedAudioTime?.sampleTime, 100000)
    output.callbacks[0].playedBack()
    XCTAssertFalse(renderer.hasPendingPlayback)
    XCTAssertEqual(renderer.renderedAudioTime?.sampleTime, 100000)
  }

  func testSplitCompletionConcurrentDuplicatesAndReentryAreOneShot() {
    let group = YlAudioCompletionGroup()
    let countLock = NSLock()
    var resources = 0; var playback = 0; var reentries = 0
    let callbacks = group.makeCallbacks(releaseResources: {
      countLock.lock(); resources += 1; countLock.unlock()
      group.makeCompletion { countLock.lock(); reentries += 1; countLock.unlock() }()
    }, completePlayback: {
      countLock.lock(); playback += 1; countLock.unlock()
    })
    let finished = expectation(description: "Concurrent split completions finish")
    DispatchQueue.global().async {
      DispatchQueue.concurrentPerform(iterations: 200) { index in
        if index.isMultiple(of: 2) { callbacks.resourcesReleased() }
        else { callbacks.playedBack() }
      }
      finished.fulfill()
    }
    wait(for: [finished], timeout: 5)
    countLock.lock(); let actual = [resources, playback, reentries]; countLock.unlock()
    XCTAssertEqual(actual, [1, 1, 1])
  }

  func testDroppingSplitCallbacksReleasesOnlyTheirOwnUndeliveredPayload() {
    let group = YlAudioCompletionGroup()
    var first: NSObject? = NSObject(); var second: NSObject? = NSObject()
    weak var firstWeak = first; weak var secondWeak = second
    var callbacks: YlAudioOutputCallbacks? = group.makeCallbacks(
      releaseResources: { [value = first!] in withExtendedLifetime(value) {} },
      completePlayback: {})
    let other = group.makeCallbacks(
      releaseResources: { [value = second!] in withExtendedLifetime(value) {} },
      completePlayback: {})
    first = nil; second = nil
    XCTAssertNotNil(firstWeak); XCTAssertNotNil(secondWeak)
    withExtendedLifetime(callbacks) {}
    callbacks = nil
    XCTAssertNil(firstWeak); XCTAssertNotNil(secondWeak)
    other.playedBack()
    XCTAssertNil(secondWeak)
  }

  private final class SplitAudioOutput: YlAudioOutputDriving {
    var volume: Float = 1
    var rate: Float = 1
    var renderedAudioTime: YlRenderedAudioTime?
    var callbacks: [YlAudioOutputCallbacks] = []
    func configure(sampleRate: Double, channelCount: Int) throws {}
    func schedule(_ buffer: YlScheduledAudioBuffer, completion: @escaping () -> Void) {
      XCTFail("Renderer must submit distinct resource and playback callbacks")
    }
    func schedule(_ buffer: YlScheduledAudioBuffer, callbacks: YlAudioOutputCallbacks) {
      self.callbacks.append(callbacks)
    }
    func play() throws {}
    func pause() {}
    func reset() {}
    func dispose() {}
  }

  private final class WeakPCM {
    weak var value: AVAudioPCMBuffer?
    init(_ value: AVAudioPCMBuffer) { self.value = value }
  }
  private final class LifetimePCMConverter: YlAudioPacketConverting {
    var reservedScope: YlManagedBufferScope?
    var reservesOutputBuffers: Bool { reservedScope != nil }
    var markSamples = false
    var outputFrames: AVAudioFrameCount = 1024
    var outputDuration: Int64 = 21333
    var format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000,
      channels: 2, interleaved: YlAudioFormatPolicy.usesInterleavedPCM)!
    var buffers: [WeakPCM] = []
    var pcmFormat: AVAudioFormat? { format }
    func configure(stream: YlAudioStreamConfiguration) throws {}
    func estimateOutput(for packet: YlCompressedAudioPacket) -> YlAudioBufferEstimate {
      .init(durationUs: outputDuration, byteCount: Int(outputFrames) * 8)
    }
    func convert(packet: YlCompressedAudioPacket) throws -> YlScheduledAudioBuffer? {
      let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: outputFrames)!
      pcm.frameLength = outputFrames
      for buffer in UnsafeMutableAudioBufferListPointer(pcm.mutableAudioBufferList) {
        if let bytes = buffer.mData { memset(bytes, 0, Int(buffer.mDataByteSize)) }
      }
      if markSamples, let channels = pcm.floatChannelData {
        for channel in 0..<2 { for frame in 0..<Int(outputFrames) { channels[channel][frame] = Float(channel*10000+frame) } }
      }
      buffers.append(WeakPCM(pcm))
      let token = try reservedScope?.require(category: .scheduledAudio, bytes: Int(outputFrames) * 8)
      _ = token?.carryTiming(ptsUs: packet.ptsUs, durationUs: outputDuration)
      return .init(reservation: token, payload: pcm, ptsUs: packet.ptsUs, durationUs: outputDuration,
        byteCount: Int(outputFrames) * 8, generation: packet.generation)
    }
  }

  func testOpusTrimmingPrerollResetAndSafeFailure() throws {
    let converter = YlAppleCompressedAudioConverter()
    let head = Data([79,112,117,115,72,101,97,100,1,2,56,1,128,187,0,0,0,0,0])
    try converter.configure(stream: .init(codec: .opus, sampleRate: 48000,
      channelCount: 2, magicCookie: head, generation: 9))
    let silence = Data([0xfc, 0xff, 0xfe])
    let first = YlCompressedAudioPacket(data: silence, ptsUs: -6500,
      durationUs: Int64.max, generation: 9, skipSamples: 312)
    let estimate = converter.estimateOutput(for: first)
    XCTAssertEqual(estimate.byteCount, 5760 * 8)
    XCTAssertEqual(estimate.durationUs, 120000)
    let trimmed = try XCTUnwrap(converter.convert(packet: first))
    XCTAssertEqual(trimmed.ptsUs, 0)
    XCTAssertEqual(trimmed.durationUs, 13500)
    XCTAssertEqual((trimmed.payload as? AVAudioPCMBuffer)?.frameLength, 648)
    XCTAssertEqual(trimmed.generation, 9)
    converter.reset()
    XCTAssertNil(try converter.convert(packet: .init(data: silence, ptsUs: 1000000,
      durationUs: 20000, generation: 9, presentationStartUs: 1030000)))
    let cut = try XCTUnwrap(converter.convert(packet: .init(data: silence, ptsUs: 1020000,
      durationUs: 20000, generation: 9, discardSamples: 48, presentationStartUs: 1030000)))
    XCTAssertEqual(cut.ptsUs, 1030000)
    XCTAssertEqual(cut.durationUs, 9000)
    XCTAssertEqual((cut.payload as? AVAudioPCMBuffer)?.frameLength, 432)
    converter.reset()
    let reset = try XCTUnwrap(converter.convert(packet: first))
    XCTAssertEqual((reset.payload as? AVAudioPCMBuffer)?.frameLength, 648)
    XCTAssertThrowsError(try converter.convert(packet: .init(data: Data([0xff,0x3f]),
      ptsUs: 0, durationUs: 20000, generation: 9))) { error in
      XCTAssertEqual((error as? NativePlayerError)?.code, "decoder.audio_opus_failed")
    }
    for channels in [0,3] {
      XCTAssertThrowsError(try converter.configure(stream: .init(codec: .opus,
        sampleRate: 48000, channelCount: channels, magicCookie: head, generation: 9)))
    }
  }

  func testFLACDecodesExactMono16AndStereo24SamplesIncludingShortFinalPacketAndReset() throws {
    // Owned integer ramps, 1000 frames at 48 kHz. Host FFmpeg 8.0.1 FLAC,
    // -frame_size 576; expected PCM is independently computed below.
    let fixtures: [(Int, Int, String, [(Int, String)])] = [
      (16, 1, "AkACQAACEwAClQu4APAAAAPoTudV7k7wxTEl3pHrSkX4Fg==", [(576, "//gqCADmQIrQ5z+pFQ2ZLlypMiRfddbZXXVTIKFHFFOV3X2zZGTGNc95BJJRZhhpx54gqJEkTKFCpYuXMGTJo2cOHTfP35AQkJERkhISkxOTlBSUlRlZYWFpcXl5gYmJkZmhoamxubmcHJydHZ4eHp8fn4gEIhEQjEgkOikYjkckEkkkolkwmE0nE8nlAolI6kUyoVCqViuVywWS0Wi2XC4XS8Xzr5gMJiMRjMhkMpmM5nNBpNRqNZsO2G03G83nA4nI5HM6HQ6nY7nc8Hk70ej2fD4fT8fz+IAgiEIQhiIIgiiMhDkORBEkURRFkYRhGkcR5HkgSJJEkSaEoShKksS5LkwTJNE0TZOE4TpPE+T5QIUJRFEUZSFIUpTFOU5UFSVRVFWVhWFahXFeV5YFiWRZFmWhaFqWxbluXBcl0XSF2XheF6Xxfl+YBgmEYRhmIYhimMY5joZBkmUZRlmYZhmmcZ5nmgaJpGkaZqGohqmsa5rmwbJtG0bZuG4bpvG+b5wHCcSHEcZyHIcpzHOc50HSdR1HWdh2Hadx3od54HieR5Hmeh6Hqex7nufB8n0fR9n4n+P6/z/v+QAgJAiBEDIIQQgpBiDkHIQQlKFEKIWQwhhDSHEPIeRAiJEiJETIoRQipFkouRcjBGSNEaI2RwjhHSPEfI+SAkJIiREjZJIkkSSpJkk6ScAAAACTfArgUwJ4E8CWBHAhgQwH4DsBsxYk880skl7VrT/7cnMVmchCmOcQUYYcIXjrz75AiSJEyhQqWLlzBkrRo2cOHTx8+ICIkJCYoKCosZOTlBSVFRWWFhaXF5eYGJkZGZmhoamxubnBydHR2eHh6fH5+IDoJCIRDIhEIpGI5HJBJJRKJZMJhNBLVQ=="), (424, "//h6CAEBp8VA1LDnP4oN/T2+Pr8/kAgkIhkQiEUjEckEklEsmE0nE8oFEpFMqFUrFcsFktFsuF0vF8wGExGMyGUzGc0Gk1Gs2I7Xc73g8Xk83o9Xs93w+X0+34/X8/yAIEgiDIQhSGIciCJIoiyMI0jiOI8kCRJIkyUJUliXJgmSaJsnCdJ4nygQoSiKMpClKYpyoKkqirKwrSuK8sCxLIsy0LUti3LguS6LsvC9L4vzAMEwjDMQxTGMcyDJMoyzMM0zjPNA0TSNM1DVQ1jXNg2TZNo2zcN03jfOA4TiOM5DlOY5zoOk6jrOw7TuO88DxPI8z0PU9j3Pg+T6Ps/D9P4/xACBEEIMQghRDCHEQIlKFELIYQ0hxDyIERIkRMihFSLEXIwRkjRGyOEdI8R8kBISREjJGSQkpJiTkoJSSolZLCWkuJeTAmJMiZk0JqTYm5OCck6J2Twnq6fKfqgKgqhKhqiKiqjKjqkKkqlKlqmKmqnKnqoKoqpKpqqKqqrKrqsKsqtKtquKuqvKvqwAAAAAAAAAAn9ibiZiZiXiViTiRiPiNiLiJiHiFiDiBh/h9Z7eXd1c3FvbWtpZ2VjYV9dW1lXVVNRT01LSUdFQ0H/99+e/Xnx37denPlx4b923Zr1aa43210zyyxwwRSTUVWXYZabcdefIESRMoVLFzBk0bOHTx8QERITFBUWFxgZGgABr")]),
      (24, 2, "AkACQAADnwAEzQu4A3AAAAPoBAnqjMe7WPsv7qc4O7XlIA==", [(576, "//gqHADlToXuAIYM74Yr3oZKzYZpvIaIq4anmobGieYtjJLmtdrdCbSduaJHftugZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWVlZWTpjEh5jjdpkCZZkhVJlAQ5lfMpl+IZmdEOYtjZLktdrdCbSduaJHftugZSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJS6Ks="), (424, "//h6HAEBp/pOy4fAy6avy8Wey+SNzAN8zCJrzEFazGBJ5i2Dkwq1kt2Js8264kW+3SBnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJyTt5eR959Nt6cJd67FN7aA9748t8X4d820OYtu5JUtlrdEbLdv+I2Pu+gZOTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTtk6")]),
    ]
    for (bits, channels, encodedCookie, packets) in fixtures {
      let converter = YlAppleCompressedAudioConverter()
      let cookie = try XCTUnwrap(Data(base64Encoded: encodedCookie))
      let stream = YlAudioStreamConfiguration(codec: .flac, sampleRate: 48_000,
        channelCount: channels, magicCookie: cookie, generation: 3)
      try converter.configure(stream: stream)
      for _ in 0..<2 {
        var sampleIndex = 0
        for (frames, encoded) in packets {
          let packet = YlCompressedAudioPacket(data: try XCTUnwrap(Data(base64Encoded: encoded)),
            ptsUs: Int64(sampleIndex) * 1_000_000 / 48_000,
            durationUs: Int64.max, generation: 3)
          let estimate = converter.estimateOutput(for: packet)
          XCTAssertLessThanOrEqual(estimate.byteCount, 577 * channels * 4)
          XCTAssertLessThanOrEqual(estimate.durationUs, 12_000)
          let result = try XCTUnwrap(converter.convert(packet: packet))
          let pcm = try XCTUnwrap(result.payload as? AVAudioPCMBuffer)
          XCTAssertEqual(Int(pcm.frameLength), frames)
          XCTAssertEqual(pcm.frameCapacity, UInt32(frames))
          XCTAssertEqual(result.ptsUs, packet.ptsUs)
          XCTAssertEqual(result.generation, 3)
          XCTAssertEqual(result.byteCount, frames * channels * 4)
          let samples = try XCTUnwrap(pcm.floatChannelData)
          for frame in 0..<frames {
            for channel in 0..<channels {
              let index = sampleIndex + frame
              let integer = bits == 16 ? (index * 137) % 60000 - 30000
                : (index * 7919 + channel * 1234567) % 16000000 - 8000000
              let expected = Float(integer) / (bits == 16 ? 32768 : 8388608)
              let actual = pcm.format.isInterleaved ? samples[0][frame * channels + channel] : samples[channel][frame]
              XCTAssertEqual(actual, expected, accuracy: 0.0000001)
            }
          }
          sampleIndex += frames
        }
        XCTAssertEqual(sampleIndex, 1000)
        converter.reset()
      }
      for badPacket in [Data(), Data([0xff, 0xf8, 0x70, 0x08, 0, 0xff, 0xff, 0]),
                        Data([0xff, 0xf8, 0x70, 0x08, 0xff, 0, 0])] {
        XCTAssertThrowsError(try converter.convert(packet: YlCompressedAudioPacket(
          data: badPacket, ptsUs: 0, durationUs: 0, generation: 3)))
      }
      for badCookie in [Data(), cookie.dropLast(), cookie + Data([0])] {
        XCTAssertThrowsError(try converter.configure(stream: YlAudioStreamConfiguration(
          codec: .flac, sampleRate: 48_000, channelCount: channels,
          magicCookie: Data(badCookie), generation: 3)))
      }
      for (rate, count) in [(44_100.0, channels), (48_000.0, 6)] {
        XCTAssertThrowsError(try converter.configure(stream: YlAudioStreamConfiguration(
          codec: .flac, sampleRate: rate, channelCount: count, magicCookie: cookie, generation: 3)))
      }
      for offset in [0, 1, 10, 11, 12, 13] {
        var invalid = cookie
        invalid[offset] = offset == 13 ? (invalid[offset] ^ 0x10) : 0xff
        XCTAssertNil(YlFLACConfiguration(stream: YlAudioStreamConfiguration(
          codec: .flac, sampleRate: 48_000, channelCount: channels, magicCookie: invalid, generation: 3)),
          "Mutated STREAMINFO offset \(offset)")
      }
    }
  }


  func testDolbySurroundConvertsCenterWithoutChangingSpeakerOrderAndResets() throws {
    // Synthetic center-only 440 Hz tones, AC-3 / E-AC-3, 48 kHz 5.1(side).
    let fixtures: [(YlAudioCodec, String)] = [
      (.ac3, "C3f6xhRA6/hAPv4Afw8PCEBAQfw8PD+Hh4fw8PDVXVeG+/51fPnz58+fPnz4g0Tx/IkOu+fPnz4/51fPnz58+fPnz4/51fPnz58+fPnz4/51fPnz58+fPnz4/51y/whAgQIECBIAAAAAG+fPG2222228ePHju8gVWXWXW0rDfDTPR8M4sx2lal4f/pdJCaKBoiN2DioVUAAAAN8+fNtttttt48ePHdwAAAA3z582222223jx48d3AAAADfPm2222228ePHju4AAAAbwHwEACob58/fPgAAAABvn0BttttttvHjx47uvbR1l1l1lxrdIHOadej48Vip8s9VcIz9czAvfSwR9Gp1eAAAAG+fPm2222228ePHju4AAAAb58+bbbbbbbx48eO7gAAABvnzbbbbbbePHjx3cAAAAN4D4AAAAAAAAN8+eNtttttt48ePHd8A8AWk2k2kymAmm2kPR9drPCizv0ErSxEToRIEVGQRUxAAAAAA3z582222223jx48d3AAAADfPnzbbbbbbePHjx3cAAAAN8+bbbbbbbx48eO7gAAABvAfAAAAAAAABvnz9ttttttvHjx47ulwnMususustpukDXoV+eOIUBOLYFXsgrgZ00KFy2AvUKqAAAAG+fPm2222228ePHju4AAAAb58+bbbbbbbx48eO7gAAABvnzbbbbbbePHjx3cAAAAN4D4CABUN8+fV3wAAAAA3z5+2222223jx48d3dty6y4040404mc1oVsvxzFw15WXZSZoxdFhftW0i+Kq82sAAAADfPm2222228ePHju4AAAAb58+bbbbbbbx48eO7gAAABvnz5ttttttvHjx47uAAAAGD4AAAAAAAAN8+eNtttttt48ePHd6o9kXE2oyoyo6cBNAki8f4j2WWoJtGZ7wuwXqKUIwyJKxAAAAAA3z5ttttttvHjx47uAAAAG+fPm2222228ePHju4AAAAb58+bbbbbbbx48eO7gAAABgAAAAAAAAAAAAAAAAAAAAAAF2m"),
      (.eac3, "C3cBfz+HwAAgkAAAAgAAAAQYHwB+Hh4BAQEH4eHh+Hh4fh4eFV4b7/nV8+fPnz58+fPiDRPH8iQ6758+fPj/nV8+fPnz58+fPj/nV8+fPnz58+fPj/nV8+fPnz58+fPj/nUAAAAAG+fPn7bbbbbePHjx4XXL9y/em9uHmHmHmXWXWPhnFmO0rUvD/9LpITP0DREbsBxaMqsCpAAAADfPnz5tttttvHjx48AAAADfPnz5tttttvHjx48AAAADfPnzbbbbbePHjx4AAAAG8AVDfPn758AAAABvnz56222223jx48ee1LXSlz9ze3N6dHmHmHmXa9Hx4rFT5Z6q4Rn65mAXvpYIvY2K2coFVIAAAAN8+fPm222228ePHjwAAAAN8+fPm222228ePHjwAAAAN8+fNttttt48ePG4AAAAbwAAAAABvnz58222223jx48eIQA2jMBjMM7szqwNgNiLST0fXazwos79BK0sRE6FEgRUZAhXipqBSwAAAAAN8+fPm222228ePHjwAAAAN8+fPm222228ePHjwAAAAN8+fNttttt48ePG4AAAAbwAAAAABvnz5+222223jx48eZ9pH6TV4muDa3N8w8w8w6wr88cQoCcWwKvZBXAzmaFC5bAF49o0sQKkAAAAN8+fPm222228ePHjwAAAAN8+fPm222228ePHjwAAAAN8+fNttttt48ePG4AAAAbwBUN8+fV3wAAAAG+fPnrbbbbbePHjx4Dj9y/cvnR6dHp0eWXWXWXbZfjmLhrysuykzRi6LIv2raRfhWKWjWtakAAAAN8+fPm222228ePHjwAAAAN8+fPm222228ePHjwAAAAN8+fNttttt48ePG4AAAAbwAAAAABvnz5+222223jx48eHQL2l8Ji8QqtDq0O4i4i5FJF4/xHsstQTaMz3hdhL1FKEUKSOyagUsAAAAADfPnz5tttttvHjx48AAAADfPnz5tttttvHjx48AAAADfPnzbbbbbePHjxuAAAAG8AAAAAAAE9R")
    ]
    for (codec, encoded) in fixtures {
      let converter = YlAppleCompressedAudioConverter()
      try converter.configure(stream: YlAudioStreamConfiguration(
        codec: codec, sampleRate: 48_000, channelCount: 6,
        magicCookie: Data(), generation: 1, channelMask: 0x60f
      ))
      let data = try XCTUnwrap(Data(base64Encoded: encoded))
      for _ in 0..<2 {
        var decoded: YlScheduledAudioBuffer?
        for index in 0..<4 {
          decoded = try converter.convert(packet: YlCompressedAudioPacket(
            data: data, ptsUs: Int64(index) * 32_000, durationUs: 32_000, generation: 1))
          if decoded != nil { break }
        }
        let buffer = try XCTUnwrap(decoded)
        let pcm = try XCTUnwrap(buffer.payload as? AVAudioPCMBuffer)
        XCTAssertGreaterThan(pcm.frameLength, 0)
        XCTAssertEqual(pcm.format.channelCount, 6)
        let samples = try XCTUnwrap(pcm.floatChannelData)
        var energy = [Double](repeating: 0, count: 6)
        for frame in 0..<Int(pcm.frameLength) {
          for channel in 0..<6 {
            let value = pcm.format.isInterleaved ? samples[0][frame * 6 + channel] : samples[channel][frame]
            energy[channel] += Double(value * value)
          }
        }
        XCTAssertGreaterThan(energy[2], 1, "Center signal must remain in the center channel")
        for channel in [0, 1, 3, 4, 5] { XCTAssertLessThan(energy[channel], energy[2] * 0.001) }
        XCTAssertEqual(buffer.byteCount, Int(pcm.frameLength) * 6 * MemoryLayout<Float>.size)
        converter.reset()
      }
    }
  }

  func testDolbyAudioRejectsMissingOrMismatchedSpeakerLayouts() {
    for codec: YlAudioCodec in [.ac3, .eac3] {
      for mask: UInt64 in [0, 3, 0x8000000000000000] {
        let converter = YlAppleCompressedAudioConverter()
        XCTAssertThrowsError(try converter.configure(stream: YlAudioStreamConfiguration(
          codec: codec, sampleRate: 48_000, channelCount: 6,
          magicCookie: Data(), generation: 1, channelMask: mask)))
      }
    }
  }

  func testDolbySurroundSystemOutputCanSwitchToAAC() throws {
    let renderer = YlAudioRenderer()
    defer { renderer.dispose() }
    for codec: YlAudioCodec in [.ac3, .eac3, .aac] {
      try renderer.configure(stream: YlAudioStreamConfiguration(
        codec: codec, sampleRate: 48_000, channelCount: 6,
        magicCookie: codec == .aac ? Data([0x11, 0xb0]) : Data(),
        generation: 1, channelMask: 0x60f))
    }
  }


  func testAACSurroundRejectsMissingOrMismatchedChannelConfiguration() {
    for cookie in [Data(), Data([0x11]), Data([0x11, 0x90])] {
      let converter = YlAppleCompressedAudioConverter()
      XCTAssertThrowsError(try converter.configure(stream: YlAudioStreamConfiguration(
        codec: .aac, sampleRate: 48_000, channelCount: 6,
        magicCookie: cookie, generation: 1
      )))
    }
  }

  func testAACSurroundConvertsAllSixChannelsWithExplicitLayout() throws {
    let converter = YlAppleCompressedAudioConverter()
    try converter.configure(stream: YlAudioStreamConfiguration(
      codec: .aac, sampleRate: 48_000, channelCount: 6,
      magicCookie: Data([0x11, 0xb0]), generation: 1
    ))
    // Synthetic AAC-LC 5.1 silence, generated from anullsrc (48 kHz).
    let data = Data([0x01, 0x18, 0x20, 0x01, 0x08, 0x80, 0x23, 0x04, 0x60,
                     0x23, 0x10, 0x04, 0x60, 0x8c, 0x0c, 0x23, 0x00, 0x00, 0xe0])
    var decoded: YlScheduledAudioBuffer?
    for index in 0..<4 {
      decoded = try converter.convert(packet: YlCompressedAudioPacket(
        data: data, ptsUs: Int64(index) * 21_333, durationUs: 21_333, generation: 1
      ))
      if decoded != nil { break }
    }
    let buffer = try XCTUnwrap(decoded)
    let pcm = try XCTUnwrap(buffer.payload as? AVAudioPCMBuffer)
    XCTAssertEqual(pcm.frameLength, 1024)
    XCTAssertEqual(pcm.format.channelCount, 6)
    XCTAssertEqual(pcm.format.channelLayout?.layoutTag, kAudioChannelLayoutTag_AAC_5_1)
    XCTAssertEqual(buffer.byteCount, 1024 * 6 * MemoryLayout<Float>.size)
  }

  func testAACSurroundConfiguresTheSystemOutputAndCanReconfigureStereo() throws {
    let renderer = YlAudioRenderer()
    defer { renderer.dispose() }
    try renderer.configure(stream: YlAudioStreamConfiguration(
      codec: .aac, sampleRate: 48_000, channelCount: 6,
      magicCookie: Data([0x11, 0xb0]), generation: 1
    ))
    try renderer.configure(stream: YlAudioStreamConfiguration(
      codec: .aac, sampleRate: 44_100, channelCount: 2,
      magicCookie: Data([0x12, 0x10]), generation: 2
    ))
  }

  private final class TestAudioConverter: YlAudioPacketConverting {
    var durationUs: Int64 = 250_000
    func configure(stream: YlAudioStreamConfiguration) throws {}

    func estimateOutput(
      for packet: YlCompressedAudioPacket
    ) -> YlAudioBufferEstimate {
      YlAudioBufferEstimate(durationUs: durationUs, byteCount: 1_000)
    }

    func convert(
      packet: YlCompressedAudioPacket
    ) throws -> YlScheduledAudioBuffer? {
      YlScheduledAudioBuffer(
        payload: NSObject(),
        ptsUs: packet.ptsUs,
        durationUs: durationUs,
        byteCount: 1_000,
        generation: packet.generation
      )
    }
  }


  private final class TestAudioOutput: YlAudioOutputDriving {
    var volume: Float = 1
    var rate: Float = 1
    var failConfigure = false
    var clockAlignmentRequests: [Bool] = []
    var configuredRates: [Double] = []
    func configure(format: AVAudioFormat, aligningClockDomains: Bool) throws {
      configuredRates.append(format.sampleRate)
      try configure(sampleRate: format.sampleRate, channelCount: Int(format.channelCount),
        aligningClockDomains: aligningClockDomains)
    }
    var configuredChannels = 0
    func configure(sampleRate: Double, channelCount: Int, aligningClockDomains: Bool) throws {
      clockAlignmentRequests.append(aligningClockDomains)
      try configure(sampleRate: sampleRate, channelCount: channelCount)
    }
    var clockInvalidation: (() -> Void)?
    func setClockInvalidationHandler(_ handler: (() -> Void)?) { clockInvalidation = handler }
    var outputClock: YlRenderedAudioTime?
    var presentationAudioTime: YlRenderedAudioTime? { outputClock ?? renderedAudioTime }
    var rawClock: YlRenderedAudioTime?
    var clockRead: (() -> YlRenderedAudioTime?)?
    var renderedAudioTime: YlRenderedAudioTime? {
      get { clockRead?() ?? rawClock }
      set { rawClock = newValue }
    }
    private(set) var playCount = 0
    private(set) var isPlaying = false
    var onSchedule: (() -> Void)?
    private var completions: [() -> Void] = []

    func configure(sampleRate: Double, channelCount: Int) throws {
      configuredChannels = channelCount
      if failConfigure { throw NSError(domain: "ClockOwnerTest", code: 1) }
    }
    func schedule(_ buffer: YlScheduledAudioBuffer, completion: @escaping () -> Void) {
      completions.append(completion)
      onSchedule?()
    }
    func play() throws { playCount += 1; isPlaying = true }
    func pause() { isPlaying = false }
    func reset() {}
    func dispose() {}

    func retainedCompletion(at index: Int) -> () -> Void { completions[index] }

    func completeNextBuffer() {
      guard !completions.isEmpty else { return }
      completions.removeFirst()()
    }
  }


  func testSystemAudioKeepsNeutralPitchAndRealtimeSmoothnessAcrossRateChanges() throws {
    let output = YlSystemAudioOutput()
    defer { output.dispose() }

    output.rate = 3

    let timePitch = try XCTUnwrap(
      Mirror(reflecting: output).children.first {
        $0.label == "timePitch"
      }?.value as? AVAudioUnitTimePitch
    )
    XCTAssertEqual(timePitch.rate, 3)
    XCTAssertEqual(timePitch.pitch, 0)
    XCTAssertEqual(timePitch.overlap, 8)

    output.rate = 1
    XCTAssertEqual(timePitch.rate, 1)
    XCTAssertEqual(timePitch.pitch, 0)
    XCTAssertEqual(timePitch.overlap, 8)
  }


  func testPauseDuringAudioSchedulingCancelsPendingAutomaticRestart() throws {
    let output = TestAudioOutput()
    let renderer = YlAudioRenderer(converter: TestAudioConverter(), output: output)
    try renderer.configure(stream: YlAudioStreamConfiguration(
      codec: .aac, sampleRate: 48_000, channelCount: 2,
      magicCookie: Data(), generation: 1
    ))
    try renderer.play()
    output.onSchedule = { renderer.pause() }

    XCTAssertEqual(try renderer.enqueue(packet: YlCompressedAudioPacket(
      data: Data([1]), ptsUs: 0, durationUs: 250_000, generation: 1
    )), .scheduled)

    XCTAssertFalse(output.isPlaying, "A completed pause must cancel the automatic restart.")
  }


  func testConcurrentPauseFinishesAfterAnInProgressAudioEnqueue() throws {
    let output = TestAudioOutput()
    let renderer = YlAudioRenderer(converter: TestAudioConverter(), output: output)
    try renderer.configure(stream: YlAudioStreamConfiguration(
      codec: .aac, sampleRate: 48_000, channelCount: 2,
      magicCookie: Data(), generation: 1
    ))
    try renderer.play()
    let entered = DispatchSemaphore(value: 0)
    let releaseSchedule = DispatchSemaphore(value: 0)
    let enqueued = DispatchSemaphore(value: 0)
    let paused = DispatchSemaphore(value: 0)
    output.onSchedule = {
      entered.signal()
      _ = releaseSchedule.wait(timeout: .now() + 2)
    }
    DispatchQueue.global().async {
      defer { enqueued.signal() }
      do {
        _ = try renderer.enqueue(packet: YlCompressedAudioPacket(
          data: Data([1]), ptsUs: 0, durationUs: 250_000, generation: 1
        ))
      } catch { XCTFail("Unexpected enqueue error: \(error)") }
    }
    XCTAssertEqual(entered.wait(timeout: .now() + 1), .success)
    DispatchQueue.global().async { renderer.pause(); paused.signal() }
    // A concurrent pause cannot be overtaken by the pending restart.
    XCTAssertEqual(paused.wait(timeout: .now() + 0.05), .timedOut)
    releaseSchedule.signal()
    XCTAssertEqual(enqueued.wait(timeout: .now() + 1), .success)
    XCTAssertEqual(paused.wait(timeout: .now() + 1), .success)
    XCTAssertFalse(output.isPlaying)
  }


  func testAACPacketFromFallbackFixtureConvertsToPCM() throws {
    let exampleRoot = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
    let fixture = exampleRoot.appendingPathComponent(
      "assets/test_media/h264_aac.flv"
    )
    var context: YLFMediaContextRef?
    var mediaInfo = YLFMediaInfo()
    let openResult = fixture.withUnsafeFileSystemRepresentation { path in
      ylf_open_local(path, &context, &mediaInfo)
    }
    XCTAssertEqual(openResult, Int32(YLFResultOK))
    guard let context else {
      XCTFail("The FLV fixture did not open.")
      return
    }
    var ownedContext: YLFMediaContextRef? = context
    defer { ylf_close(&ownedContext) }

    var audioStream: YLFStreamInfo?
    for index in 0..<mediaInfo.stream_count {
      var stream = YLFStreamInfo()
      if ylf_copy_stream_info(context, index, &stream) == 0,
         Int(stream.kind) == YLFStreamAudio,
         Int(stream.codec) == YLFCodecAAC {
        audioStream = stream
        break
      }
    }
    guard let audioStream else {
      XCTFail("The FLV fixture has no AAC stream.")
      return
    }

    let cookieSize = ylf_stream_codec_config_size(context, audioStream.index)
    var cookie = [UInt8](repeating: 0, count: cookieSize)
    XCTAssertEqual(
      ylf_copy_stream_codec_config(
        context,
        audioStream.index,
        &cookie,
        cookie.count
      ),
      0
    )
    let converter = YlAppleCompressedAudioConverter()
    try converter.configure(stream: YlAudioStreamConfiguration(
      codec: .aac,
      sampleRate: Double(audioStream.sample_rate),
      channelCount: Int(audioStream.channel_count),
      magicCookie: Data(cookie),
      generation: 1
    ))

    for _ in 0..<256 {
      var packetRef: YLFPacketRef?
      let readResult = ylf_read_packet(context, &packetRef)
      guard readResult == Int32(YLFResultOK), let packet = packetRef else { break }
      let streamIndex = ylf_packet_stream_index(packet)
      guard streamIndex == audioStream.index,
            let bytes = ylf_packet_data(packet) else {
        ylf_packet_release(&packetRef)
        continue
      }
      let compressed = YlCompressedAudioPacket(
        data: Data(bytes: bytes, count: ylf_packet_size(packet)),
        ptsUs: ylf_packet_pts_us(packet),
        durationUs: ylf_packet_duration_us(packet),
        generation: 1
      )
      ylf_packet_release(&packetRef)

      if let decoded = try converter.convert(packet: compressed) {
        XCTAssertGreaterThan(decoded.durationUs, 0)
        XCTAssertGreaterThan(decoded.byteCount, 0)
        XCTAssertEqual(decoded.ptsUs, 62_000)
        return
      }
    }

    XCTFail("The FLV fixture produced no AAC packet.")
  }


  func testAACConverterDoesNotConsumeCompressedPacketsWithoutPCMOutput() throws {
    let exampleRoot = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
    let fixture = exampleRoot.appendingPathComponent(
      "assets/test_media/h264_aac.flv"
    )
    var context: YLFMediaContextRef?
    var mediaInfo = YLFMediaInfo()
    XCTAssertEqual(
      fixture.withUnsafeFileSystemRepresentation { path in
        ylf_open_local(path, &context, &mediaInfo)
      },
      Int32(YLFResultOK)
    )
    let openedContext = try XCTUnwrap(context)
    var ownedContext: YLFMediaContextRef? = openedContext
    defer { ylf_close(&ownedContext) }

    var audioStream: YLFStreamInfo?
    for index in 0..<mediaInfo.stream_count {
      var stream = YLFStreamInfo()
      if ylf_copy_stream_info(openedContext, index, &stream) == 0,
         Int(stream.kind) == YLFStreamAudio,
         Int(stream.codec) == YLFCodecAAC {
        audioStream = stream
        break
      }
    }
    let stream = try XCTUnwrap(audioStream)
    let cookieSize = ylf_stream_codec_config_size(openedContext, stream.index)
    var cookie = [UInt8](repeating: 0, count: cookieSize)
    XCTAssertEqual(
      ylf_copy_stream_codec_config(
        openedContext,
        stream.index,
        &cookie,
        cookie.count
      ),
      0
    )
    let converter = YlAppleCompressedAudioConverter()
    try converter.configure(stream: YlAudioStreamConfiguration(
      codec: .aac,
      sampleRate: Double(stream.sample_rate),
      channelCount: Int(stream.channel_count),
      magicCookie: Data(cookie),
      generation: 1
    ))

    var compressedPacketCount = 0
    var pcmBufferCount = 0
    while compressedPacketCount < 120 {
      var packetRef: YLFPacketRef?
      guard ylf_read_packet(openedContext, &packetRef) == Int32(YLFResultOK),
            let packet = packetRef else { break }
      guard ylf_packet_stream_index(packet) == stream.index,
            let bytes = ylf_packet_data(packet) else {
        ylf_packet_release(&packetRef)
        continue
      }
      let compressed = YlCompressedAudioPacket(
        data: Data(bytes: bytes, count: ylf_packet_size(packet)),
        ptsUs: ylf_packet_pts_us(packet),
        durationUs: ylf_packet_duration_us(packet),
        generation: 1
      )
      ylf_packet_release(&packetRef)
      compressedPacketCount += 1
      if try converter.convert(packet: compressed) != nil {
        pcmBufferCount += 1
      }
    }

    XCTAssertGreaterThan(compressedPacketCount, 50)
    XCTAssertGreaterThanOrEqual(
      pcmBufferCount,
      compressedPacketCount - 1,
      "compressed=\(compressedPacketCount), pcm=\(pcmBufferCount)"
    )
  }


  func testMacOSAudioUsesNonInterleavedPCMAndCountsEveryChannel() {
    XCTAssertFalse(YlAudioFormatPolicy.usesInterleavedPCM)
    XCTAssertEqual(
      YlAudioFormatPolicy.byteCount(
        frameCount: 100,
        bytesPerFrame: 4,
        channelCount: 2
      ),
      800
    )
  }


  func testAudioRendererPreservesWallClockBufferAtThreeTimesSpeed() throws {
    let renderer = YlAudioRenderer(
      maxScheduledDurationUs: 500_000,
      maxScheduledBytes: 10_000,
      converter: TestAudioConverter(),
      output: TestAudioOutput()
    )
    try renderer.configure(stream: YlAudioStreamConfiguration(
      codec: .aac,
      sampleRate: 48_000,
      channelCount: 2,
      magicCookie: Data([0x12, 0x10]),
      generation: 1
    ))
    renderer.setRate(3)
    let packet = YlCompressedAudioPacket(
      data: Data([1]),
      ptsUs: 0,
      durationUs: 250_000,
      generation: 1
    )

    for _ in 0..<6 {
      XCTAssertEqual(try renderer.enqueue(packet: packet), .scheduled)
    }
    XCTAssertEqual(renderer.scheduledDurationUs, 1_500_000)
    XCTAssertEqual(
      try renderer.enqueue(packet: packet),
      .wouldExceedDuration
    )
  }


  func testFallbackAudioBufferKeepsOneSecondOfHeadroomAtThreeTimesSpeed() throws {
    let renderer = YlAudioRenderer(
      bufferBudget: YlFallbackBufferBudget(
        networkBytes: 1_000,
        scheduledAudioBytes: 100_000,
        inFlightPacketBytes: 1_000
      ),
      converter: TestAudioConverter(),
      output: TestAudioOutput()
    )
    try renderer.configure(stream: YlAudioStreamConfiguration(
      codec: .aac,
      sampleRate: 48_000,
      channelCount: 2,
      magicCookie: Data([0x12, 0x10]),
      generation: 1
    ))
    renderer.setRate(3)
    let packet = YlCompressedAudioPacket(
      data: Data([1]),
      ptsUs: 0,
      durationUs: 250_000,
      generation: 1
    )

    for _ in 0..<12 {
      XCTAssertEqual(try renderer.enqueue(packet: packet), .scheduled)
    }
    XCTAssertEqual(renderer.scheduledDurationUs, 3_000_000)
    XCTAssertEqual(
      try renderer.enqueue(packet: packet),
      .wouldExceedDuration
    )
  }


  func testAudioRendererRestartsOutputAfterTheRunningQueueDrains() throws {
    let output = TestAudioOutput()
    let renderer = YlAudioRenderer(
      maxScheduledDurationUs: 500_000,
      maxScheduledBytes: 10_000,
      converter: TestAudioConverter(),
      output: output
    )
    try renderer.configure(stream: YlAudioStreamConfiguration(
      codec: .aac,
      sampleRate: 48_000,
      channelCount: 2,
      magicCookie: Data([0x12, 0x10]),
      generation: 1
    ))
    let packet = YlCompressedAudioPacket(
      data: Data([1]),
      ptsUs: 0,
      durationUs: 250_000,
      generation: 1
    )

    XCTAssertEqual(try renderer.enqueue(packet: packet), .scheduled)
    try renderer.play()
    XCTAssertEqual(output.playCount, 1)

    output.completeNextBuffer()
    XCTAssertEqual(renderer.underrunCount, 1)
    XCTAssertEqual(try renderer.enqueue(packet: packet), .scheduled)
    XCTAssertEqual(output.playCount, 2)
  }


  func testAudioCatalogExposesAACAndMP3Selection() {
    var aac = YLFStreamInfo()
    aac.index = 3
    aac.kind = Int32(YLFStreamAudio)
    aac.codec = Int32(YLFCodecAAC)
    var mp3 = YLFStreamInfo()
    mp3.index = 4
    mp3.kind = Int32(YLFStreamAudio)
    mp3.codec = Int32(YLFCodecMP3)

    let tracks = YlFallbackTrackCatalog.audioTracks(
      streams: [aac, mp3],
      selectedIndex: mp3.index,
      codecName: { Int($0.codec) == YLFCodecMP3 ? "MP3" : "AAC" }
    )

    XCTAssertEqual(tracks[0].codec, "AAC")
    XCTAssertEqual(tracks[1].codec, "MP3")
    XCTAssertEqual(tracks[1].isSelected, true)
  }

}

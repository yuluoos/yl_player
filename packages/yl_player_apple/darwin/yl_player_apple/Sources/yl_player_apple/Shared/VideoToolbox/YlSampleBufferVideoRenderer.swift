import AVFoundation
import CoreVideo
import ObjectiveC
#if os(iOS)
import UIKit
#endif

private var ylDisplayReservationKey: UInt8 = 0

/// Main-thread endpoint for frames already scheduled by the player clock.
/// Uses original buffers and per-frame metadata, with no SDR intermediate.
final class YlSampleBufferVideoRenderer {
  private weak var container: CALayer?
  private var layer: AVSampleBufferDisplayLayer?
  private var latestFrame: YlVideoSurfaceMailbox.Frame?
  private var statusObservation: NSKeyValueObservation?
  private var failed = false
  private var disposed = false
  private var requesting = false
  var onFailure: ((Error) -> Void)?

  #if os(iOS)
  private let center: NotificationCenter
  private var observers: [NSObjectProtocol] = []
  private var suspended = false
  private weak var replayingLayer: AVSampleBufferDisplayLayer?
  private let requiresFlush: (AVSampleBufferDisplayLayer) -> Bool

  init(center: NotificationCenter = .default,
       requiresFlush: @escaping (AVSampleBufferDisplayLayer) -> Bool = { $0.requiresFlushToResumeDecoding }) {
    self.center = center
    self.requiresFlush = requiresFlush
    observers = [
      center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil,
                         queue: .main) { [weak self] _ in
        guard let self, !self.disposed else { return }
        self.suspended = true
        self.layer?.stopRequestingMediaData()
        self.requesting = false
      },
      center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil,
                         queue: .main) { [weak self] _ in
        guard let self, self.suspended, !self.disposed else { return }
        self.suspended = false
        guard let layer = self.layer, !self.failed else { return }
        // The decoder can lose its resources while suspended. Retire
        // only that invalid layer, keeping the last image and reservation.
        if layer.status == .failed || self.requiresFlush(layer) {
          self.retireLayer()
          self.makeLayer()
        } else if self.latestFrame != nil {
          self.replayingLayer = layer
        }
        if let frame = self.latestFrame { self.display(frame) }
      }
    ]
  }

  // A still-healthy layer may report decoder loss asynchronously when
  // replaying the retained image. Only that layer gets one replacement.
  // Fresh media, detach and clear all disarm this recovery.
  @discardableResult
  func recoverFailedReplay(_ candidate: AVSampleBufferDisplayLayer) -> Bool {
    guard !disposed, !suspended, !failed, candidate === layer,
          candidate === replayingLayer, let frame = latestFrame, container != nil else { return false }
    retireLayer()
    makeLayer()
    display(frame)
    return true
  }

  deinit { observers.forEach(center.removeObserver) }
  #endif

  func attach(_ container: CALayer) {
    guard !disposed else { return }
    retireLayer()
    self.container = container
    makeLayer()
    if let latestFrame { display(latestFrame) }
  }

  func detach(_ container: CALayer) {
    guard self.container === container else { return }
    retireLayer()
    self.container = nil
  }

  func layout() {
    guard let container else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer?.frame = container.bounds
    CATransaction.commit()
  }

  private func makeLayer() {
    guard let container else { return }
    let layer = AVSampleBufferDisplayLayer()
    layer.frame = container.bounds
    #if os(macOS)
    layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
    #endif
    layer.videoGravity = .resize
    container.addSublayer(layer)
    self.layer = layer
    statusObservation = layer.observe(\.status, options: [.new]) { [weak self] layer, _ in
      DispatchQueue.main.async { [weak self, weak layer] in
        guard let self, let layer, self.layer === layer, layer.status == .failed else { return }
        #if os(iOS)
        // Foreground restoration handles this generation. A delayed
        // callback for a retired layer is fenced by the identity above.
        guard !self.suspended, !self.recoverFailedReplay(layer) else { return }
        #endif
        self.fail(layer.error ?? NSError(domain: "YLVideoSurface", code: -1))
      }
    }
  }

  private func retireLayer() {
    #if os(iOS)
    replayingLayer = nil
    #endif
    statusObservation = nil
    layer?.stopRequestingMediaData()
    layer?.flushAndRemoveImage()
    layer?.removeFromSuperlayer()
    layer = nil
    requesting = false
  }

  func publish(_ pixelBuffer: CVPixelBuffer, retaining reservation: AnyObject? = nil) {
    guard !failed, !disposed else { return }
    let frame = YlVideoSurfaceMailbox.Frame(pixelBuffer: pixelBuffer, reservation: reservation)
    #if os(iOS)
    replayingLayer = nil
    #endif
    latestFrame = frame
    display(frame)
  }

  private func display(_ frame: YlVideoSurfaceMailbox.Frame) {
    #if os(iOS)
    guard !suspended else { return }
    #endif
    guard let layer, !failed else { return }
    guard layer.status != .failed else {
      #if os(iOS)
      if recoverFailedReplay(layer) { return }
      #endif
      fail(layer.error ?? NSError(domain: "YLVideoSurface", code: -1)); return
    }
    guard layer.isReadyForMoreMediaData else {
      if !requesting {
        requesting = true
        layer.requestMediaDataWhenReady(on: .main) { [weak self, weak layer] in
          guard let self, let layer, self.layer === layer else { return }
          layer.stopRequestingMediaData()
          self.requesting = false
          if let frame = self.latestFrame { self.display(frame) }
        }
      }
      return
    }
    do { layer.enqueue(try Self.makeSample(frame.pixelBuffer, retaining: frame.reservation)) }
    catch { fail(error) }
  }

  func clear() {
    latestFrame = nil
    failed = false
    // A new display layer fences even delayed system errors from the old epoch.
    retireLayer()
    if !disposed { makeLayer() }
  }

  func dispose() {
    disposed = true
    #if os(iOS)
    observers.forEach(center.removeObserver)
    observers.removeAll()
    #endif
    clear()
    container = nil
    onFailure = nil
  }

  private func fail(_ error: Error) {
    guard !failed else { return }
    failed = true
    onFailure?(error)
  }

  static func makeSample(_ pixelBuffer: CVPixelBuffer, retaining reservation: AnyObject? = nil,
                         timing suppliedTiming: CMSampleTimingInfo? = nil) throws -> CMSampleBuffer {
    var format: CMVideoFormatDescription?
    var status = CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault,
      imageBuffer: pixelBuffer, formatDescriptionOut: &format)
    guard status == noErr, let format else {
      throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
    }
    var timing = suppliedTiming ?? CMSampleTimingInfo(duration: .invalid,
      presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
    var sample: CMSampleBuffer?
    status = CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault,
      imageBuffer: pixelBuffer, formatDescription: format, sampleTiming: &timing,
      sampleBufferOut: &sample)
    guard status == noErr, let sample else {
      throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
    }
    if suppliedTiming == nil, let attachments = CMSampleBufferGetSampleAttachmentsArray(sample,
      createIfNecessary: true) as? [NSMutableDictionary], let first = attachments.first {
      first[kCMSampleAttachmentKey_DisplayImmediately] = true
    }
    // A display layer may retain an old sample after the next frame is published.
    // Charge its memory until that sample actually dies; do not attach to pooled CVBuffers.
    objc_setAssociatedObject(sample, &ylDisplayReservationKey, reservation, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    return sample
  }
}

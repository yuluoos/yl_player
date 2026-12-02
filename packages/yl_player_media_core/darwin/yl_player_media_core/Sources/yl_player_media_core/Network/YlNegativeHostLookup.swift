import Dispatch
import dnssd

/// Confirms an absent address without blocking the connection queue or changing
/// the endpoint, trust evaluation, proxy policy, or connection deadline.
final class YlNegativeHostLookup {
  private var readers: [DNSServiceRef: DispatchSourceRead] = [:]
  private let absent: () -> Void

  init(absent: @escaping () -> Void) { self.absent = absent }

  // All operations and callbacks run on the transport's serial queue.
  func start(name: String, queue: DispatchQueue) {
    for family in [kDNSServiceProtocol_IPv4, kDNSServiceProtocol_IPv6] {
      var service: DNSServiceRef?
      let status = DNSServiceGetAddrInfo(
        &service, DNSServiceFlags(kDNSServiceFlagsReturnIntermediates), 0, DNSServiceProtocol(family), name,
        { service, _, _, error, _, _, _, context in
          guard let service, let context else { return }
          let lookup = Unmanaged<YlNegativeHostLookup>.fromOpaque(context).takeUnretainedValue()
          lookup.answer(service, error: error)
        }, Unmanaged.passUnretained(self).toOpaque())
      guard status == kDNSServiceErr_NoError, let service else { cancel(); return }
      let fd = DNSServiceRefSockFD(service)
      guard fd >= 0 else { DNSServiceRefDeallocate(service); cancel(); return }
      let reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
      readers[service] = reader
      reader.setEventHandler { [weak self] in
        guard let self, self.readers[service] != nil else { return }
        // The synchronous callback's context is valid throughout this call.
        withExtendedLifetime(self) {
          if DNSServiceProcessResult(service) != kDNSServiceErr_NoError { self.cancel() }
        }
      }
      reader.setCancelHandler { DNSServiceRefDeallocate(service) }
      reader.resume()
    }
  }

  private func answer(_ service: DNSServiceRef, error: DNSServiceErrorType) {
    guard let reader = readers[service] else { return }
    // A usable address in either family or an inconclusive resolver error
    // leaves the live connection in charge of the outcome.
    guard error == kDNSServiceErr_NoSuchRecord || error == kDNSServiceErr_NoSuchName else {
      cancel(); return
    }
    readers.removeValue(forKey: service)
    reader.cancel()
    if readers.isEmpty { absent() }
  }

  func cancel() {
    for reader in readers.values { reader.cancel() }
    readers.removeAll()
  }

  deinit { for reader in readers.values { reader.cancel() } }
}

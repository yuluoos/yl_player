// Run against audio_reopen.py from the same directory.
import Foundation
import yl_player_media_core

@main
struct AudioReopen {
  static func main() async throws {
    let origin = URL(string: CommandLine.arguments[1])!
    let scope = try YlManagedBufferLedger(maxBytes: 1024 * 1024).makeScope(maxBytes: nil)
    let proxy = try YlHlsMediaProxy(originURL: origin, headers: [:],
      configuration: .init(map: ["baseRetryDelayMs": 20]), trafficScope: scope, resumeVod: true)
    defer { proxy.cancelAll() }
    let audio = try proxy.proxyURL(for: origin, alternateAudio: true)
    let one = URLSession(configuration: .ephemeral)
    let two = URLSession(configuration: .ephemeral)
    defer { one.invalidateAndCancel(); two.invalidateAndCancel() }
    do {
      _ = try await one.data(from: audio)
      preconditionFailure("The first response was deliberately truncated")
    } catch {
      precondition(scope.networkBytesReceived == 8192)
    }
    async let a = one.data(from: audio)
    let end = Date().addingTimeInterval(3)
    while scope.networkBytesReceived != 16384 && Date() < end {
      try await Task.sleep(nanoseconds: 5_000_000)
    }
    precondition(scope.networkBytesReceived == 16384)
    async let b = two.data(from: audio)
    let (first, second) = try await (a, b)
    for (data, response) in [first, second] {
      precondition((response as? HTTPURLResponse)?.statusCode == 200)
      precondition(data == Data(repeating: 0x22, count: 16384))
    }
    precondition(proxy.lastVodLossTime == nil)
    let (fresh, _) = try await one.data(from: audio)
    precondition(fresh == Data(repeating: 0x33, count: 16384))
    print(scope.networkBytesReceived ?? -1)
  }
}

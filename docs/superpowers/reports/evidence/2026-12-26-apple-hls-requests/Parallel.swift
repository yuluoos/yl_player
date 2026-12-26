// Two independent loopback readers reopen one VOD segment.
import Foundation
import yl_player_media_core

@main
struct Parallel {
  static func main() async throws {
    let args = CommandLine.arguments
    let origin = URL(string: args[1])!
    let proxy = try YlHlsMediaProxy(originURL: origin, headers: [:],
      configuration: .init(map: [:]), resumeVod: true)
    defer { proxy.cancelAll() }
    let url = try proxy.proxyURL(for: origin, alternateAudio: args[2] == "audio")
    let one = URLSession(configuration: .ephemeral)
    let two = URLSession(configuration: .ephemeral)
    defer { one.invalidateAndCancel(); two.invalidateAndCancel() }
    async let a = one.data(from: url)
    try await Task.sleep(nanoseconds: UInt64(args[3])! * 1_000_000)
    async let b = two.data(from: url)
    let (first, second) = try await (a, b)
    precondition([first, second].allSatisfy { ($0.1 as? HTTPURLResponse)?.statusCode == 200 })
    precondition(first.0 == second.0 && first.0.count == Int(args[4])!)
  }
}

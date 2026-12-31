#if os(iOS)
import Foundation
import yl_player_media_core

/// Unconsumed fMP4 media owned by one automatic playback operation.
/// All mutations run under the media proxy's admission lock. This queue
/// has no HTTP response headers, disk store or cross-session lookup.
final class YlHlsPlaybackBuffer {
  typealias Track = YlFragmentResume.ImmutableTrack

  struct Segment: Equatable {
    let playlist: URL
    let interval: Range<TimeInterval>
  }

  struct Ticket {
    let track: Track
    let key: String
    let segment: Segment
    let generation: UInt64
  }

  struct Unit {
    let ticket: Ticket
    let data: Data
    let type: String
    let reservation: YlManagedBufferLedger.Token
  }

  // Only index fixed, unencrypted, whole-segment VOD. A reused URL is
  // ambiguous even when both occurrences happen to have the same length.
  static func index(_ data: Data, playlist: URL) -> [String: Segment] {
    guard data.count <= 512 * 1024, let text = String(data: data, encoding: .utf8),
          let origin = YlRequestOrigin(url: playlist) else { return [:] }
    var result: [String: Segment] = [:]
    var start = 0.0
    var duration: Double?
    var vod = false, ended = false
    let lines = text.split(whereSeparator: { $0.isNewline })
    guard lines.first == "#EXTM3U" else { return [:] }
    for raw in lines.dropFirst() {
      let line = raw.trimmingCharacters(in: .whitespaces)
      if line.isEmpty { continue }
      if line.hasPrefix("#EXT-X-PLAYLIST-TYPE:") {
        guard !ended, !vod, line == "#EXT-X-PLAYLIST-TYPE:VOD" else { return [:] }
        vod = true
      } else if line == "#EXT-X-ENDLIST" {
        guard !ended, duration == nil else { return [:] }
        ended = true
      } else if line.hasPrefix("#EXTINF:") {
        guard !ended, duration == nil,
              let comma = line.firstIndex(of: ","),
              let value = Double(line[..<comma].dropFirst(8)),
              value.isFinite, value > 0, start + value > start else { return [:] }
        duration = value
      } else if line.hasPrefix("#") {
        if ["#EXT-X-KEY:", "#EXT-X-BYTERANGE:", "#EXT-X-PART:", "#EXT-X-SKIP:",
            "#EXT-X-GAP", "#EXT-X-I-FRAMES-ONLY", "#EXT-X-DEFINE:"].contains(where: line.hasPrefix) {
          return [:]
        }
      } else {
        guard !ended, let length = duration, result.count < 4096,
              let url = URL(string: line, relativeTo: playlist)?.absoluteURL,
              url.pathExtension.lowercased() == "m4s", url.user == nil, url.password == nil,
              url.fragment == nil, YlRequestOrigin(url: url) == origin,
              result[url.absoluteString] == nil, (start + length).isFinite else { return [:] }
        result[url.absoluteString] = Segment(playlist: playlist, interval: start..<(start + length))
        start += length
        duration = nil
      }
    }
    return vod && ended && duration == nil ? result : [:]
  }

  static func eligible(_ response: HTTPURLResponse) -> Bool {
    guard response.statusCode == 200,
          response.value(forHTTPHeaderField: "Cache-Control")?.lowercased() == "no-store" else { return false }
    return ["Set-Cookie", "Vary", "Pragma", "Age", "Expires", "Transfer-Encoding"].allSatisfy {
      response.value(forHTTPHeaderField: $0) == nil
    }
  }

  private var playlists: [Track: [String: Segment]] = [:]
  private var units: [Unit] = []
  private var generation: UInt64 = 0
  private var position: Double?
  private var frozen = false
  private var resumeUntil: TimeInterval = 0

  func install(_ segments: [String: Segment], track: Track) {
    playlists[track] = segments
    units.removeAll { $0.ticket.track == track && segments[$0.ticket.key] != $0.ticket.segment }
  }

  func advance(to position: Double) {
    guard !frozen, position.isFinite, position >= 0 else { return }
    if let previous = self.position, position < previous - 0.25 { discard() }
    self.position = position
    units.removeAll { $0.ticket.segment.interval.upperBound <= position }
  }

  func discard() {
    generation &+= 1
    position = nil
    frozen = false
    resumeUntil = 0
    units.removeAll()
  }

  func ticket(for key: String, track: Track) -> Ticket? {
    guard !frozen, let position, let segment = playlists[track]?[key],
          segment.interval.upperBound > position, segment.interval.lowerBound < position + 30 else { return nil }
    return Ticket(track: track, key: key, segment: segment, generation: generation)
  }

  func append(_ unit: Unit) {
    let ticket = unit.ticket
    guard !frozen, ticket.generation == generation, let position,
          ticket.segment.interval.upperBound > position,
          playlists[ticket.track]?[ticket.key] == ticket.segment else { return }
    units.removeAll { $0.ticket.track == ticket.track && $0.ticket.key == ticket.key }
    // Share the original prefix reservation. At most 16 × 128 KiB of
    // high video and 24 × 16 KiB of alternate audio, including short tails.
    let limit = ticket.track == .video ? 16 : 24
    if units.lazy.filter({ $0.ticket.track == ticket.track }).count >= limit,
       let oldest = units.firstIndex(where: { $0.ticket.track == ticket.track }) {
      units.remove(at: oldest)
    }
    units.append(unit)
  }

  func expire(_ reservation: YlManagedBufferLedger.Token) {
    units.removeAll { $0.reservation === reservation }
  }

  func freeze(position: Double, ahead: Double) {
    guard position.isFinite, position >= 0, ahead.isFinite, ahead > 0 else { discard(); return }
    guard !frozen else { return }
    advance(to: position)
    frozen = true
    // AVFoundation can report the common audio/video end a few
    // milliseconds before the final video sample.
    units.removeAll { $0.ticket.generation != generation ||
      $0.ticket.segment.interval.upperBound > position + ahead + 0.05 }
  }

  func thaw() { frozen = false }

  // Preserve eligibility for one replacement only. Never treat the
  // previous item's local media as evidence of current network speed.
  func retire(until deadline: TimeInterval, now: TimeInterval) {
    playlists.removeAll()
    guard frozen, position != nil, now < deadline else { discard(); return }
    generation &+= 1
    frozen = false
    resumeUntil = deadline
  }

  func take(_ key: String, track: Track, interruptedHigh: String?, now: TimeInterval) -> Unit? {
    guard !frozen, let position, let segment = playlists[track]?[key],
          segment.interval.upperBound > position,
          let i = units.firstIndex(where: { $0.ticket.track == track && $0.ticket.key == key &&
            $0.ticket.segment == segment }) else { return nil }
    let unit = units[i]
    if unit.ticket.generation == generation {
      // Only a rollback behind a later interrupted high read may
      // consume media on the original timeline. Never serve a seek.
      guard track == .video, let interruptedHigh,
            let later = playlists[track]?[interruptedHigh],
            segment.interval.upperBound <= later.interval.lowerBound else { return nil }
    } else if now >= resumeUntil {
      units.removeAll { $0.ticket.generation != generation }
      return nil
    }
    return units.remove(at: i)
  }
}
#endif

import Foundation

/// A resume is valid only for the same byte representation and exact suffix.
struct YlFragmentResume {
  private enum Validator {
    case entityTag(String)
    case lastModified(String)
    // Explicit promise by the application for one origin. There is no
    // HTTP validator to attach to this request.
    case immutable
  }

  private let validator: Validator
  let length: Int64

  var ifRange: String? {
    switch validator {
    case .entityTag(let tag), .lastModified(let tag): return tag
    case .immutable: return nil
    }
  }

  // The DASH byte source supplies its own verified strong ETag.
  init(tag: String, length: Int64) {
    validator = .entityTag(tag)
    self.length = length
  }

  static func strongTag(_ response: HTTPURLResponse) -> String? {
    guard response.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased() == "bytes",
          let tag = response.value(forHTTPHeaderField: "ETag"), (2...1024).contains(tag.utf8.count),
          tag.first == "\"", tag.last == "\"",
          tag.utf8.dropFirst().dropLast().allSatisfy({ $0 == 33 || (35...126).contains($0) })
    else { return nil }
    return tag
  }

  // RFC 9110 §§8.8.2.2, 13.1.5. Never substitute a date for a weak or
  // malformed entity tag. Require a conservative clock-skew margin and
  // round-trip IMF-fixdate so ambiguous or normalized dates fail closed.
  private static func strongDate(_ response: HTTPURLResponse) -> String? {
    guard response.value(forHTTPHeaderField: "ETag") == nil,
          let modified = response.value(forHTTPHeaderField: "Last-Modified"), modified.utf8.count == 29,
          let date = response.value(forHTTPHeaderField: "Date"), date.utf8.count == 29 else { return nil }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
    guard let last = formatter.date(from: modified), formatter.string(from: last) == modified,
          let sent = formatter.date(from: date), formatter.string(from: sent) == date,
          sent.timeIntervalSince(last) >= 60 else { return nil }
    return modified
  }

  func accepts(_ response: HTTPURLResponse, offset: Int64) -> Bool {
    guard offset > 0, offset < length, response.statusCode == 206,
          response.value(forHTTPHeaderField: "Content-Range") == "bytes \(offset)-\(length - 1)/\(length)",
          (response.value(forHTTPHeaderField: "Content-Encoding") ?? "identity").lowercased() == "identity"
    else { return false }
    if let count = response.value(forHTTPHeaderField: "Content-Length"), Int64(count) != length - offset {
      return false
    }
    switch validator {
    case .entityTag(let tag): return response.value(forHTTPHeaderField: "ETag") == tag
    case .lastModified(let date): return Self.strongDate(response) == date
    case .immutable:
      return response.value(forHTTPHeaderField: "ETag") == nil &&
        response.value(forHTTPHeaderField: "Last-Modified") == nil &&
        response.value(forHTTPHeaderField: "Content-Length") == String(length - offset)
    }
  }

  enum ImmutableTrack { case video, audio }

  init?(initial response: HTTPURLResponse, immutableTrack: ImmutableTrack? = nil) {
    guard response.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased() == "bytes",
          let size = response.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init), size > 0,
          (response.value(forHTTPHeaderField: "Content-Encoding") ?? "identity").lowercased() == "identity",
          response.statusCode == 200 || (response.statusCode == 206 &&
            response.value(forHTTPHeaderField: "Content-Range") == "bytes 0-\(size - 1)/\(size)")
    else { return nil }
    if let tag = Self.strongTag(response) {
      validator = .entityTag(tag)
    } else if let date = Self.strongDate(response) {
      validator = .lastModified(date)
    } else if immutableTrack != nil, response.statusCode == 200,
              response.value(forHTTPHeaderField: "ETag") == nil,
              response.value(forHTTPHeaderField: "Last-Modified") == nil,
              response.value(forHTTPHeaderField: "Content-Range") == nil,
              response.url?.pathExtension.lowercased() == "m4s",
              response.mimeType == "video/mp4" || (immutableTrack == .audio && response.mimeType == "audio/mp4") {
      validator = .immutable
    } else {
      return nil
    }
    length = size
  }
}

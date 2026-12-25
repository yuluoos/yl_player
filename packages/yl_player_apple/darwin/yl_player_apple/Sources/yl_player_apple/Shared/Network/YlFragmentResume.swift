import Foundation

/// A resume is valid only for the same byte representation and exact suffix.
struct YlFragmentResume {
  let tag: String
  let length: Int64

  static func strongTag(_ response: HTTPURLResponse) -> String? {
    guard response.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased() == "bytes",
          let tag = response.value(forHTTPHeaderField: "ETag"), (2...1024).contains(tag.utf8.count),
          tag.first == "\"", tag.last == "\"",
          tag.utf8.dropFirst().dropLast().allSatisfy({ $0 == 33 || (35...126).contains($0) })
    else { return nil }
    return tag
  }

  func accepts(_ response: HTTPURLResponse, offset: Int64) -> Bool {
    guard offset > 0, offset < length, response.statusCode == 206,
          response.value(forHTTPHeaderField: "ETag") == tag,
          response.value(forHTTPHeaderField: "Content-Range") == "bytes \(offset)-\(length - 1)/\(length)",
          (response.value(forHTTPHeaderField: "Content-Encoding") ?? "identity").lowercased() == "identity"
    else { return false }
    if let count = response.value(forHTTPHeaderField: "Content-Length") {
      return Int64(count) == length - offset
    }
    return true
  }
}

extension YlFragmentResume {
  init?(initial response: HTTPURLResponse) {
    guard let tag = Self.strongTag(response),
          let size = response.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init), size > 0,
          (response.value(forHTTPHeaderField: "Content-Encoding") ?? "identity").lowercased() == "identity",
          response.statusCode == 200 || (response.statusCode == 206 &&
            response.value(forHTTPHeaderField: "Content-Range") == "bytes 0-\(size - 1)/\(size)")
    else { return nil }
    self.init(tag: tag, length: size)
  }
}

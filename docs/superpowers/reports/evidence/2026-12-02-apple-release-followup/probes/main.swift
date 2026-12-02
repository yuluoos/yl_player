import Foundation

let queue = DispatchQueue(label: "dev.ylplayer.test.negative-host")
let finished = DispatchSemaphore(value: 0)
let name = CommandLine.arguments[1]
var received = [String: Int]()
var pending = [YlNegativeHostLookup]()

queue.async {
  for (key, host) in [("negative", name), ("positive", "localhost."), ("cancelled", name)] {
    let lookup = YlNegativeHostLookup { received[key, default: 0] += 1 }
    pending.append(lookup)
    lookup.start(name: host, queue: queue)
    if key == "cancelled" { lookup.cancel() }
  }
  queue.asyncAfter(deadline: .now() + 5) {
    pending.forEach { $0.cancel() }
    finished.signal()
  }
}
guard finished.wait(timeout: .now() + 9) == .success else { exit(2) }
let result = queue.sync { ["negative": received["negative", default: 0], "positive": received["positive", default: 0], "cancelled": received["cancelled", default: 0]] }
let data = try JSONSerialization.data(withJSONObject: result, options: .sortedKeys)
print(String(decoding: data, as: UTF8.self))
exit(result == ["negative": 1, "positive": 0, "cancelled": 0] ? 0 : 1)

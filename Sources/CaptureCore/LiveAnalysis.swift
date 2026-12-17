import Foundation

public struct SocketTraffic {
  public private(set) var count = 0, bytes = 0, peak = 0, peakBytes = 0
  private var samples: [Int: (count: Int, bytes: Int)] = [:]
  private var last: Int?
  public init() {}
  public mutating func add(bytes: Int, second: Int) {
    if last != second {
      samples = samples.filter { $0.key > second - 60 && $0.key <= second }
      last = second
    }
    count += 1
    self.bytes += bytes
    samples[second, default: (0, 0)].count += 1
    samples[second, default: (0, 0)].bytes += bytes
    peak = max(peak, samples[second]!.count)
    peakBytes = max(peakBytes, samples[second]!.bytes)
  }
  public func series(ending second: Int) -> [(count: Int, bytes: Int)] {
    (second-59...second).map { samples[$0] ?? (0, 0) }
  }
}

public struct RequestGroups {
  public let rows: [CaptureFlow]
  public let counts: [String: Int]
  private struct Key: Hashable { let method: String, url: String }
  public init(_ flows: [CaptureFlow]) {
    var totals: [Key: Int] = [:], latest: [CaptureFlow] = [], keys: [String: Key] = [:]
    for flow in flows.reversed() {
      if flow.webSocket != nil || flow.annotation?.isPinned == true { latest.append(flow); continue }
      let key = Key(method: flow.method, url: flow.effectiveURL)
      if totals[key] == nil { latest.append(flow); keys[flow.id] = key }
      totals[key, default: 0] += 1
    }
    rows = latest.reversed()
    counts = keys.compactMapValues { (totals[$0] ?? 0) > 1 ? totals[$0] : nil }
  }
}

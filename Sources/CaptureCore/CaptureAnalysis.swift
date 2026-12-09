import Foundation

public struct BodySearchHit: Identifiable, Sendable {
  public let flowID: String
  public let response: Bool
  public let endpoint: String
  public let snippet: String
  public var id: String { flowID + (response ? "/response" : "/request") }
}

public struct EndpointStatistics: Identifiable, Sendable {
  public let id: String
  public private(set) var count = 0
  public private(set) var failures = 0
  public private(set) var bodyBytes: Int64 = 0
  public private(set) var maximumDuration: Double?
  public private(set) var slowestFlowID: String?
  private var totalDuration = 0.0
  private var timedCount = 0

  fileprivate init(id: String) { self.id = id }
  public var averageDuration: Double? { timedCount > 0 ? totalDuration / Double(timedCount) : nil }
  public var failureRate: Double { count > 0 ? Double(failures) / Double(count) : 0 }

  fileprivate mutating func record(_ flow: CaptureFlow) {
    count += 1
    if RequestVisualState(flow: flow) == .failed { failures += 1 }
    for body in [flow.requestBody, flow.responseBody].compactMap({ $0 }) {
      let bytes = Int64(max(0, body.wireByteCount ?? body.byteCount))
      bodyBytes += min(bytes, Int64.max - bodyBytes)
    }
    // A WebSocket's open lifetime cannot be compared with HTTP response latency.
    guard flow.webSocket == nil, let end = flow.endedAt else { return }
    let duration = end - flow.startedAt
    guard duration.isFinite, duration >= 0 else { return }
    timedCount += 1
    totalDuration += duration
    if maximumDuration == nil || duration > maximumDuration! {
      maximumDuration = duration
      slowestFlowID = flow.id
    }
  }
}

public enum AnalysisGrouping: String, CaseIterable, Sendable {
  case host = "域名", endpoint = "接口"
}

public enum CaptureAnalysis {
  /// At most one snippet per side. Never decode a binary payload as text.
  public static func search(_ query: String, flows: [CaptureFlow]) async -> [BodySearchHit] {
    guard !query.isEmpty else { return [] }
    var hits = [BodySearchHit]()
    for flow in flows {
      guard !Task.isCancelled else { break }
      for (response, body) in [(false, flow.requestBody), (true, flow.responseBody)] {
        guard let text = body?.text,
          let range = text.range(of: query, options: [.caseInsensitive, .literal]) else { continue }
        let start = text.index(range.lowerBound, offsetBy: -32, limitedBy: text.startIndex) ?? text.startIndex
        let stop = text.index(range.lowerBound, offsetBy: 112, limitedBy: text.endIndex) ?? text.endIndex
        let snippet = String(text[start..<stop]).replacingOccurrences(of: "\n", with: " ")
        hits.append(.init(flowID: flow.id, response: response, endpoint: flow.method + " " + flow.effectiveURL,
          snippet: (start == text.startIndex ? "" : "…") + snippet + (stop == text.endIndex ? "" : "…")))
      }
    }
    return hits
  }

  public static func statistics(_ flows: [CaptureFlow], grouping: AnalysisGrouping) async -> [EndpointStatistics] {
    var rows = [String: EndpointStatistics]()
    for flow in flows {
      guard !Task.isCancelled else { break }
      let parts = URLComponents(string: flow.effectiveURL)
      let host = (parts?.host ?? flow.host).lowercased()
      let path = parts?.percentEncodedPath ?? flow.path.components(separatedBy: "?")[0]
      let key: String
      switch grouping {
      case .host: key = host
      case .endpoint:
        let port = parts?.port.map { ":\($0)" } ?? ""
        let authority = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        key = "\(flow.method) \(parts?.scheme ?? flow.scheme)://\(authority)\(port)\(path.isEmpty ? "/" : path)"
      }
      rows[key, default: EndpointStatistics(id: key)].record(flow)
    }
    return Array(rows.values)
  }
}

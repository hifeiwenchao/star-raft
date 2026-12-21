import Foundation

public enum CaptureQuery {
  public static func matchesTopic(_ topic: String, filter: String) -> Bool {
    let levels = topic.split(separator: "/", omittingEmptySubsequences: false)
    let parts = filter.split(separator: "/", omittingEmptySubsequences: false)
    if topic.hasPrefix("$"), parts.first == "+" || parts.first == "#" { return false }
    for (i, part) in parts.enumerated() {
      if part == "#" { return i == parts.count - 1 }
      guard i < levels.count, part == "+" || part.utf8.elementsEqual(levels[i].utf8) else { return false }
    }
    return levels.count == parts.count
  }

  private static func comparison(_ value: String) -> (Double?) -> Bool {
    let op = value.prefix { "<=>".contains($0) }
    let unit = value.dropFirst(op.count).drop { $0.isNumber || $0 == "." }
    guard let multiplier = ["": 1.0, "ms": 1, "s": 1000, "kb": 1024, "mb": 1048576, "b": 1][String(unit)],
      let n = Double(value.dropFirst(op.count).dropLast(unit.count)) else { return { _ in false } }
    let target = n * multiplier
    let compare: (Double, Double) -> Bool
    switch op {
    case ">=": compare = (>=)
    case "<=": compare = (<=)
    case ">": compare = (>)
    case "<": compare = (<)
    case "", "=": compare = (==)
    default: return { _ in false }
    }
    return { actual in actual.map { compare($0, target) } ?? false }
  }

  static func predicate(_ query: String) -> (CaptureFlow) -> Bool {
    let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
    let keys = ["method", "host", "status", "duration", "size", "type", "protocol", "topic", "body", "is", "url", "regex", "json"]
    func key(_ term: String) -> String { String(term.drop(while: { $0 == "-" }).prefix { $0 != ":" }).lowercased() }
    let structured = terms.contains { $0.contains(":") && keys.contains(key($0)) }
    // Terms are ANDed, so metadata can reject a row before any payload is read.
    let checks: [(cost: Int, test: (CaptureFlow) -> Bool)] = (structured ? terms : [query]).map { term in
      let negative = structured && term.hasPrefix("-")
      let token = negative ? String(term.dropFirst()) : term
      let name = structured && token.contains(":") ? key(token) : ""
      let raw = name.isEmpty ? token : String(token.dropFirst(name.count + 1))
      let cost: Int
      switch name {
      case "status", "duration", "size", "method", "type", "is": cost = 0
      case "body", "json", "topic", "regex": cost = 2
      default: cost = 1
      }
      let check = matcher(name: name, raw: raw, token: token)
      return (cost, { check($0) != negative })
    }
    let ordered = checks.sorted { $0.cost < $1.cost }.map(\.test)
    return { flow in ordered.allSatisfy { $0(flow) } }
  }

  private static func matcher(name: String, raw: String, token: String) -> (CaptureFlow) -> Bool {
    let value = raw.lowercased()
    switch name {
    case "regex":
      guard let regex = try? NSRegularExpression(pattern: raw, options: .caseInsensitive) else { return { _ in false } }
      return { regex.firstMatch(in: $0.url, range: NSRange($0.url.startIndex..., in: $0.url)) != nil }
    case "method": return { $0.method.lowercased() == value }
    case "host":
      return { $0.host.lowercased().contains(value) || URLComponents(string: $0.effectiveURL)?.host?.lowercased().contains(value) == true }
    case "url": return { $0.effectiveURL.lowercased().contains(value) }
    case "status":
      let test = comparison(value)
      return { test($0.statusCode.map(Double.init)) }
    case "duration":
      let test = comparison(value)
      return { flow in test(flow.endedAt.map { ($0 - flow.startedAt) * 1000 }) }
    case "size":
      let test = comparison(value)
      return { test($0.responseBody.map { Double($0.byteCount) }) }
    case "type": return { $0.responseBody?.mimeType.lowercased().contains(value) == true }
    case "body":
      return { $0.requestBody?.text?.localizedCaseInsensitiveContains(raw) == true
        || $0.responseBody?.text?.localizedCaseInsensitiveContains(raw) == true }
    case "json":
      let keys = raw.split(separator: ".").map(String.init)
      return { lookup($0.requestBody?.text, keys: keys) != nil || lookup($0.responseBody?.text, keys: keys) != nil }
    case "topic":
      return { flow in
        flow.socketMessages?.contains { message in
          message.mqtt?.contains { packet in packet.topic.map { matchesTopic($0, filter: raw) } == true } == true
        } == true
      }
    case "protocol":
      if value == "mqtt" {
        return { $0.webSocket?.subprotocol?.lowercased().hasPrefix("mqtt") == true
          || $0.socketMessages?.contains { $0.mqtt?.isEmpty == false } == true }
      }
      return { $0.webSocket == nil ? value == "http" : ["ws", "websocket"].contains(value) }
    case "is":
      switch value {
      case "error": return { RequestVisualState(flow: $0) == .failed }
      case "static":
        return { flow in ["image/", "font/", "text/css", "application/javascript"].contains { flow.responseBody?.mimeType.hasPrefix($0) == true } }
      case "favorite": return { $0.annotation?.isFavorite == true }
      case "mock", "rewrite", "breakpoint": return { $0.ruleHits?.contains(value) == true }
      case "mapped": return { $0.mappedURL != nil }
      default: return { _ in false }
      }
    default:
      return { f in token.isEmpty || [f.url, f.effectiveURL, f.method, f.host, f.statusCode.map(String.init) ?? ""].contains { $0.localizedCaseInsensitiveContains(token) } }
    }
  }

  // Existence queries stop at the matched node, including an explicit JSON null.
  private static func lookup(_ text: String?, keys: [String]) -> Any? {
    guard let text, var node = try? JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed) else { return nil }
    for key in keys {
      if let nested = node as? String, let object = try? JSONSerialization.jsonObject(with: Data(nested.utf8)) { node = object }
      if let child = (node as? [String: Any])?[key] { node = child }
      else if let array = node as? [Any], let index = Int(key), array.indices.contains(index) { node = array[index] }
      else { return nil }
    }
    return node
  }

  public static func field(_ text: String, path: String) -> String? {
    guard let node = lookup(text, keys: path.split(separator: ".").map(String.init)),
      let data = try? JSONSerialization.data(withJSONObject: node, options: [.fragmentsAllowed, .sortedKeys]) else { return nil }
    return String(decoding: data, as: UTF8.self)
  }
}

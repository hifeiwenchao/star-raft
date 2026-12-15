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

  static func number(_ actual: Double?, _ value: String) -> Bool {
    guard let actual else { return false }
    let op = value.prefix { "<=>".contains($0) }
    let unit = value.dropFirst(op.count).drop { $0.isNumber || $0 == "." }
    guard let multiplier = ["": 1.0, "ms": 1, "s": 1000, "kb": 1024, "mb": 1048576, "b": 1][String(unit)],
      let n = Double(value.dropFirst(op.count).dropLast(unit.count)) else { return false }
    let target = n * multiplier
    switch op {
    case ">=": return actual >= target
    case "<=": return actual <= target
    case ">": return actual > target
    case "<": return actual < target
    case "", "=": return actual == target
    default: return false
    }
  }

  static func predicate(_ query: String) -> (CaptureFlow) -> Bool {
    let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
    let keys = ["method", "host", "status", "duration", "size", "type", "protocol", "topic", "body", "is", "url", "regex", "json"]
    func key(_ term: String) -> String { String(term.drop(while: { $0 == "-" }).prefix { $0 != ":" }).lowercased() }
    let structured = terms.contains { $0.contains(":") && keys.contains(key($0)) }
    let checks: [(CaptureFlow) -> Bool] = (structured ? terms : [query]).map { term in
      let negative = structured && term.hasPrefix("-")
      let token = negative ? String(term.dropFirst()) : term
      let name = structured && token.contains(":") ? key(token) : ""
      let raw = name.isEmpty ? token : String(token.dropFirst(name.count + 1))
      let value = raw.lowercased()
      let regex = name == "regex" ? try? NSRegularExpression(pattern: raw, options: .caseInsensitive) : nil
      func match(_ f: CaptureFlow) -> Bool {
        switch name {
        case "regex": return regex?.firstMatch(in: f.url, range: NSRange(f.url.startIndex..., in: f.url)) != nil
        case "method": return f.method.lowercased() == value
        case "host": return f.host.lowercased().contains(value) || URLComponents(string: f.effectiveURL)?.host?.lowercased().contains(value) == true
        case "url": return f.effectiveURL.lowercased().contains(value)
        case "status": return number(f.statusCode.map(Double.init), value)
        case "duration": return number(f.endedAt.map { ($0 - f.startedAt) * 1000 }, value)
        case "size": return number(f.responseBody.map { Double($0.byteCount) }, value)
        case "type": return f.responseBody?.mimeType.lowercased().contains(value) == true
        case "body", "json": return [f.requestBody, f.responseBody].contains { body in
          guard let text = body?.text else { return false }
          if name == "body" { return text.localizedCaseInsensitiveContains(raw) }
          return field(text, path: raw) != nil
        }
        case "topic": return f.socketMessages?.contains { $0.mqtt?.contains { matchesTopic($0.topic ?? "", filter: raw) && $0.topic != nil } == true } == true
        case "protocol":
          if value == "mqtt" { return f.webSocket?.subprotocol?.lowercased().hasPrefix("mqtt") == true || f.socketMessages?.contains { $0.mqtt?.isEmpty == false } == true }
          return f.webSocket == nil ? value == "http" : ["ws", "websocket"].contains(value)
        case "is":
          switch value {
          case "error": return f.error != nil || (f.statusCode ?? 0) >= 400
          case "static": return ["image/", "font/", "text/css", "application/javascript"].contains { f.responseBody?.mimeType.hasPrefix($0) == true }
          case "favorite": return f.annotation?.isFavorite == true
          case "mock", "rewrite", "breakpoint": return f.ruleHits?.contains(value) == true
          case "mapped": return f.mappedURL != nil
          default: return false
          }
        default: return token.isEmpty || [f.url, f.effectiveURL, f.method, f.host, f.statusCode.map(String.init) ?? ""].contains { $0.localizedCaseInsensitiveContains(token) }
        }
      }
      return { match($0) != negative }
    }
    return { flow in checks.allSatisfy { $0(flow) } }
  }

  public static func field(_ text: String, path: String) -> String? {
    guard var node = try? JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed) else { return nil }
    for key in path.split(separator: ".").map(String.init) {
      if let nested = node as? String, let object = try? JSONSerialization.jsonObject(with: Data(nested.utf8)) { node = object }
      if let child = (node as? [String: Any])?[key] { node = child }
      else if let array = node as? [Any], let index = Int(key), array.indices.contains(index) { node = array[index] }
      else { return nil }
    }
    guard let data = try? JSONSerialization.data(withJSONObject: node, options: [.fragmentsAllowed, .sortedKeys]) else { return nil }
    return String(decoding: data, as: UTF8.self)
  }
}

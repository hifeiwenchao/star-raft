import Foundation

public struct CaptureDifference: Sendable {
  public let field: String
  public let before: String?
  public let after: String?
}

public struct CaptureComparison: Sendable {
  public fileprivate(set) var differences = [CaptureDifference]()
  public fileprivate(set) var limited = false
  public fileprivate(set) var incompleteBody = false

  static func comparePayloads(_ left: CapturedBody, _ right: CapturedBody, ignoring keys: Set<String>) -> Self {
    var writer = ComparisonWriter(ignoredKeys: keys)
    writer.body("负载", left, right)
    return writer.result
  }

  public static func compare(_ left: CaptureFlow, _ right: CaptureFlow,
    ignoring keys: Set<String> = []) async -> Self {
    var writer = ComparisonWriter(ignoredKeys: keys)
    writer.add("方法", left.method, right.method)
    writer.add("原始 URL", left.url, right.url)
    writer.add("映射地址", left.mappedURL, right.mappedURL)
    writer.add("状态码", left.statusCode.map(String.init), right.statusCode.map(String.init))
    writer.add("错误", left.error, right.error)
    writer.query(left.url, right.url)
    writer.headers("请求头", left.requestHeaders, right.requestHeaders)
    writer.headers("响应头", left.responseHeaders, right.responseHeaders)
    writer.body("请求正文", left.requestBody, right.requestBody)
    writer.body("响应正文", left.responseBody, right.responseBody)
    return writer.result
  }
}

private struct ComparisonWriter {
  let ignoredKeys: Set<String>
  var result = CaptureComparison()
  var visitedJSON = 0
  let maxRows = 1000

  mutating func add(_ field: String, _ before: String?, _ after: String?) {
    guard before != after else { return }
    guard result.differences.count < maxRows else { result.limited = true; return }
    result.differences.append(.init(field: preview(field), before: before.map(preview), after: after.map(preview)))
  }

  private func preview(_ value: String) -> String {
    let part = TextPreview.make(value, maxBytes: 640, lineBytes: 480, maxLines: 5)
    return part.truncated ? part.text + "…" : part.text
  }

  mutating func headers(_ label: String, _ left: [Header], _ right: [Header]) {
    func grouped(_ headers: [Header]) -> [String: [String]] {
      Dictionary(grouping: headers, by: { $0.name.lowercased() }).mapValues { $0.map(\.value) }
    }
    fields(label, grouped(left), grouped(right))
  }

  mutating func query(_ left: String, _ right: String) {
    func grouped(_ url: String) -> [String: [String]] {
      let items = URLComponents(string: url)?.queryItems ?? []
      return Dictionary(grouping: items, by: \.name).mapValues { $0.map { item in
        item.value.map { "=" + $0 } ?? "（无值）"
      } }
    }
    fields("查询参数", grouped(left), grouped(right))
  }

  mutating func fields(_ label: String, _ left: [String: [String]], _ right: [String: [String]]) {
    for key in Set(left.keys).union(right.keys).sorted() where !Task.isCancelled {
      let a = left[key] ?? [], b = right[key] ?? []
      for index in 0..<max(a.count, b.count) {
        let suffix = max(a.count, b.count) > 1 ? "[\(index)]" : ""
        add("\(label) / \(key)\(suffix)", index < a.count ? a[index] : nil, index < b.count ? b[index] : nil)
        if result.limited { return }
      }
    }
  }

  mutating func body(_ label: String, _ left: CapturedBody?, _ right: CapturedBody?) {
    if left?.truncated == true || right?.truncated == true { result.incompleteBody = true }
    guard !Task.isCancelled else { return }
    if let a = left?.text, let b = right?.text {
      guard a != b else { return }
      if a.utf8.count <= 1_048_576, b.utf8.count <= 1_048_576,
        let jsonA = try? JSONSerialization.jsonObject(with: Data(a.utf8), options: [.fragmentsAllowed]),
        let jsonB = try? JSONSerialization.jsonObject(with: Data(b.utf8), options: [.fragmentsAllowed]) {
        json(label, jsonA, jsonB, depth: 0)
      } else if !compareLines(label, a, b) {
        // Put the first differing bytes inside the visible preview, even for long single lines.
        var offset = 0
        for (x, y) in zip(a.utf8, b.utf8) {
          guard x == y else { break }
          offset += 1
        }
        func snippet(_ text: String) -> String {
          String(decoding: text.utf8.dropFirst(max(0, offset - 24)).prefix(160), as: UTF8.self)
        }
        add("\(label) · 首个差异在字节 \(offset + 1)", snippet(a), snippet(b))
      }
    } else {
      let a = left.flatMap(FlowActions.bodyData), b = right.flatMap(FlowActions.bodyData)
      guard a != b else { return }
      var offset = 0
      if let a, let b {
        for (x, y) in zip(a, b) {
          guard x == y else { break }
          offset += 1
        }
      }
      func sample(_ body: CapturedBody?, _ data: Data?) -> String? {
        guard let data else { return nil }
        if let text = body?.text { return preview(text) }
        let bytes = data.dropFirst(max(0, offset - 8)).prefix(32).map { String(format: "%02x", $0) }
        return "\(data.count) B  " + bytes.joined(separator: " ")
      }
      add(label, sample(left, a), sample(right, b))
    }
  }

  /// Bound the edit-distance work on arbitrary input. For larger texts the caller
  /// still finds the first differing byte across the full retained bodies.
  mutating func compareLines(_ label: String, _ left: String, _ right: String) -> Bool {
    guard left.utf8.count <= 65_536, right.utf8.count <= 65_536,
      left.contains("\n") || right.contains("\n") else { return false }
    let a = left.split(separator: "\n", omittingEmptySubsequences: false)
    let b = right.split(separator: "\n", omittingEmptySubsequences: false)
    guard max(a.count, b.count) <= 512 else { return false }
    let edits = b.difference(from: a)
    for change in edits.removals.reversed() {
      if case let .remove(index, line, _) = change {
        add("\(label) · 基准第 \(index + 1) 行", String(line), nil)
      }
    }
    for change in edits.insertions {
      if case let .insert(index, line, _) = change {
        add("\(label) · 对照第 \(index + 1) 行", nil, String(line))
      }
    }
    return true
  }

  private func indexed(_ array: [Any]) -> [String: Any]? {
    var entries: [String: Any] = [:]
    for element in array {
      guard let id = (element as? [String: Any])?["id"], id is String || id is NSNumber,
        let data = try? JSONSerialization.data(withJSONObject: id, options: .fragmentsAllowed) else { return nil }
      let key = String(decoding: data, as: UTF8.self)
      guard entries[key] == nil else { return nil }
      entries[key] = element
    }
    return entries
  }

  mutating func json(_ path: String, _ a: Any?, _ b: Any?, depth: Int) {
    guard !Task.isCancelled, !result.limited else { return }
    visitedJSON += 1
    guard visitedJSON <= 50_000, depth <= 64 else { result.limited = true; return }
    if let lhs = a as? [String: Any], let rhs = b as? [String: Any] {
      for key in Set(lhs.keys).union(rhs.keys).subtracting(ignoredKeys).sorted() {
        let escaped = key.replacingOccurrences(of: "~", with: "~0").replacingOccurrences(of: "/", with: "~1")
        json(path + "/" + escaped, lhs[key], rhs[key], depth: depth + 1)
        if result.limited || Task.isCancelled { break }
      }
    } else if let lhs = a as? [Any], let rhs = b as? [Any] {
      if !ignoredKeys.contains("id"), let left = indexed(lhs), let right = indexed(rhs) {
        for key in Set(left.keys).union(right.keys).sorted() {
          json(path + "[id=" + key + "]", left[key], right[key], depth: depth + 1)
          if result.limited || Task.isCancelled { break }
        }
        return
      }
      for i in 0..<max(lhs.count, rhs.count) {
        json(path + "/\(i)", i < lhs.count ? lhs[i] : nil, i < rhs.count ? rhs[i] : nil, depth: depth + 1)
        if result.limited || Task.isCancelled { break }
      }
    } else {
      func render(_ value: Any?) -> String? {
        guard let value else { return nil }
        if let map = value as? [String: Any] { return "{…} · \(map.count) 个字段" }
        if let array = value as? [Any] { return "[…] · \(array.count) 项" }
        guard let bytes = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]) else { return nil }
        return String(decoding: bytes, as: UTF8.self)
      }
      add(path, render(a), render(b))
    }
  }
}

import CoreFoundation
import Foundation

public struct JSONValueNode: Identifiable, Sendable, Equatable {
  public let id: String
  public let name: String
  public let type: String
  public let value: String
  public let children: [JSONValueNode]?
}

public struct JSONInspection: Sendable {
  public let nodes: [JSONValueNode]
  public let formatted: String
  public let limited: Bool

  /// Resolve only on demand so tree nodes never duplicate full container payloads.
  public static func copyValue(pointer: String, from text: String) -> String? {
    guard !Task.isCancelled, var value = try? JSONSerialization.jsonObject(
      with: Data(text.utf8), options: [.fragmentsAllowed]) else { return nil }
    if !pointer.isEmpty {
      guard pointer.hasPrefix("/") else { return nil }
      for raw in pointer.dropFirst().split(separator: "/", omittingEmptySubsequences: false) {
        guard !Task.isCancelled else { return nil }
        let key = raw.replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~")
        if let object = value as? [String: Any], let child = object[key] { value = child }
        else if let array = value as? [Any], let index = Int(key), index >= 0, index < array.count { value = array[index] }
        else { return nil }
      }
    }
    if let string = value as? String { return string }
    guard !Task.isCancelled, let data = try? JSONSerialization.data(
      withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys]) else { return nil }
    return String(data: data, encoding: .utf8)
  }

  public static func path(pointer: String, from text: String) -> String? {
    guard var node = try? JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed) else { return nil }
    var result = "$"
    guard !pointer.isEmpty else { return result }
    guard pointer.first == "/" else { return nil }
    for token in pointer.dropFirst().split(separator: "/", omittingEmptySubsequences: false) {
      let key = token.replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~")
      if let child = (node as? [String: Any])?[key], let quoted = try? JSONEncoder().encode(key) {
        result += "[" + String(decoding: quoted, as: UTF8.self) + "]"
        node = child
      } else if let array = node as? [Any], let i = Int(key), array.indices.contains(i) {
        result += "[\(i)]"
        node = array[i]
      } else { return nil }
    }
    return result
  }

  public static func parse(_ text: String) -> JSONInspection? {
    guard !Task.isCancelled,
      let object = try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed]),
      !Task.isCancelled else { return nil }
    // Probe before pretty-printing: indentation can otherwise amplify a small,
    // deeply nested document into hundreds of megabytes before tree limits apply.
    var probe = FormattingProbe()
    let safeToFormat = text.utf8.count <= 262_144 && probe.inspect(object, depth: 0)
    guard !Task.isCancelled else { return nil }
    var formatted = text
    var formattingLimited = !safeToFormat
    if safeToFormat,
      let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .fragmentsAllowed]),
      !Task.isCancelled {
      if data.count <= 2_097_152, let pretty = String(data: data, encoding: .utf8) {
        formatted = pretty
      } else { formattingLimited = true }
    }
    guard !Task.isCancelled else { return nil }
    var builder = Builder()
    let nodes: [JSONValueNode]
    if let dictionary = object as? [String: Any] {
      nodes = builder.objectChildren(dictionary, pointer: "", depth: 1)
    } else if let array = object as? [Any] {
      nodes = builder.arrayChildren(array, pointer: "", depth: 1)
    } else {
      nodes = builder.node(object, name: "$", pointer: "", depth: 1).map { [$0] } ?? []
    }
    guard !Task.isCancelled else { return nil }
    return JSONInspection(nodes: nodes, formatted: formatted, limited: builder.limited || formattingLimited)
  }

  private struct FormattingProbe {
    var count = 0

    mutating func inspect(_ object: Any, depth: Int) -> Bool {
      guard !Task.isCancelled, depth <= 16, count < 2000 else { return false }
      count += 1
      if let dictionary = object as? [String: Any] {
        for value in dictionary.values {
          if !inspect(value, depth: depth + 1) { return false }
        }
      } else if let array = object as? [Any] {
        for value in array {
          if !inspect(value, depth: depth + 1) { return false }
        }
      }
      return true
    }
  }

  private struct Builder {
    var count = 0
    var limited = false

    mutating func preview(_ string: String) -> String {
      // TextPreview may append a three-byte ellipsis to its bounded prefix.
      let preview = TextPreview.make(string, maxBytes: 509, lineBytes: 509, maxLines: 1)
      limited = limited || preview.truncated
      return preview.text
    }

    func pointer(_ parent: String, _ component: String) -> String {
      parent + "/" + component.replacingOccurrences(of: "~", with: "~0").replacingOccurrences(of: "/", with: "~1")
    }

    mutating func objectChildren(_ object: [String: Any], pointer parent: String, depth: Int) -> [JSONValueNode] {
      var nodes: [JSONValueNode] = []
      for key in object.keys.sorted() {
        guard !Task.isCancelled else { break }
        guard let child = node(object[key]!, name: key, pointer: pointer(parent, key), depth: depth) else { break }
        nodes.append(child)
      }
      return nodes
    }

    mutating func arrayChildren(_ array: [Any], pointer parent: String, depth: Int) -> [JSONValueNode] {
      var nodes: [JSONValueNode] = []
      for (index, value) in array.enumerated() {
        guard !Task.isCancelled else { break }
        let name = String(index)
        guard let child = node(value, name: name, pointer: pointer(parent, name), depth: depth) else { break }
        nodes.append(child)
      }
      return nodes
    }

    mutating func node(_ object: Any, name: String, pointer: String, depth: Int) -> JSONValueNode? {
      guard !Task.isCancelled, count < 2000 else { limited = true; return nil }
      count += 1
      let type: String
      let value: String
      var children: [JSONValueNode]?
      if let dictionary = object as? [String: Any] {
        type = "object"
        value = "\(dictionary.count) properties"
        if depth < 32 {
          children = objectChildren(dictionary, pointer: pointer, depth: depth + 1)
        } else {
          children = []
          limited = limited || !dictionary.isEmpty
        }
      } else if let array = object as? [Any] {
        type = "array"
        value = "\(array.count) items"
        if depth < 32 {
          children = arrayChildren(array, pointer: pointer, depth: depth + 1)
        } else {
          children = []
          limited = limited || !array.isEmpty
        }
      } else if object is NSNull {
        type = "null"; value = "null"
      } else if let number = object as? NSNumber {
        if CFGetTypeID(number) == CFBooleanGetTypeID() {
          type = "bool"; value = number.boolValue ? "true" : "false"
        } else {
          type = ["f", "d"].contains(String(cString: number.objCType)) ? "double" : "int"
          value = number.stringValue
        }
      } else {
        type = "string"; value = object as? String ?? String(describing: object)
      }
      return JSONValueNode(id: "json:" + pointer, name: preview(name), type: type, value: preview(value), children: children)
    }
  }
}

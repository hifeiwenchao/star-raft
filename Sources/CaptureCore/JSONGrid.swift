import Foundation

public struct JSONGrid: Sendable {
  public let columns: [String]
  public let rows: [[String: String]]
  public init?(_ text: String, path: String = "") {
    guard var node = try? JSONSerialization.jsonObject(with: Data(text.utf8)) else { return nil }
    for key in path.split(separator: ".").map(String.init) {
      if let value = (node as? [String: Any])?[key] { node = value }
      else if let array = node as? [Any], let i = Int(key), array.indices.contains(i) { node = array[i] }
      else { return nil }
    }
    guard let objects = node as? [[String: Any]], !objects.isEmpty, objects.count <= 20000 else { return nil }
    let names = Set(objects.flatMap(\.keys))
    guard !names.isEmpty, names.count <= 128, names.count * objects.count <= 500000 else { return nil }
    columns = names.sorted()
    rows = objects.map { row in row.mapValues { value in
      if let string = value as? String { return string }
      guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys]) else { return "" }
      return String(decoding: data, as: UTF8.self)
    } }
  }
  public func indices(query: String, column: String?, ascending: Bool) -> [Int] {
    let matched = rows.indices.filter { query.isEmpty || rows[$0].values.contains { $0.localizedCaseInsensitiveContains(query) } }
    guard let column else { return matched }
    return matched.sorted {
      let a = rows[$0][column] ?? "", b = rows[$1][column] ?? ""
      let comparison = a.localizedStandardCompare(b)
      return comparison == (ascending ? .orderedAscending : .orderedDescending)
    }
  }
  public func csv(_ indices: [Int]) -> String {
    func line(_ values: [String]) -> String {
      values.map { value in
        let prefix = value.first.map { "=+-@\t\r\n".contains($0) } == true ? "'" : ""
        return "\"" + prefix + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
      }.joined(separator: ",")
    }
    return ([line(columns)] + indices.map { i in line(columns.map { rows[i][$0] ?? "" }) }).joined(separator: "\r\n")
  }
}

import Foundation

/// Bound input before handing network-controlled strings to the native text layout engine.
/// These are display limits only: captured data remains available for copy/save/export.
public struct TextPreview: Sendable {
  public let text: String
  public let truncated: Bool

  public static func make(_ source: String, maxBytes: Int = 8192, lineBytes: Int = 512, maxLines: Int = 80) -> TextPreview {
    let budget = max(0, maxBytes)
    var bytes = Array(source.utf8.prefix(budget + 1))
    let overBudget = bytes.count > budget
    if overBudget { bytes.removeLast() }
    // Drop an incomplete trailing UTF-8 scalar rather than displaying a replacement glyph.
    while String(bytes: bytes, encoding: .utf8) == nil, !bytes.isEmpty { bytes.removeLast() }
    let prefix = String(decoding: bytes, as: UTF8.self)
    let lines = prefix.split(separator: "\n", omittingEmptySubsequences: false)
    var truncated = overBudget || lines.count > max(0, maxLines)
    let text = lines.prefix(max(0, maxLines)).map { line -> String in
      var sample = Array(line.utf8.prefix(max(0, lineBytes) + 1))
      let shortened = sample.count > max(0, lineBytes)
      if shortened { sample.removeLast(); truncated = true }
      while String(bytes: sample, encoding: .utf8) == nil, !sample.isEmpty { sample.removeLast() }
      return String(decoding: sample, as: UTF8.self) + (shortened ? "…" : "")
    }.joined(separator: "\n")
    return TextPreview(text: text, truncated: truncated)
  }
}

import Foundation

public enum TextSearch {
  public struct Result: Sendable {
    public let ranges: [NSRange]
    public let limited: Bool
  }
  public struct Window: Sendable {
    public let text: String
    public let highlight: NSRange?
  }

  public static func find(_ query: String, in text: String, maxMatches: Int = 10_000) -> Result {
    guard !query.isEmpty, maxMatches > 0 else { return Result(ranges: [], limited: false) }
    let source = text as NSString
    var offset = 0
    var ranges: [NSRange] = []
    while offset < source.length, !Task.isCancelled {
      let found = source.range(of: query, options: [.caseInsensitive, .literal],
        range: NSRange(location: offset, length: source.length - offset))
      guard found.location != NSNotFound, found.length > 0 else { break }
      if ranges.count == maxMatches { return Result(ranges: ranges, limited: true) }
      ranges.append(found)
      offset = NSMaxRange(found)
    }
    return Result(ranges: ranges, limited: false)
  }

  /// A UTF-16 window of at most 2048 units is at most 8192 UTF-8 bytes.
  public static func window(in text: String, match: NSRange?) -> Window {
    let source = text as NSString
    let center = match?.location ?? 0
    var start = max(0, center - 512)
    var end = min(source.length, max(start + 2048, min(source.length, center + min(match?.length ?? 0, 1024))))
    end = min(end, start + 2048)
    if start > 0, start < source.length, (0xDC00...0xDFFF).contains(source.character(at: start)) { start += 1 }
    if end > start, end < source.length, (0xDC00...0xDFFF).contains(source.character(at: end)) { end -= 1 }
    let window = source.substring(with: NSRange(location: start, length: max(0, end - start)))
    let highlight: NSRange?
    if let match, match.location >= start, match.location < end {
      highlight = NSRange(location: match.location - start, length: min(match.length, end - match.location))
    } else { highlight = nil }
    return Window(text: window, highlight: highlight)
  }
}

import Foundation

public enum CaptureStreamRecord: Sendable {
  case event(CaptureEvent)
  case diagnostic(Data)
}

/// Owned by one pipe reader. Partial lines and decoding stay off the UI actor.
public struct EventStreamDecoder {
  public enum Failure: Error { case lineTooLarge }
  private var buffer = Data()
  private var scanned = 0
  private let maximumLine: Int
  private let decoder = JSONDecoder()

  public init(maximumLine: Int = 16 * 1024 * 1024) {
    self.maximumLine = max(0, maximumLine)
  }

  public mutating func append(_ data: Data) throws -> [CaptureStreamRecord] {
    buffer.append(data)
    var records: [CaptureStreamRecord] = []
    var lineStart = buffer.startIndex
    var searchStart = buffer.index(buffer.startIndex, offsetBy: scanned)
    while let newline = buffer.range(
      of: Data([10]), in: searchStart..<buffer.endIndex
    )?.lowerBound {
      let size = buffer.distance(from: lineStart, to: newline)
      guard size <= maximumLine else { throw Failure.lineTooLarge }
      let line = Data(buffer[lineStart..<newline])
      lineStart = buffer.index(after: newline)
      searchStart = lineStart
      guard !line.isEmpty else { continue }
      if let event = try? decoder.decode(CaptureEvent.self, from: line) {
        records.append(.event(event))
      } else {
        records.append(.diagnostic(line))
      }
    }
    // Compact once per pipe chunk: removing every line's prefix repeatedly
    // moves the remaining chunk and makes batched input quadratic.
    buffer.removeSubrange(buffer.startIndex..<lineStart)
    guard buffer.count <= maximumLine else { throw Failure.lineTooLarge }
    scanned = buffer.count
    return records
  }
}

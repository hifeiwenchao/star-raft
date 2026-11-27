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
    while let newline = buffer.range(
      of: Data([10]), in: buffer.index(buffer.startIndex, offsetBy: scanned)..<buffer.endIndex
    )?.lowerBound {
      let size = buffer.distance(from: buffer.startIndex, to: newline)
      guard size <= maximumLine else { throw Failure.lineTooLarge }
      let line = Data(buffer[..<newline])
      buffer.removeSubrange(...newline)
      scanned = 0
      guard !line.isEmpty else { continue }
      if let event = try? decoder.decode(CaptureEvent.self, from: line) {
        records.append(.event(event))
      } else {
        records.append(.diagnostic(line))
      }
    }
    guard buffer.count <= maximumLine else { throw Failure.lineTooLarge }
    scanned = buffer.count
    return records
  }
}

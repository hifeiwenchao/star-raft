import Foundation

/// Single writer. A new process always starts a fresh segment, so a torn last
/// line never spoils the next launch. Readers ignore incomplete lines.
public final class SocketJournal: @unchecked Sendable {
  private let lock = NSRecursiveLock()
  public struct Record: Codable, Sendable {
    public let flowID: String
    public let message: SocketMessage
    public init(flowID: String, message: SocketMessage) {
      self.flowID = flowID
      self.message = message
    }
    public func matches(_ topic: String) -> Bool {
      topic.isEmpty || (message.mqtt ?? []).contains { packet in
        ([packet.topic].compactMap { $0 } + (packet.topics ?? [])).contains { CaptureQuery.matchesTopic($0, filter: topic) }
      }
    }
  }
  public let directory: URL
  private let segmentLimit: Int, quota: Int
  private var handle: FileHandle?
  private var started = Date.distantPast
  private var size = 0
  private let fm = FileManager.default
  public init(directory: URL, segmentLimit: Int = 100 << 20, quota: Int = 2 << 30) {
    self.directory = directory
    self.segmentLimit = min(segmentLimit, quota)
    self.quota = quota
  }
  public static func files(in directory: URL) throws -> [URL] {
    guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
    return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey])
      .filter { $0.lastPathComponent.hasPrefix("frames-") && $0.pathExtension == "jsonl" &&
        (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
      .sorted { $0.lastPathComponent > $1.lastPathComponent }
  }
  public func close() throws {
    lock.lock(); defer { lock.unlock() }
    defer { handle = nil }
    try handle?.close()
  }
  public func append(_ record: Record, now: Date = Date()) throws {
    lock.lock(); defer { lock.unlock() }
    var data = try JSONEncoder().encode(record)
    data.append(10)
    guard data.count <= segmentLimit else { throw CocoaError(.fileWriteOutOfSpace) }
    if handle == nil || size + data.count > segmentLimit || now.timeIntervalSince(started) >= 3600 {
      try close()
      try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      var reserved = segmentLimit
      for url in try Self.files(in: directory) {
        let attrs = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        reserved += attrs.fileSize ?? 0
        if reserved > quota || now.timeIntervalSince(attrs.contentModificationDate ?? now) >= 7 * 86400 {
          try fm.removeItem(at: url)
          reserved -= attrs.fileSize ?? 0
        }
      }
      let file = directory.appendingPathComponent("frames-\(Int64(now.timeIntervalSince1970 * 1000))-\(UUID()).jsonl")
      guard fm.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
        throw CocoaError(.fileWriteUnknown)
      }
      handle = try FileHandle(forWritingTo: file)
      started = now
      size = 0
    }
    try handle?.write(contentsOf: data)
    size += data.count
  }
  public static func page(_ url: URL, offset: UInt64) throws -> (records: [Record], next: UInt64?) {
    let file = try FileHandle(forReadingFrom: url)
    defer { try? file.close() }
    try file.seek(toOffset: offset)
    var buffer = Data(), records: [Record] = []
    var cursor = offset
    let decoder = JSONDecoder()
    while let chunk = try file.read(upToCount: 65536), !chunk.isEmpty {
      buffer.append(chunk)
      while let end = buffer.firstIndex(of: 10) {
        let line = buffer[..<end]
        cursor += UInt64(line.count + 1)
        if let record = try? decoder.decode(Record.self, from: line) { records.append(record) }
        buffer.removeSubrange(...end)
        if records.count >= 100 || cursor - offset >= 2 << 20 {
          return (records, cursor < (try file.seekToEnd()) ? cursor : nil)
        }
      }
      if buffer.count > 4 << 20 { throw CocoaError(.fileReadCorruptFile) }
    }
    return (records, nil)
  }
}

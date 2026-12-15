import Foundation

/// One private, atomically replaced checkpoint. A generation prevents a queued
/// save from recreating data after the user clears a session or turns recovery off.
public actor SessionRecoveryFile {
  public static let retention: TimeInterval = 7 * 24 * 60 * 60
  private let directory: URL
  private var generation: UInt64 = 0
  private var url: URL { directory.appendingPathComponent("latest.starraft") }
  private var staging: URL { directory.appendingPathComponent("incoming.tmp") }

  public init(directory: URL) { self.directory = directory }

  public func save(_ flows: [CaptureFlow], generation requested: UInt64) throws {
    guard requested >= generation else { return }
    generation = requested
    let data = try CaptureSessionCodec.data(for: flows)
    let files = FileManager.default
    try files.createDirectory(at: directory, withIntermediateDirectories: true,
                              attributes: [.posixPermissions: 0o700])
    try removeIfPresent(staging)
    guard files.createFile(atPath: staging.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
      throw CocoaError(.fileWriteUnknown)
    }
    defer { try? removeIfPresent(staging) }
    let handle = try FileHandle(forWritingTo: staging)
    do {
      try handle.write(contentsOf: data)
      try handle.synchronize()
      try handle.close()
    } catch {
      try? handle.close()
      throw error
    }
    guard rename(staging.path, url.path) == 0 else {
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
  }

  public func load(now: Date = Date(), retention: TimeInterval = SessionRecoveryFile.retention) throws -> [CaptureFlow]? {
    try removeIfPresent(staging)
    do { return try readSnapshot(now: now, retention: retention) }
    catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
      return nil
    }
  }

  private func readSnapshot(now: Date, retention: TimeInterval) throws -> [CaptureFlow]? {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    guard let date = attributes[.modificationDate] as? Date,
          date.addingTimeInterval(retention) > now else {
      try removeIfPresent(url)
      return nil
    }
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    let data = try handle.read(upToCount: CaptureSessionCodec.maximumFileBytes + 1) ?? Data()
    return try CaptureSessionCodec.flows(from: data)
  }

  public func archive(generation requested: UInt64, keep: Int = 5) throws {
    guard requested == generation, keep > 0 else { return }
    let files = FileManager.default
    let location = directory.appendingPathComponent("archive-" + UUID().uuidString + ".starraft")
    try files.linkItem(at: url, to: location)
    let saved = try archives().map { file in
      (file, try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? .distantPast)
    }.sorted { $0.1 > $1.1 }
    for item in saved.dropFirst(keep) { try removeIfPresent(item.0) }
  }

  private func archives() throws -> [URL] {
    guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
    return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey])
      .filter { $0.lastPathComponent.hasPrefix("archive-") && $0.pathExtension == "starraft" && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
  }

  public func clearArchives() throws {
    for file in try archives() { try removeIfPresent(file) }
  }

  public func discard(generation requested: UInt64) throws {
    guard requested >= generation else { return }
    generation = requested
    try removeIfPresent(staging)
    try removeIfPresent(url)
  }

  private func removeIfPresent(_ file: URL) throws {
    do { try FileManager.default.removeItem(at: file) }
    catch let error as CocoaError where error.code == .fileNoSuchFile { }
  }
}

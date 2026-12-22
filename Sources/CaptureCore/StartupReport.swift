import Foundation

public struct StartupReport: Sendable {
  private let directory: URL
  public init(directory: URL) { self.directory = directory.appendingPathComponent("telemetry") }
  private var legacyID: URL { directory.appendingPathComponent("installation") }
  private var target: URL {
    FileManager.default.fileExists(atPath: legacyID.path) ? legacyID : directory.appendingPathComponent("installation-v2")
  }

  func installation() throws -> String {
    let fm = FileManager.default
    let target = self.target
    if !fm.fileExists(atPath: target.path) {
      try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      let temp = directory.appendingPathComponent(UUID().uuidString)
      defer { try? fm.removeItem(at: temp) }
      try Data(UUID().uuidString.lowercased().utf8).write(to: temp, options: .withoutOverwriting)
      // Publish only a complete ID. Concurrent launches share the first successful link.
      do { try fm.linkItem(at: temp, to: target) }
      catch { if !fm.fileExists(atPath: target.path) { throw error } }
    }
    return try existingInstallation()
  }

  func existingInstallation() throws -> String {
    let id = try String(contentsOf: target, encoding: .utf8)
    guard TelemetryAPI.validID(id) else { throw CocoaError(.fileReadCorruptFile) }
    return id
  }

  public func launch(version: String) async {
    _ = await report(version: version, send: TelemetryAPI.send, sleep: { try await Task.sleep(for: .seconds($0)) })
  }

  func report(version: String, send: (URLRequest) async throws -> (Int, String?, Data),
              sleep: (Double) async throws -> Void) async -> Bool {
    guard !Task.isCancelled,
      version.wholeMatch(of: #/[A-Za-z0-9][A-Za-z0-9._+\-]{0,63}/#) != nil,
      let id = try? installation() else { return false }
    let start = Int(Date().timeIntervalSince1970)
    let fields: [String: Any] = ["app_id": TelemetryAPI.appID, "event": "startup", "installation_id": id,
      "event_id": UUID().uuidString.lowercased(), "version": version, "os": "macos", "timestamp": start]
    guard let body = try? JSONSerialization.data(withJSONObject: fields),
      let request = try? TelemetryAPI.report.request(body) else { return false }
    for attempt in 0...2 {
      guard !Task.isCancelled, Date().timeIntervalSince1970 - Double(start) < 86400 else { return false }
      let (status, retry, data) = (try? await send(request)) ?? (503, nil, Data())
      guard !Task.isCancelled else { return false }
      if status == 200 { return TelemetryAPI.accepted(data) }
      guard attempt < 2, status == 429 || (500...599).contains(status) else { return false }
      let seconds = Double(TelemetryAPI.retrySeconds(retry))
      let wait = max(attempt == 0 ? 5 : 30, seconds) + Double.random(in: 0..<1)
      guard Date().timeIntervalSince1970 - Double(start) + wait < 86400 else { return false }
      do { try await sleep(wait) } catch { return false }
    }
    return false
  }
}

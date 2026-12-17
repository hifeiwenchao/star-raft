import Foundation

public struct StartupReport: Sendable {
  private let directory: URL
  private var consent: URL { directory.appendingPathComponent("enabled") }
  public init(directory: URL) { self.directory = directory.appendingPathComponent("telemetry") }
  // Older versions removed the enabled flag on opt-out but kept the installation ID.
  private var legacyID: URL { directory.appendingPathComponent("installation") }
  public var enabled: Bool {
    do { return try Data(contentsOf: consent) == Data("yes".utf8) }
    catch CocoaError.fileReadNoSuchFile { return !FileManager.default.fileExists(atPath: legacyID.path) }
    catch { return false }
  }

  public func configure(_ enabled: Bool) throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try Data((enabled ? "yes" : "no").utf8).write(to: consent, options: .atomic)
  }

  func installation() throws -> String {
    let fm = FileManager.default
    let target = fm.fileExists(atPath: legacyID.path) ? legacyID : directory.appendingPathComponent("installation-v2")
    if !fm.fileExists(atPath: target.path) {
      try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      let temp = directory.appendingPathComponent(UUID().uuidString)
      defer { try? fm.removeItem(at: temp) }
      try Data(UUID().uuidString.lowercased().utf8).write(to: temp, options: .withoutOverwriting)
      // Publish only a complete ID. Concurrent launches share the first successful link.
      do { try fm.linkItem(at: temp, to: target) }
      catch { if !fm.fileExists(atPath: target.path) { throw error } }
    }
    let id = try String(contentsOf: target, encoding: .utf8)
    guard let uuid = UUID(uuidString: id), uuid.uuidString.lowercased() == id,
      uuid.uuid.6 >> 4 == 4, uuid.uuid.8 >> 6 == 2 else { throw CocoaError(.fileReadCorruptFile) }
    return id
  }

  public func launch(version: String) async {
    guard enabled, !Task.isCancelled else { return }
    let config = URLSessionConfiguration.ephemeral
    config.connectionProxyDictionary = [:]
    config.httpCookieStorage = nil
    config.urlCredentialStorage = nil
    config.timeoutIntervalForResource = 2
    let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    defer { session.invalidateAndCancel() }
    _ = await report(version: version, send: { request in
      let (data, response) = try await session.data(for: request)
      guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
      return (http.statusCode, http.value(forHTTPHeaderField: "Retry-After"), data)
    }, sleep: { try await Task.sleep(for: .seconds($0)) })
  }

  func report(version: String, send: (URLRequest) async throws -> (Int, String?, Data),
              sleep: (Double) async throws -> Void) async -> Bool {
    guard enabled, !Task.isCancelled,
      version.wholeMatch(of: #/[A-Za-z0-9][A-Za-z0-9._+\-]{0,63}/#) != nil,
      let id = try? installation() else { return false }
    let fields = ["app_id": "star-raft", "event": "startup", "installation_id": id,
                  "event_id": UUID().uuidString.lowercased(), "version": version, "os": "macos"]
    guard let body = try? JSONEncoder().encode(fields), body.count <= 4096 else { return false }
    var request = URLRequest(url: URL(string: "https://www.feiwenchao.com/api/telemetry/v1/report")!, timeoutInterval: 2)
    request.httpMethod = "POST"
    request.setValue("StarRaft", forHTTPHeaderField: "User-Agent")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = body
    let start = Date()
    for attempt in 0...2 {
      guard enabled, !Task.isCancelled, Date().timeIntervalSince(start) < 86400 else { return false }
      let (status, retry, data) = (try? await send(request)) ?? (503, nil, Data())
      if status == 200 {
        struct Reply: Decodable { let code: Int }
        return (try? JSONDecoder().decode(Reply.self, from: data))?.code == 0
      }
      guard attempt < 2, enabled, status == 429 || (500...599).contains(status),
        let seconds = Double(retry ?? "0"), seconds.isFinite, !Task.isCancelled else { return false }
      let wait = max(attempt == 0 ? 5 : 30, seconds) + Double.random(in: 0..<1)
      guard Date().timeIntervalSince(start) + wait < 86400 else { return false }
      do { try await sleep(wait) } catch { return false }
    }
    return false
  }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
  func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                  newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
    completionHandler(nil)
  }
}

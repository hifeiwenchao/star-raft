import Combine
import Foundation

// Keep the wire model closed. Never persist raw system reports, diagnostics or user text.
struct CrashEvent: Codable, Sendable {
  struct Exception: Codable {
    let type, message: String
    var signal: String?
    var code: String?
    var stack_trace: String?
  }
  let app_id: String
  let installation_id, event_id, version, level, os: String
  let timestamp: Int
  let exception: Exception
  let context: [String: String]

  init(installation: String, version: String, at time: Int, exception: Exception, fatal: Bool) {
    app_id = "star-raft"
    installation_id = installation
    event_id = UUID().uuidString.lowercased()
    self.version = version
    timestamp = time
    os = "macos"
    level = fatal ? "fatal" : "error"
    self.exception = exception
    context = fatal ? ["module": "desktop"] : ["module": "engine", "operation": "run"]
  }

  static func parseIPS(_ data: Data, installation: String, since: Double, now: Int) -> (UUID, Self)? {
    typealias Object = [String: Any]
    guard let newline = data.firstIndex(of: 10),
      let header = try? JSONSerialization.jsonObject(with: data[..<newline]) as? Object,
      header["bundleID"] as? String == "com.feiwenchao.star-raft", header["bug_type"] as? String == "309",
      let incident = UUID(uuidString: header["incident_id"] as? String ?? ""),
      let version = header["app_version"] as? String,
      version.wholeMatch(of: #/[A-Za-z0-9][A-Za-z0-9._+\-]{0,63}/#) != nil,
      let report = try? JSONSerialization.jsonObject(with: data[(newline+1)...]) as? Object,
      report["procName"] as? String == "StarRaft",
      let raw = report["captureTime"] as? String, let info = report["exception"] as? Object else { return nil }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSSS Z"
    guard let time = formatter.date(from: raw)?.timeIntervalSince1970, time >= since,
      Int(time) >= now - 604800, Int(time) <= now + 300 else { return nil }
    let kind = info["type"] as? String ?? ""
    let signal = info["signal"] as? String ?? ""
    guard !["SIGKILL", "SIGTERM", "SIGINT", "SIGQUIT"].contains(signal) else { return nil }
    var exception = Exception(type: ["EXC_BAD_ACCESS", "EXC_CRASH", "EXC_BREAKPOINT", "EXC_BAD_INSTRUCTION",
      "EXC_ARITHMETIC", "EXC_GUARD", "EXC_RESOURCE"].contains(kind) ? kind : "NativeCrash", message: "Desktop process crashed")
    if ["SIGABRT", "SIGSEGV", "SIGBUS", "SIGILL", "SIGTRAP", "SIGFPE"].contains(signal) { exception.signal = signal }
    if let images = report["usedImages"] as? [Object], let threads = report["threads"] as? [Object],
      let frames = threads.first(where: { $0["triggered"] as? Bool == true })?["frames"] as? [Object] {
      let lines = frames.prefix(128).compactMap { frame -> String? in
        guard let i = frame["imageIndex"] as? Int, images.indices.contains(i), images[i]["name"] as? String == "StarRaft",
          let offset = frame["imageOffset"] as? UInt64 else { return nil }
        return "StarRaft+0x" + String(offset, radix: 16)
      }
      if !lines.isEmpty { exception.stack_trace = lines.joined(separator: "\n") }
    }
    return (incident, Self(installation: installation, version: version, at: Int(time), exception: exception, fatal: true))
  }
}

struct CrashQueue: Codable {
  struct Entry: Codable {
    let event: CrashEvent
    var rejected = false
  }
  let since: Double
  var seen: [UUID: Int] = [:]
  var entries: [Entry] = []
  var retryAt = 0
  var attempts: [Int] = []
  mutating func prune(_ now: Int) {
    entries.removeAll { $0.event.timestamp < now - 604800 || $0.event.timestamp > now + 300 }
    seen = seen.filter { $0.value >= now - 604800 }
    attempts.removeAll { $0 < now - 60 }
  }
  mutating func add(_ event: CrashEvent, incident: UUID? = nil) {
    if let incident {
      guard seen[incident] == nil else { return }
      seen[incident] = event.timestamp
    }
    entries.append(Entry(event: event))
    entries = Array(entries.suffix(20))
  }
  static func request(_ event: CrashEvent) throws -> URLRequest {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let body = try encoder.encode(event)
    guard body.count <= 262144, (event.exception.stack_trace?.utf8.count ?? 0) <= 131072 else { throw URLError(.dataLengthExceedsMaximum) }
    var request = URLRequest(url: URL(string: "https://www.feiwenchao.com/api/telemetry/v1/crash")!, timeoutInterval: 10)
    request.httpMethod = "POST"
    request.httpBody = body
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("StarRaft", forHTTPHeaderField: "User-Agent")
    return request
  }
  mutating func complete(_ id: String, status: Int, retry: String?, data: Data, now: Int, backoff: Int) {
    guard let index = entries.firstIndex(where: { $0.event.event_id == id }) else { return }
    if status == 200, let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let code = reply["code"] as? NSNumber, CFGetTypeID(code) != CFBooleanGetTypeID(), code.intValue == 0,
      code.doubleValue == 0, reply["message"] as? String == "ok", reply["data"] is NSNull {
      entries.remove(at: index)
    } else if status == 429 || (500...599).contains(status) {
      retryAt = now + 1 + min(604801, max(1, status == 429 ? Int(retry ?? "") ?? 60 : backoff))
    } else {
      entries[index].rejected = true
    }
  }
}

@MainActor public final class CrashReporter: ObservableObject {
  @Published public private(set) var enabled = false
  private let directory: URL
  private var file: URL { directory.appendingPathComponent("telemetry/crashes.json") }
  private var disabledFile: URL { directory.appendingPathComponent("telemetry/crashes.disabled") }
  private var state = CrashQueue(since: 0)
  private var worker: Task<Void, Never>?
  private var eligibleIDs = Set<String>()
  private var now: Int { Int(Date().timeIntervalSince1970) }

  public init(directory: URL) { self.directory = directory }

  public func launch() {
    let fm = FileManager.default
    if fm.fileExists(atPath: disabledFile.path) {
      try? removeFileIfPresent(file)
      return
    }
    if !fm.fileExists(atPath: file.path) {
      // Start a new reporting window without importing pre-upgrade crash reports.
      try? setEnabled(true)
      return
    }
    guard let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode(CrashQueue.self, from: data),
      saved.since > 0 else { return }
    state = saved
    enabled = true
    state.prune(now)
    let since = state.since, directory = directory
    worker = Task {
      guard !Task.isCancelled else { return }
      let reports = await Task.detached(priority: .utility) {
        Self.readReports(directory: directory, since: since)
      }.value
      guard !Task.isCancelled else { return }
      for (incident, event) in reports { state.add(event, incident: incident) }
      let old = state.entries.filter { !$0.rejected && !eligibleIDs.contains($0.event.event_id) }
      eligibleIDs.formUnion(old.prefix(5).map { $0.event.event_id })
      _ = persist()
      await drain()
    }
  }

  nonisolated private static func readReports(directory: URL, since: Double) -> [(UUID, CrashEvent)] {
    let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DiagnosticReports")
    guard let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey]),
      let installation = try? StartupReport(directory: directory).installation() else { return [] }
    let now = Int(Date().timeIntervalSince1970)
    return files.filter { $0.lastPathComponent.hasPrefix("StarRaft-") && $0.pathExtension == "ips" }
      .sorted { $0.lastPathComponent < $1.lastPathComponent }.suffix(20).compactMap { url in
        guard let attrs = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
          attrs.isRegularFile == true, let size = attrs.fileSize, size <= 8 << 20,
          let date = attrs.contentModificationDate, date.timeIntervalSince1970 >= since,
          let data = try? Data(contentsOf: url) else { return nil }
        return CrashEvent.parseIPS(data, installation: installation, since: since, now: now)
      }
  }

  public func setEnabled(_ value: Bool) throws {
    guard enabled != value else { return }
    if value {
      _ = try StartupReport(directory: directory).installation()
      state = CrashQueue(since: Date().timeIntervalSince1970)
      guard persist() else { throw CocoaError(.fileWriteUnknown) }
      try removeFileIfPresent(disabledFile)
      enabled = true
      return
    }
    // Persist the opt-out separately before clearing all queued events.
    try Data().write(to: disabledFile, options: .atomic)
    enabled = false
    worker?.cancel()
    worker = nil
    eligibleIDs.removeAll()
    state = CrashQueue(since: 0)
    try removeFileIfPresent(file)
  }

  private func removeFileIfPresent(_ url: URL) throws {
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return }
    guard !isDirectory.boolValue else { throw CocoaError(.fileWriteUnknown) }
    try FileManager.default.removeItem(at: url)
  }

  public func engineExited(_ code: Int32, version: String) {
    guard enabled, version.wholeMatch(of: #/[A-Za-z0-9][A-Za-z0-9._+\-]{0,63}/#) != nil,
      let installation = try? StartupReport(directory: directory).installation() else { return }
    let exception = CrashEvent.Exception(type: "EngineExit", message: "Capture engine exited unexpectedly", code: String(code))
    let event = CrashEvent(installation: installation, version: version, at: now, exception: exception, fatal: false)
    state.prune(now)
    state.add(event)
    eligibleIDs.insert(event.event_id)
    guard persist(), worker == nil else { return }
    worker = Task { await drain() }
  }

  private func persist() -> Bool {
    do {
      try JSONEncoder().encode(state).write(to: file, options: .atomic)
      return true
    } catch { return false }
  }

  private func drain() async {
    let config = URLSessionConfiguration.ephemeral
    config.connectionProxyDictionary = [:]
    config.httpCookieStorage = nil
    config.urlCredentialStorage = nil
    config.timeoutIntervalForResource = 10
    let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    defer {
      session.invalidateAndCancel()
      if !Task.isCancelled { worker = nil }
    }
    var backoff = 5
    while enabled && !Task.isCancelled {
      state.prune(now)
      eligibleIDs.formIntersection(state.entries.map { $0.event.event_id })
      guard let entry = state.entries.first(where: { !$0.rejected && eligibleIDs.contains($0.event.event_id) }) else {
        _ = persist(); return
      }
      let deadline = max(state.retryAt, state.attempts.count >= 5 ? state.attempts[0] + 61 : 0)
      if deadline > now {
        do { try await Task.sleep(for: .seconds(min(3600, deadline - now))) } catch { return }
        continue
      }
      guard let request = try? CrashQueue.request(entry.event) else { return }
      state.attempts.append(now)
      guard persist() else { return }
      var status = 503, retry: String?, result = Data()
      do {
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse {
          status = http.statusCode
          retry = http.value(forHTTPHeaderField: "Retry-After")
          result = data
        }
      } catch { /* retain the original event for delayed retry */ }
      guard !Task.isCancelled else { return }
      state.complete(entry.event.event_id, status: status, retry: retry, data: result, now: now, backoff: backoff)
      backoff = state.retryAt > now ? min(3600, backoff * 2) : 5
      guard persist() else { return }
    }
  }
}

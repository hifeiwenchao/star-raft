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
  private static let fatalTypes = ["EXC_BAD_ACCESS", "EXC_CRASH", "EXC_BREAKPOINT", "EXC_BAD_INSTRUCTION",
    "EXC_ARITHMETIC", "EXC_GUARD", "EXC_RESOURCE", "NativeCrash"]
  private static let signals = ["SIGABRT", "SIGSEGV", "SIGBUS", "SIGILL", "SIGTRAP", "SIGFPE"]

  // Also enforce the original capture policy when restoring a local outbox.
  var safeToSend: Bool {
    guard app_id == TelemetryAPI.appID, os == "macos", TelemetryAPI.validID(installation_id),
      TelemetryAPI.validID(event_id), version.wholeMatch(of: #/[A-Za-z0-9][A-Za-z0-9._+\-]{0,63}/#) != nil
    else { return false }
    if level == "error" {
      return context == ["module": "engine", "operation": "run"] && exception.type == "EngineExit"
        && exception.message == "Capture engine exited unexpectedly" && Int32(exception.code ?? "") != nil
        && exception.signal == nil && exception.stack_trace == nil
    }
    guard level == "fatal", context == ["module": "desktop"], Self.fatalTypes.contains(exception.type),
      exception.message == "Desktop process crashed", exception.code == nil,
      exception.signal.map(Self.signals.contains) ?? true else { return false }
    guard let stack = exception.stack_trace else { return true }
    let frames = stack.split(separator: "\n", omittingEmptySubsequences: false)
    return frames.count <= 128 && frames.allSatisfy { $0.wholeMatch(of: #/StarRaft\+0x[a-f0-9]{1,16}/#) != nil }
  }

  init(installation: String, version: String, at time: Int, exception: Exception, fatal: Bool) {
    app_id = TelemetryAPI.appID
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
    var exception = Exception(type: fatalTypes.contains(kind) ? kind : "NativeCrash", message: "Desktop process crashed")
    if signals.contains(signal) { exception.signal = signal }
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
  var grant: UUID?
  var seen: [UUID: Int] = [:]
  var entries: [Entry] = []
  var retryAt = 0
  var attempts: [Int] = []
  mutating func prune(_ now: Int) {
    entries.removeAll { $0.event.timestamp < now - 604800 || $0.event.timestamp > now + 300 }
    seen = seen.filter { $0.value >= now - 604800 }
    attempts.removeAll { $0 < now - 60 || $0 > now + 300 }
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
    guard event.safeToSend else { throw CocoaError(.fileReadCorruptFile) }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let body = try encoder.encode(event)
    guard (event.exception.stack_trace?.utf8.count ?? 0) <= 131072 else { throw URLError(.dataLengthExceedsMaximum) }
    return try TelemetryAPI.crash.request(body)
  }
  mutating func complete(_ id: String, status: Int, retry: String?, data: Data, now: Int, backoff: Int) {
    guard let index = entries.firstIndex(where: { $0.event.event_id == id }) else { return }
    if status == 200, let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let code = reply["code"] as? NSNumber, CFGetTypeID(code) != CFBooleanGetTypeID(), code.intValue == 0,
      code.doubleValue == 0, reply["message"] as? String == "ok", reply["data"] is NSNull {
      entries.remove(at: index)
    } else if status == 429 || (500...599).contains(status) {
      let seconds = Int(retry ?? "") ?? (status == 429 ? 60 : 0)
      retryAt = now + 1 + min(604801, max(backoff, seconds))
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
  private var permission: ReportingPermission { .init(file: directory.appendingPathComponent("telemetry/crashes.enabled")) }
  private var grant: UUID?
  private var authorized: Bool { enabled && grant != nil && permission.grant == grant }
  private var state = CrashQueue(since: 0)
  private var worker: Task<Void, Never>?
  private var eligibleIDs = Set<String>()
  private var now: Int { Int(Date().timeIntervalSince1970) }

  public init(directory: URL) { self.directory = directory }

  public func launch() {
    guard !enabled else { return }
    // Older releases created a queue automatically. Its presence is not consent.
    guard let token = permission.grant, !FileManager.default.fileExists(atPath: disabledFile.path) else {
      try? removeFileIfPresent(file)
      return
    }
    if let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 6 << 20,
      let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode(CrashQueue.self, from: data),
      saved.grant == token, saved.since > 0 {
      state = saved
      state.entries = Array(saved.entries.suffix(20).filter { $0.event.safeToSend })
    } else {
      state = CrashQueue(since: Date().timeIntervalSince1970, grant: token)
      guard persist() else { return }
    }
    grant = token
    enabled = true
    state.prune(now)
    let since = state.since, directory = directory
    worker = Task {
      guard !Task.isCancelled, authorized else { return }
      let reports = await Task.detached(priority: .utility) {
        Self.readReports(directory: directory, since: since)
      }.value
      guard !Task.isCancelled, authorized else { return }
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
      let token = UUID()
      state = CrashQueue(since: Date().timeIntervalSince1970, grant: token)
      guard persist() else { throw CocoaError(.fileWriteUnknown) }
      try removeFileIfPresent(disabledFile)
      grant = try permission.enable(token)
      enabled = true
      return
    }
    try permission.disable()
    grant = nil
    enabled = false
    stop()
    eligibleIDs.removeAll()
    state = CrashQueue(since: 0)
    try removeFileIfPresent(file)
  }

  public func stop() {
    worker?.cancel()
    worker = nil
  }

  private func removeFileIfPresent(_ url: URL) throws {
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return }
    guard !isDirectory.boolValue else { throw CocoaError(.fileWriteUnknown) }
    try FileManager.default.removeItem(at: url)
  }

  public func engineExited(_ code: Int32, version: String) {
    guard authorized, version.wholeMatch(of: #/[A-Za-z0-9][A-Za-z0-9._+\-]{0,63}/#) != nil,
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
    defer { if !Task.isCancelled { worker = nil } }
    var backoff = 5
    while authorized && !Task.isCancelled {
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
      guard let request = try? CrashQueue.request(entry.event) else {
        state.entries.removeAll { $0.event.event_id == entry.event.event_id }
        continue
      }
      state.attempts.append(now)
      guard persist(), authorized else { return }
      let (status, retry, result) = (try? await TelemetryAPI.send(request)) ?? (503, nil, Data())
      guard !Task.isCancelled, authorized else { return }
      state.complete(entry.event.event_id, status: status, retry: retry, data: result, now: now, backoff: backoff)
      backoff = state.retryAt > now ? min(3600, backoff * 2) : 5
      guard persist() else { return }
    }
  }
}

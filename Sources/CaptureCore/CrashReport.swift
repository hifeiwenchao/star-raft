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
    seen = seen.filter { $0.value >= now - 604800 && $0.value <= now + 300 }
    attempts = Array(attempts.filter { $0 >= now - 60 && $0 <= now + 300 }.sorted().suffix(5))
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
    if status == 200, TelemetryAPI.accepted(data) {
      entries.remove(at: index)
    } else if status == 429 || (500...599).contains(status) {
      let seconds = TelemetryAPI.retrySeconds(retry, fallback: status == 429 ? 60 : 0)
      retryAt = now + 1 + min(604801, max(backoff, seconds))
    } else {
      entries[index].rejected = true
    }
  }
}

/// Stored separately from the queue so corrupt or stale events cannot grant permission.
private struct CrashConsent: Codable, Equatable {
  let app_id: String
  let installation_id: String
  var grant: UUID
  var allowed: Bool
  var declined_at: Int?
  var since: Double

  func canAsk(at now: Int) -> Bool {
    !allowed && (declined_at.map { $0 <= now - 30 * 86400 } ?? true)
  }
}

@MainActor public final class CrashReporter: ObservableObject {
  @Published public private(set) var enabled = false
  private let directory: URL
  private let identity: StartupReport
  private var file: URL { directory.appendingPathComponent("crashes.json") }
  private var permission: URL { directory.appendingPathComponent("crash-consent.json") }
  private var decision: CrashConsent?
  private var state = CrashQueue(since: 0)
  private(set) var worker: Task<Void, Never>?
  private var eligibleIDs = Set<String>()
  private var launched = false
  private var scanning = false
  private var stopped = false
  private let clock: () -> Double
  private let send: (URLRequest) async throws -> TelemetryAPI.Response
  private var now: Int { Int(clock()) }

  public convenience init(directory: URL) {
    self.init(directory: directory, send: TelemetryAPI.send)
  }

  init(directory: URL, clock: @escaping () -> Double = { Date().timeIntervalSince1970 },
       send: @escaping (URLRequest) async throws -> TelemetryAPI.Response) {
    self.directory = directory.appendingPathComponent("telemetry")
    identity = StartupReport(directory: directory)
    self.clock = clock
    self.send = send
  }

  private func read<T: Decodable>(_ type: T.Type, at url: URL, limit: Int) -> T? {
    guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= limit,
      let data = try? Data(contentsOf: url) else { return nil }
    return try? JSONDecoder().decode(type, from: data)
  }

  private var current: Bool {
    guard let decision, !stopped, (try? identity.existingInstallation()) == decision.installation_id else { return false }
    return read(CrashConsent.self, at: permission, limit: 4096) == decision
  }

  private var authorized: Bool { enabled && current }

  private func prepare() throws {
    if decision != nil {
      guard current else { throw CocoaError(.fileReadUnknown) }
      return
    }
    let installation = try identity.installation()
    let saved = read(CrashQueue.self, at: file, limit: 6 << 20)
    let choice: CrashConsent
    if let local = read(CrashConsent.self, at: permission, limit: 4096),
      local.app_id == TelemetryAPI.appID, local.installation_id == installation,
      !local.allowed || local.declined_at == nil {
      choice = local
    } else {
      let old = directory.appendingPathComponent("crashes.enabled")
      let manager = FileManager.default
      let prior = manager.fileExists(atPath: permission.path)
      // A previous grant is usable only if its original queue identifies this installation.
      if !prior, let saved, let token = saved.grant, saved.since > 0, !saved.entries.isEmpty,
        saved.entries.allSatisfy({ $0.event.safeToSend && $0.event.installation_id == installation }),
        !manager.fileExists(atPath: directory.appendingPathComponent("crashes.disabled").path),
        let raw = try? String(contentsOf: old, encoding: .utf8), UUID(uuidString: raw) == token {
        choice = CrashConsent(app_id: TelemetryAPI.appID, installation_id: installation,
                              grant: token, allowed: true, since: saved.since)
      } else {
        choice = CrashConsent(app_id: TelemetryAPI.appID, installation_id: installation,
                              grant: UUID(), allowed: false, since: prior ? clock() : 0)
      }
      try JSONEncoder().encode(choice).write(to: permission, options: .atomic)
      _ = unlink(old.path)
    }
    decision = choice
    if let saved, saved.grant == choice.grant {
      state = saved
      state.entries = Array(saved.entries.filter {
        $0.event.safeToSend && $0.event.installation_id == installation
      }.suffix(20))
    } else {
      state = CrashQueue(since: choice.since, grant: choice.grant)
    }
    state.prune(now)
    enabled = choice.allowed
    guard persist() else { throw CocoaError(.fileWriteUnknown) }
  }

  /// Only events pending at startup (including native reports) can trigger a prompt.
  public func launch(diagnostics: URL? = nil) async -> Bool {
    guard !launched, !stopped, !Task.isCancelled else { return false }
    launched = true
    do { try prepare() } catch { return false }
    guard let choice = decision else { return false }
    let pending = Set(state.entries.map { $0.event.event_id })
    let folder = diagnostics ?? FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Logs/DiagnosticReports")
    let start = now
    scanning = true
    let reports = await Task.detached(priority: .utility) {
      Self.readReports(folder: folder, installation: choice.installation_id, since: choice.since, now: start)
    }.value
    scanning = false
    guard !Task.isCancelled, current, decision?.grant == choice.grant else { return false }
    for (incident, event) in reports { state.add(event, incident: incident) }
    state.prune(now)
    guard persist() else { return false }
    if enabled {
      replay()
      return false
    }
    return choice.canAsk(at: now) && state.entries.contains {
      !$0.rejected && (pending.contains($0.event.event_id) || $0.event.level == "fatal")
    }
  }

  nonisolated private static func readReports(folder: URL, installation: String, since: Double, now: Int) -> [(UUID, CrashEvent)] {
    guard let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])
    else { return [] }
    return files.filter { $0.lastPathComponent.hasPrefix("StarRaft-") && $0.pathExtension == "ips" }
      .sorted { $0.lastPathComponent < $1.lastPathComponent }.suffix(20).compactMap { url in
        guard let attrs = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
          attrs.isRegularFile == true, let size = attrs.fileSize, size <= 8 << 20,
          let date = attrs.contentModificationDate, date.timeIntervalSince1970 >= max(since, Double(now - 604800)),
          let data = try? Data(contentsOf: url) else { return nil }
        return CrashEvent.parseIPS(data, installation: installation, since: since, now: now)
      }
  }

  private func replay() {
    let pending = state.entries.filter { !$0.rejected && !eligibleIDs.contains($0.event.event_id) }
    eligibleIDs.formUnion(pending.prefix(5).map { $0.event.event_id })
    schedule()
  }

  public func setEnabled(_ value: Bool) throws {
    try prepare()
    guard var choice = decision, !value || !enabled else { return }
    let time = clock()
    state.prune(Int(time))
    choice.allowed = value
    choice.declined_at = value ? nil : Int(time)
    if !value {
      choice.grant = UUID()
      choice.since = time
    }
    // Commit the new generation before clearing so a leftover queue cannot be revived.
    try JSONEncoder().encode(choice).write(to: permission, options: .atomic)
    decision = choice
    enabled = value
    if value {
      if !scanning { replay() }
    } else {
      worker?.cancel()
      worker = nil
      eligibleIDs.removeAll()
      state = CrashQueue(since: time, grant: choice.grant, seen: state.seen,
                         retryAt: state.retryAt, attempts: state.attempts)
      guard persist() else { throw CocoaError(.fileWriteUnknown) }
    }
  }

  public func stop() {
    stopped = true
    worker?.cancel()
    worker = nil
  }

  public func engineExited(_ code: Int32, version: String) {
    guard current, let installation = decision?.installation_id,
      version.wholeMatch(of: #/[A-Za-z0-9][A-Za-z0-9._+\-]{0,63}/#) != nil else { return }
    let exception = CrashEvent.Exception(type: "EngineExit", message: "Capture engine exited unexpectedly", code: String(code))
    let event = CrashEvent(installation: installation, version: version, at: now, exception: exception, fatal: false)
    state.prune(now)
    state.add(event)
    guard persist(), enabled else { return }
    eligibleIDs.insert(event.event_id)
    schedule()
  }

  private func schedule() {
    guard worker == nil, !eligibleIDs.isEmpty, authorized else { return }
    worker = Task { await drain() }
  }

  private func persist() -> Bool {
    guard current else { return false }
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
      let (status, retry, result) = (try? await send(request)) ?? (503, nil, Data())
      guard !Task.isCancelled, authorized else { return }
      state.complete(entry.event.event_id, status: status, retry: retry, data: result, now: now, backoff: backoff)
      backoff = state.retryAt > now ? min(3600, backoff * 2) : 5
      guard persist() else { return }
    }
  }
}

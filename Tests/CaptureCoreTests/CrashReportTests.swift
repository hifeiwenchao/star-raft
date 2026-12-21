import XCTest
@testable import CaptureCore

final class CrashReportTests: XCTestCase {
  let time = 1735689600
  let installation = UUID().uuidString.lowercased()
  private var sample: Data {
    Data("""
    {"app_version":"1.0.0","bundleID":"com.feiwenchao.star-raft","bug_type":"309","incident_id":"550e8400-e29b-41d4-a716-446655440000"}
    {"procName":"StarRaft","captureTime":"2025-01-01 08:00:00.1234 +0800","procPath":"/Users/private","exception":{"type":"EXC_BREAKPOINT","signal":"SIGTRAP","message":"Cookie: secret"},"usedImages":[{"name":"StarRaft"},{"name":"private"}],"threads":[{"triggered":true,"frames":[{"imageIndex":0,"imageOffset":42,"symbol":"secret"},{"imageIndex":1,"imageOffset":5}]}]}
    """.utf8)
  }
  private func event() throws -> CrashEvent {
    try XCTUnwrap(CrashEvent.parseIPS(sample, installation: installation, since: 0, now: time)).1
  }
  func testNativeReport() throws {
    let value = try event()
    XCTAssertEqual(value.exception.stack_trace, "StarRaft+0x2a")
    XCTAssertEqual(value.timestamp, time)
    XCTAssertEqual(value.version, "1.0.0")
    XCTAssertEqual(value.level, "fatal")
    XCTAssertEqual(value.installation_id, installation)
    let request = try CrashQueue.request(value)
    XCTAssertEqual(request.url?.absoluteString, "https://api.feiwenchao.com/api/telemetry/v1/crash")
    XCTAssertEqual(request.timeoutInterval, 10)
    XCTAssertEqual(request.httpMethod, "POST")
    XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
    let text = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
    for word in ["private", "secret", "Cookie", "Users", "\"event\""] { XCTAssertFalse(text.contains(word)) }
  }
  func testReportingWindowAndScope() {
    XCTAssertNil(CrashEvent.parseIPS(sample, installation: installation, since: Double(time+1), now: time))
    XCTAssertNil(CrashEvent.parseIPS(sample, installation: installation, since: 0, now: time+604801))
    XCTAssertNil(CrashEvent.parseIPS(sample, installation: installation, since: 0, now: time-301))
    for (word, replacement) in [("com.feiwenchao.star-raft", "other"), ("SIGTRAP", "SIGKILL"), ("StarRaft", "Other")] {
      let wrong = String(decoding: sample, as: UTF8.self).replacingOccurrences(of: word, with: replacement)
      XCTAssertNil(CrashEvent.parseIPS(Data(wrong.utf8), installation: installation, since: 0, now: time))
    }
  }
  func testPersistedRetryAndAcknowledgment() throws {
    var queue = CrashQueue(since: 1)
    let value = try event(), id = UUID()
    queue.add(value, incident: id)
    queue.add(value, incident: id)
    XCTAssertEqual(queue.entries.count, 1)
    queue.complete(value.event_id, status: 429, retry: "120", data: Data(), now: time, backoff: 5)
    XCTAssertGreaterThanOrEqual(queue.retryAt, time + 120)
    queue = try JSONDecoder().decode(CrashQueue.self, from: JSONEncoder().encode(queue))
    XCTAssertEqual(try CrashQueue.request(queue.entries[0].event).httpBody, try CrashQueue.request(value).httpBody)
    queue.complete(value.event_id, status: 503, retry: nil, data: Data(), now: time+120, backoff: 10)
    XCTAssertFalse(queue.entries[0].rejected)
    queue.complete(value.event_id, status: 200, retry: nil, data: Data(#"{"code":0,"message":"ok","data":null}"#.utf8), now: time+140, backoff: 5)
    XCTAssertTrue(queue.entries.isEmpty)
    queue.add(value, incident: id)
    XCTAssertTrue(queue.entries.isEmpty)
  }
  func testBoundedAndTerminal() throws {
    var queue = CrashQueue(since: 1)
    for _ in 0..<23 { queue.add(try event()) }
    XCTAssertEqual(queue.entries.count, 20)
    for (i, status) in [200, 400, 403, 413, 415, 422].enumerated() {
      queue.complete(queue.entries[i].event.event_id, status: status, retry: nil, data: Data(#"{"code":0}"#.utf8), now: time, backoff: 5)
      XCTAssertTrue(queue.entries[i].rejected)
    }
    queue.prune(time + 604801)
    XCTAssertTrue(queue.entries.isEmpty)
  }
  func testUnexpectedOutboxValuesAreNotSent() throws {
    let data = try JSONEncoder().encode(event())
    let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    for key in ["message", "stack_trace", "type", "signal", "code", "context"] {
      var damaged = fields
      let section = key == "context" ? "context" : "exception"
      var values = try XCTUnwrap(fields[section] as? [String: String])
      values[key] = "/Users/private-value"
      damaged[section] = values
      let value = try JSONDecoder().decode(CrashEvent.self, from: JSONSerialization.data(withJSONObject: damaged))
      XCTAssertThrowsError(try CrashQueue.request(value))
    }
  }

  @MainActor func testReenablingCannotRestoreQueueFromPreviousGrant() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("telemetry/crashes.json")
    let reporter = CrashReporter(directory: dir)
    try reporter.setEnabled(true)
    reporter.engineExited(-1, version: "1.0.0")
    let previous = try Data(contentsOf: file)
    try reporter.setEnabled(false)
    try reporter.setEnabled(true)
    try previous.write(to: file)
    let restarted = CrashReporter(directory: dir)
    restarted.launch()
    defer { restarted.stop() }
    XCTAssertTrue(restarted.enabled)
    restarted.engineExited(2, version: "1.0.1")
    let events = try JSONDecoder().decode(CrashQueue.self, from: Data(contentsOf: file)).entries
    XCTAssertEqual(events.map { $0.event.exception.code }, ["2"])
    try restarted.setEnabled(false)
  }
  @MainActor func testSeparateConsentAndPersistentOptOut() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let reporter = CrashReporter(directory: dir)
    let file = dir.appendingPathComponent("telemetry/crashes.json")
    let start = Date().timeIntervalSince1970
    reporter.launch()
    XCTAssertFalse(reporter.enabled)
    XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("telemetry").path))
    try reporter.setEnabled(true)
    XCTAssertTrue(reporter.enabled)
    let initial = try JSONDecoder().decode(CrashQueue.self, from: Data(contentsOf: file))
    XCTAssertGreaterThanOrEqual(initial.since, start)
    XCTAssertTrue(initial.entries.isEmpty)
    reporter.engineExited(1, version: "1.0.0")
    let state = try JSONDecoder().decode(CrashQueue.self, from: Data(contentsOf: file))
    let installation = try StartupReport(directory: dir).installation()
    XCTAssertEqual(state.entries.first?.event.installation_id, installation)
    try reporter.setEnabled(false)
    XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))

    let next = CrashReporter(directory: dir)
    next.launch()
    XCTAssertFalse(next.enabled)
    next.engineExited(2, version: "1.0.0")
    XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    XCTAssertEqual(try StartupReport(directory: dir).installation(), installation)

    let resume = Date().timeIntervalSince1970
    try next.setEnabled(true)
    let resumed = try JSONDecoder().decode(CrashQueue.self, from: Data(contentsOf: file))
    XCTAssertGreaterThanOrEqual(resumed.since, resume)
    XCTAssertTrue(resumed.entries.isEmpty)
    let restarted = CrashReporter(directory: dir)
    restarted.launch()
    XCTAssertTrue(restarted.enabled)
    try restarted.setEnabled(false)
  }

  @MainActor func testOptOutClearsQueueLeftByInterruptedShutdown() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("telemetry/crashes.json")
    let reporter = CrashReporter(directory: dir)
    reporter.launch()
    try reporter.setEnabled(true)
    reporter.engineExited(1, version: "1.0.2")
    let queued = try Data(contentsOf: file)
    try reporter.setEnabled(false)
    // Simulate quitting after saving the preference but before removing the outbox.
    try queued.write(to: file)
    let next = CrashReporter(directory: dir)
    next.launch()
    XCTAssertFalse(next.enabled)
    XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    try next.setEnabled(true)
    let resumed = try JSONDecoder().decode(CrashQueue.self, from: Data(contentsOf: file))
    XCTAssertTrue(resumed.entries.isEmpty)
  }

  @MainActor func testLegacyAutomaticQueueDoesNotAuthorizeUpload() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let installation = try StartupReport(directory: dir).installation()
    let file = dir.appendingPathComponent("telemetry/crashes.json")
    let now = Int(Date().timeIntervalSince1970)
    var old = CrashQueue(since: Double(now - 30))
    old.add(CrashEvent(installation: installation, version: "1.0.2", at: now,
      exception: .init(type: "EngineExit", message: "Capture engine exited unexpectedly", code: "1"), fatal: false))
    try JSONEncoder().encode(old).write(to: file)
    let reporter = CrashReporter(directory: dir)
    reporter.launch()
    XCTAssertFalse(reporter.enabled)
    XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    if reporter.enabled { try reporter.setEnabled(false) }
    try reporter.setEnabled(true)
    XCTAssertTrue(try JSONDecoder().decode(CrashQueue.self, from: Data(contentsOf: file)).entries.isEmpty)
    XCTAssertEqual(try StartupReport(directory: dir).installation(), installation)
  }
}

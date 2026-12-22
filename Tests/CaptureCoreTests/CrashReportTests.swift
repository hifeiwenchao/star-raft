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
    queue.complete(value.event_id, status: 200, retry: nil, data: Data(#"{"code":0}"#.utf8), now: time+140, backoff: 5)
    XCTAssertTrue(queue.entries.isEmpty)
    queue.add(value, incident: id)
    XCTAssertTrue(queue.entries.isEmpty)
  }
  func testBoundedAndTerminal() throws {
    var queue = CrashQueue(since: 1)
    for _ in 0..<23 { queue.add(try event()) }
    XCTAssertEqual(queue.entries.count, 20)
    for (i, status) in [200, 400, 403, 413, 415, 422].enumerated() {
      queue.complete(queue.entries[i].event.event_id, status: status, retry: nil, data: Data(#"{"code":false}"#.utf8), now: time, backoff: 5)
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

  private func temporaryDirectory() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
    return dir
  }

  private func queue(_ dir: URL) throws -> CrashQueue {
    try JSONDecoder().decode(CrashQueue.self, from: Data(contentsOf: dir.appendingPathComponent("telemetry/crashes.json")))
  }

  @MainActor func testPromptOnlyForPendingReportsAndManualOptInReplaysNewReports() async throws {
    let dir = try temporaryDirectory()
    var sent = [Data]()
    func reporter() -> CrashReporter {
      CrashReporter(directory: dir, clock: { Double(self.time) + 10 }, send: { request in
        sent.append(try XCTUnwrap(request.httpBody))
        return (200, nil, Data(#"{"code":0,"message":"saved"}"#.utf8))
      })
    }
    let fresh = reporter()
    var prompt = await fresh.launch(diagnostics: dir)
    XCTAssertFalse(prompt)
    fresh.engineExited(-1, version: "1.0.0")
    XCTAssertEqual(try queue(dir).entries.count, 1)
    XCTAssertTrue(sent.isEmpty)
    try sample.write(to: dir.appendingPathComponent("StarRaft-001.ips"))
    let next = reporter()
    prompt = await next.launch(diagnostics: dir)
    XCTAssertTrue(prompt)
    XCTAssertEqual(try queue(dir).entries.count, 2)
    prompt = await next.launch(diagnostics: dir)
    XCTAssertFalse(prompt)
    XCTAssertTrue(sent.isEmpty)
    try next.setEnabled(false)
    XCTAssertTrue(try queue(dir).entries.isEmpty)
    next.engineExited(2, version: "1.0.1")
    let saved = try XCTUnwrap(queue(dir).entries.first?.event)
    let during = reporter()
    prompt = await during.launch(diagnostics: dir)
    XCTAssertFalse(prompt)
    XCTAssertFalse(during.enabled)
    XCTAssertEqual(try queue(dir).entries.count, 1)
    XCTAssertTrue(sent.isEmpty)
    try during.setEnabled(true)
    await during.worker?.value
    XCTAssertEqual(sent, [try XCTUnwrap(CrashQueue.request(saved).httpBody)])
    let restarted = reporter()
    prompt = await restarted.launch(diagnostics: dir)
    XCTAssertFalse(prompt)
    XCTAssertTrue(restarted.enabled)
    XCTAssertTrue(try queue(dir).entries.isEmpty)
    XCTAssertEqual(sent.count, 1)
  }

  @MainActor func testRejectionCooldownAndExpiredOnly() async throws {
    let dir = try temporaryDirectory()
    var now = Double(time)
    func reporter() -> CrashReporter {
      CrashReporter(directory: dir, clock: { now }, send: { _ in
        XCTFail("冷却期结束不等于允许")
        return (200, nil, Data())
      })
    }
    let first = reporter()
    try first.setEnabled(false)
    first.engineExited(1, version: "1.0.0")
    now += 30 * 86400
    let expired = reporter()
    var prompt = await expired.launch(diagnostics: dir)
    XCTAssertFalse(prompt)
    XCTAssertTrue(try queue(dir).entries.isEmpty)
    expired.engineExited(2, version: "1.0.1")
    let due = reporter()
    prompt = await due.launch(diagnostics: dir)
    XCTAssertTrue(prompt)
    XCTAssertFalse(due.enabled)
    try due.setEnabled(false)
    now += 30 * 86400 - 1
    due.engineExited(3, version: "1.0.1")
    prompt = await reporter().launch(diagnostics: dir)
    XCTAssertFalse(prompt)
    now += 1
    prompt = await reporter().launch(diagnostics: dir)
    XCTAssertTrue(prompt)
  }

  @MainActor func testOldGrantCannotReplayAfterRejectionOrInstallationChange() async throws {
    let dir = try temporaryDirectory()
    let file = dir.appendingPathComponent("telemetry/crashes.json")
    func reporter() -> CrashReporter {
      CrashReporter(directory: dir, send: { _ in
        XCTFail("旧安装或已撤销的授权不应再发送")
        return (200, nil, Data())
      })
    }
    let first = reporter()
    try first.setEnabled(true)
    first.engineExited(1, version: "1.0.2")
    let queued = try Data(contentsOf: file)
    try first.setEnabled(false)
    // Simulate quitting after committing the refusal and before clearing the queue.
    try queued.write(to: file)
    let next = reporter()
    var prompt = await next.launch(diagnostics: dir)
    XCTAssertFalse(prompt)
    XCTAssertFalse(next.enabled)
    XCTAssertTrue(try queue(dir).entries.isEmpty)
    try next.setEnabled(true)
    try queued.write(to: file)
    let resumed = reporter()
    prompt = await resumed.launch(diagnostics: dir)
    XCTAssertTrue(resumed.enabled)
    XCTAssertFalse(prompt)
    XCTAssertTrue(try queue(dir).entries.isEmpty)
    resumed.engineExited(2, version: "1.0.2")
    try Data(UUID().uuidString.lowercased().utf8).write(to: dir.appendingPathComponent("telemetry/installation-v2"))
    let other = reporter()
    prompt = await other.launch(diagnostics: dir)
    XCTAssertFalse(prompt)
    XCTAssertFalse(other.enabled)
    XCTAssertTrue(try queue(dir).entries.isEmpty)
    other.engineExited(3, version: "1.0.2")
    prompt = await reporter().launch(diagnostics: dir)
    XCTAssertTrue(prompt)
  }

  @MainActor func testLegacyQueueRequiresMatchingExplicitConsent() async throws {
    for allow in [false, true] {
      let dir = try temporaryDirectory()
      let installation = try StartupReport(directory: dir).installation()
      let file = dir.appendingPathComponent("telemetry/crashes.json")
      let now = Int(Date().timeIntervalSince1970)
      let token = UUID()
      var old = CrashQueue(since: Double(now - 30), grant: allow ? token : nil)
      old.add(CrashEvent(installation: installation, version: "1.0.2", at: now,
        exception: .init(type: "EngineExit", message: "Capture engine exited unexpectedly", code: "1"), fatal: false))
      try JSONEncoder().encode(old).write(to: file)
      if allow { try Data(token.uuidString.utf8).write(to: dir.appendingPathComponent("telemetry/crashes.enabled")) }
      var sent = 0
      let reporter = CrashReporter(directory: dir, send: { _ in
        sent += 1
        return (200, nil, Data(#"{"code":0}"#.utf8))
      })
      let prompt = await reporter.launch(diagnostics: dir)
      await reporter.worker?.value
      XCTAssertFalse(prompt)
      XCTAssertEqual(reporter.enabled, allow)
      XCTAssertEqual(sent, allow ? 1 : 0)
      XCTAssertTrue(try queue(dir).entries.isEmpty)
    }
  }
}

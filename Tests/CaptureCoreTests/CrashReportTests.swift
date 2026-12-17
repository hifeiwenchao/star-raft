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
    XCTAssertEqual(request.url?.absoluteString, "https://www.feiwenchao.com/api/telemetry/v1/crash")
    XCTAssertEqual(request.httpMethod, "POST")
    XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
    let text = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
    for word in ["private", "secret", "Cookie", "Users", "\"event\""] { XCTAssertFalse(text.contains(word)) }
  }
  func testConsentWindowAndScope() {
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
  @MainActor func testDisableClearsQueue() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let reporter = CrashReporter(directory: dir)
    let file = dir.appendingPathComponent("telemetry/crashes.json")
    reporter.engineExited(1, version: "1.0.0")
    XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    try reporter.setEnabled(true)
    reporter.engineExited(1, version: "1.0.0")
    let state = try JSONDecoder().decode(CrashQueue.self, from: Data(contentsOf: file))
    XCTAssertEqual(state.entries.first?.event.installation_id, try StartupReport(directory: dir).installation())
    try reporter.setEnabled(false)
    XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
  }
}

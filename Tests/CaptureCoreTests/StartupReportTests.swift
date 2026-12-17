import XCTest
@testable import CaptureCore

final class StartupReportTests: XCTestCase {
  func makeReport() -> StartupReport {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    addTeardownBlock { try? FileManager.default.removeItem(at: root) }
    return StartupReport(directory: root)
  }

  func testConcurrentIdentity() async throws {
    let report = makeReport()
    var ids = Set<String>()
    try await withThrowingTaskGroup(of: String.self) { group in
      for _ in 0..<16 { group.addTask { try report.installation() } }
      for try await id in group { ids.insert(id) }
    }
    XCTAssertEqual(ids.count, 1)
  }

  func testLegacyOptOutAndFreshInstall() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let report = StartupReport(directory: root)
    XCTAssertTrue(report.enabled)
    let id = try report.installation()
    XCTAssertTrue(StartupReport(directory: root).enabled)
    let folder = root.appendingPathComponent("telemetry")
    try FileManager.default.moveItem(at: folder.appendingPathComponent("installation-v2"), to: folder.appendingPathComponent("installation"))
    XCTAssertFalse(report.enabled)
    try report.configure(true)
    XCTAssertTrue(report.enabled)
    XCTAssertEqual(try report.installation(), id)
  }

  func testConsentAndRetry() async throws {
    let report = makeReport()
    try report.configure(false)
    XCTAssertFalse(report.enabled)
    var requests = [URLRequest]()
    var delays = [Double]()
    func run() async -> Bool {
      await report.report(version: "1.0.0", send: { request in
        requests.append(request)
        if requests.count == 1 { return (429, "60", Data()) }
        if requests.count == 2 { throw URLError(.timedOut) }
        return (200, nil, Data(#"{"code":0}"#.utf8))
      }, sleep: { delays.append($0) })
    }
    let disabled = await run()
    XCTAssertFalse(disabled)
    XCTAssertTrue(requests.isEmpty)
    try report.configure(true)
    let accepted = await run()
    XCTAssertTrue(accepted)
    XCTAssertEqual(requests.count, 3)
    XCTAssertEqual(delays.map(Int.init), [60, 30])
    XCTAssertEqual(Set(requests.compactMap(\.httpBody)).count, 1)
    let first = try XCTUnwrap(requests.first)
    XCTAssertEqual(first.url?.absoluteString, "https://www.feiwenchao.com/api/telemetry/v1/report")
    XCTAssertEqual(first.httpMethod, "POST")
    func fields(_ request: URLRequest) throws -> [String: String] {
      try JSONDecoder().decode([String: String].self, from: XCTUnwrap(request.httpBody))
    }
    let a = try fields(first)
    XCTAssertEqual(Set(a.keys), ["app_id", "event", "version", "os", "installation_id", "event_id"])
    XCTAssertEqual(a["app_id"], "star-raft")
    XCTAssertEqual(a["event"], "startup")
    _ = await run()
    let b = try fields(XCTUnwrap(requests.last))
    XCTAssertEqual(a["installation_id"], b["installation_id"])
    XCTAssertNotEqual(a["event_id"], b["event_id"])
    try report.configure(false)
    _ = await run()
    XCTAssertEqual(requests.count, 4)
  }

  func testPermanentFailuresAndRevocation() async throws {
    let report = makeReport()
    try report.configure(true)
    for status in [200, 302, 403, 404, 422, 429, 503] {
      var calls = 0
      let ok = await report.report(version: "1.0.0", send: { _ in
        calls += 1
        return (status, status == 429 ? "86400" : nil, Data(#"{"code":1}"#.utf8))
      }, sleep: { _ in try report.configure(false) })
      XCTAssertFalse(ok)
      XCTAssertEqual(calls, 1)
    }
    XCTAssertFalse(report.enabled)
  }
}

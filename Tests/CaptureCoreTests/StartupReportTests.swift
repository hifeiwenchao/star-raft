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

  func testNewInstallAndLegacyFlagsReportAutomatically() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let report = StartupReport(directory: root)
    let folder = root.appendingPathComponent("telemetry")
    for flag in [nil, "no", "yes"] as [String?] {
      if let flag {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(flag.utf8).write(to: folder.appendingPathComponent("enabled"))
      }
      let sent = await report.report(version: "1.0.0", send: { _ in
        return (200, nil, Data(#"{"code":0}"#.utf8))
      }, sleep: { _ in XCTFail() })
      XCTAssertTrue(sent)
      XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("installation-v2").path))
    }
  }

  func testLegacyInstallation() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let report = StartupReport(directory: root)
    let id = try report.installation()
    let folder = root.appendingPathComponent("telemetry")
    try FileManager.default.moveItem(at: folder.appendingPathComponent("installation-v2"), to: folder.appendingPathComponent("installation"))
    try Data("no".utf8).write(to: folder.appendingPathComponent("enabled"))
    let accepted = await report.report(version: "1.0.0", send: { request in
      let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
      XCTAssertEqual(fields["installation_id"] as? String, id)
      return (200, nil, Data(#"{"code":0}"#.utf8))
    }, sleep: { _ in XCTFail() })
    XCTAssertTrue(accepted)
  }

  func testIdentityAndRetry() async throws {
    let report = makeReport()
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
    let accepted = await run()
    XCTAssertTrue(accepted)
    XCTAssertEqual(requests.count, 3)
    XCTAssertEqual(delays.map(Int.init), [60, 30])
    XCTAssertEqual(Set(requests.compactMap(\.httpBody)).count, 1)
    let first = try XCTUnwrap(requests.first)
    XCTAssertEqual(first.url?.absoluteString, "https://api.feiwenchao.com/api/telemetry/v1/report")
    XCTAssertEqual(first.httpMethod, "POST")
    XCTAssertEqual(first.value(forHTTPHeaderField: "Content-Type"), "application/json")
    XCTAssertEqual(first.timeoutInterval, 2)
    XCTAssertLessThanOrEqual(try XCTUnwrap(first.httpBody).count, 4096)
    func fields(_ request: URLRequest) throws -> [String: String] {
      var object = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
      let timestamp = try XCTUnwrap(object.removeValue(forKey: "timestamp") as? Int)
      XCTAssertEqual(Double(timestamp), Date().timeIntervalSince1970, accuracy: 3)
      return try XCTUnwrap(object as? [String: String])
    }
    let a = try fields(first)
    XCTAssertEqual(Set(a.keys), ["app_id", "event", "version", "os", "installation_id", "event_id"])
    XCTAssertEqual(a["app_id"], "star-raft")
    XCTAssertEqual(a["event"], "startup")
    _ = await run()
    let b = try fields(XCTUnwrap(requests.last))
    XCTAssertEqual(a["installation_id"], b["installation_id"])
    XCTAssertNotEqual(a["event_id"], b["event_id"])
    XCTAssertEqual(requests.count, 4)
  }

  func testPermanentFailuresAndCancellation() async throws {
    let report = makeReport()
    for status in [200, 302, 403, 404, 422, 429, 503] {
      var calls = 0
      let ok = await report.report(version: "1.0.0", send: { _ in
        calls += 1
        return (status, status == 429 ? "86400" : nil, Data(#"{"code":1}"#.utf8))
      }, sleep: { _ in throw CancellationError() })
      XCTAssertFalse(ok)
      XCTAssertEqual(calls, 1)
    }
  }

  @MainActor func testIndependentOfCrashDecisionsAndMalformedRetryAfter() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let report = StartupReport(directory: root)
    let crashes = CrashReporter(directory: root)
    try crashes.setEnabled(false)
    var sent = 0, delays: [Int] = []
    let success = await report.report(version: "1.2.3", send: { _ in
      sent += 1
      if sent == 1 { return (429, "unknown", Data()) }
      if sent == 2 { return (503, "NaN", Data()) }
      return (200, nil, Data(#"{"code":0}"#.utf8))
    }, sleep: { delays.append(Int($0)) })
    XCTAssertTrue(success)
    XCTAssertEqual(delays, [5, 30])
    XCTAssertFalse(crashes.enabled)
    let file = root.appendingPathComponent("telemetry/installation-v2")
    try Data("damaged".utf8).write(to: file)
    let invalid = await report.report(version: "1.2.3", send: { _ in
      XCTFail("安装 ID 损坏时应跳过发送")
      return (200, nil, Data())
    }, sleep: { _ in XCTFail() })
    XCTAssertFalse(invalid)
    XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "damaged")
  }
}

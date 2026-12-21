import Foundation
import XCTest
@testable import BangCapture
import CaptureCore

final class SessionRestoreTests: XCTestCase {
  @MainActor
  func testLargeSessionKeepsAllMessagesAndUsesOnlyTemporaryLimits() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let suite = "StarRaft-Session-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer {
      defaults.removePersistentDomain(forName: suite)
      try? FileManager.default.removeItem(at: root)
    }
    defaults.set(true, forKey: "sessionRecoveryEnabled")
    defaults.set(1, forKey: "proxyPort") // Keep this offline even if recovery fails.
    let payload = String(repeating: "/", count: SocketMessage.maximumBytes)
    let messages = (0..<60).map { i in
      SocketMessage(id: "\(i)", timestamp: Double(i + 1), fromClient: false, kind: "text",
        text: payload, byteCount: payload.utf8.count, truncated: false)
    }
    let rows = (0..<9).map { i in
      CaptureFlow(id: "\(i)", url: "https://example.test/ws", method: "GET", scheme: "https",
        host: "example.test", path: "/ws", port: 443, httpVersion: "HTTP/1.1", startedAt: 1, endedAt: nil,
        statusCode: 101, reason: nil, requestHeaders: [], responseHeaders: [], requestBody: nil,
        responseBody: nil, error: nil, webSocket: .init(state: "open"), socketMessages: messages)
    }
    let file = SessionRecoveryFile(directory: root.appendingPathComponent("Recovery"))
    try await file.save(rows, generation: 0)
    let store = AppStore(preferences: defaults, certificateDirectory: root)
    defer { store.shutdown() }
    store.startCaptureOnLaunch()
    let deadline = ContinuousClock.now + .seconds(10)
    while store.flows.isEmpty && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertEqual(store.flows.map(\.id), rows.map(\.id), store.recoveryStatus)
    for flow in store.flows {
      XCTAssertEqual(flow.webSocket?.state, "closed")
      XCTAssertEqual(flow.socketMessages?.map(\.id), messages.map(\.id))
      XCTAssertEqual(flow.socketDroppedMessages ?? 0, 0)
    }
    XCTAssertEqual(store.limits.total, 68)
    XCTAssertEqual(store.configuredLimits.total, 32)
    store.clear()
    XCTAssertEqual(store.limits.total, 32)
    let ready = await store.prepareToQuit()
    XCTAssertTrue(ready)
  }
}

import Foundation
import XCTest
@testable import BangCapture
import CaptureCore

final class CaptureStateTests: XCTestCase {
  func testPrivacyPanelOmitsDetailedTelemetryDisclosure() throws {
    let sourceURL = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .appendingPathComponent("Sources/BangCapture/App.swift")
    let source = try String(contentsOf: sourceURL, encoding: .utf8)
    XCTAssertFalse(source.contains("报告包括时间"))
    XCTAssertFalse(source.contains("星舟每次启动时自动发送"))
    XCTAssertFalse(source.contains("两项共用星舟"))
  }

  @MainActor
  func testAutomaticStartupIsIndependentOfCrashPrompt() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    var starts = 0
    let app = AppStore(certificateDirectory: folder, waitForUpdateHandoff: true)
    defer { app.shutdown() }
    app.startReporting(diagnostics: folder) { _ in starts += 1 }
    app.startReporting(diagnostics: folder) { _ in XCTFail("同一个主进程不能重复上报") }
    for _ in 0..<100 where starts == 0 { try await Task.sleep(for: .milliseconds(5)) }
    XCTAssertEqual(starts, 1)
    XCTAssertFalse(app.showCrashConsent)
    XCTAssertFalse(app.crashes.enabled)
    app.crashes.engineExited(1, version: "1.0.2")
    app.shutdown()
    let next = AppStore(certificateDirectory: folder, waitForUpdateHandoff: true)
    defer { next.shutdown() }
    next.startReporting(diagnostics: folder) { _ in starts += 1 }
    for _ in 0..<100 where !next.showCrashConsent { try await Task.sleep(for: .milliseconds(5)) }
    XCTAssertTrue(next.showCrashConsent)
    next.setCrashConsent(false)
    XCTAssertFalse(next.crashes.enabled)
    XCTAssertEqual(starts, 2)
  }

  private func row(_ id: String) -> CaptureFlow {
    CaptureFlow(id: id, url: "https://example.test/", method: "GET", scheme: "https",
      host: "example.test", path: "/", port: 443, httpVersion: "HTTP/2", startedAt: 1,
      endedAt: nil, statusCode: nil, reason: nil, requestHeaders: [], responseHeaders: [],
      requestBody: nil, responseBody: nil, error: nil)
  }

  func testCopyingAnOmittedUploadRejectsBothCurlTargetsButStillOffersURLs() throws {
    var source = row("copy")
    source.method = "POST"
    source.mappedURL = "https://example.test/mapped"
    source.requestBody = .init(text: "secret", base64: nil, byteCount: 6, truncated: false, mimeType: "text/plain")
    let data = try CaptureSessionCodec.data(for: [source], omitBodies: true)
    let omitted = try CaptureSessionCodec.flows(from: data)[0]
    XCTAssertThrowsError(try RequestCopyOption.curl.text(for: omitted))
    XCTAssertThrowsError(try RequestCopyOption.mappedCurl.text(for: omitted))
    XCTAssertEqual(try RequestCopyOption.url.text(for: omitted), source.url)
    XCTAssertEqual(try RequestCopyOption.mappedURL.text(for: omitted), source.mappedURL)
    XCTAssertTrue(try RequestCopyOption.curl.text(for: source).contains("--data-binary"))
  }

  @MainActor
  func testPausedTerminalsAndStoppedCaptureThroughEngineCallbacks() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let suite = "StarRaft-Capture-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    let engine = CaptureEngine()
    let store = AppStore(preferences: defaults, certificateDirectory: root, waitForUpdateHandoff: true,
      captureEngine: engine)
    defer {
      store.shutdown()
      defaults.removePersistentDomain(forName: suite)
      try? FileManager.default.removeItem(at: root)
    }
    let emit = try XCTUnwrap(engine.onEvent)
    let setState = try XCTUnwrap(engine.onState)
    var pending = row("http")
    emit(.init(type: "request", flow: pending))
    XCTAssertTrue(store.hasUnsavedSessionChanges)
    store.clear()
    emit(.init(type: "update", flow: pending))
    emit(.init(type: "response", flow: pending))
    emit(.init(type: "webSocketMessage", flowID: pending.id, socketMessage: .init(
      id: "orphan", timestamp: 2, fromClient: true, kind: "text", text: "test", byteCount: 4, truncated: false)))
    XCTAssertFalse(store.hasUnsavedSessionChanges)
    XCTAssertTrue(store.flows.isEmpty)

    pending.responseBody = .init(text: "part", base64: nil, byteCount: 4, truncated: true,
      mimeType: "text/plain", truncationReason: "streamInProgress")
    emit(.init(type: "request", flow: pending))
    emit(.init(type: "request", flow: row("error")))
    emit(.init(type: "request", flow: row("unfinished")))
    var socket = row("socket")
    socket.webSocket = .init(state: "open", subprotocol: "mqtt")
    emit(.init(type: "request", flow: socket))
    store.paused = true
    var done = pending
    done.endedAt = 3
    done.statusCode = 503
    done.reason = "secret"
    done.requestHeaders = [.init(name: "secret", value: "secret")]
    done.responseHeaders = done.requestHeaders
    done.responseBody?.text = "secret"
    emit(.init(type: "response", flow: done))
    done.id = "error"
    done.error = "secret"
    done.statusCode = nil
    emit(.init(type: "error", flow: done))
    done.id = "ignored"
    emit(.init(type: "request", flow: done))
    socket.webSocket = .init(state: "closed", closeCode: 1000, closeReason: "secret", endedAt: 4)
    emit(.init(type: "update", flow: socket))
    store.paused = false
    setState(.stopped)
    let document = try CaptureSessionCodec.data(for: store.flows)
    XCTAssertFalse(String(decoding: document, as: UTF8.self).contains("secret"))
    let reopened = try CaptureSessionCodec.flows(from: document)
    XCTAssertEqual(reopened.map(\.id), ["http", "error", "unfinished", "socket"])
    XCTAssertEqual(reopened[0].statusCode, 503)
    XCTAssertEqual(reopened[0].endedAt, 3)
    XCTAssertEqual(reopened[0].responseBody?.text, "part")
    XCTAssertEqual(reopened[0].responseBody?.truncationReason, "interruptedBody")
    XCTAssertEqual(reopened[0].captureEndReason, .paused)
    XCTAssertEqual(reopened[2].captureEndReason, .stopped)
    XCTAssertNil(reopened[2].endedAt)
    XCTAssertEqual(RequestVisualState(flow: reopened[2]), .interrupted)
    XCTAssertEqual(reopened[3].webSocket, .init(state: "closed", subprotocol: "mqtt", closeCode: 1000, endedAt: 4))
    XCTAssertEqual(reopened[3].durationText, "3000.0 ms")
    store.statusFilter = "失败"
    XCTAssertEqual(store.filteredFlows.map(\.id), ["http", "error"])
    store.statusFilter = "网络错误"
    XCTAssertEqual(store.filteredFlows.map(\.id), ["error"])
    store.statusFilter = "进行中"
    XCTAssertTrue(store.filteredFlows.isEmpty)
    store.clear()
    emit(.init(type: "request", flow: row("unexpected")))
    setState(.failed("failed"))
    XCTAssertEqual(store.flows.first?.captureEndReason, .failed)
  }
}

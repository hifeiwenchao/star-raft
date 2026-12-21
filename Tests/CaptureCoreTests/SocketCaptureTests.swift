import XCTest
@testable import CaptureCore

final class SocketCaptureTests: XCTestCase {
  func testFlowLimitPreservesOpenSocketBeforeOrdinaryRows() {
    let store = FlowStore(maxCount: 2)
    var socket = CaptureFlow.fixture(id: "live")
    socket.webSocket = .init(state: "open")
    store.apply(.init(type: "request", flow: socket))
    store.apply(.init(type: "request", flow: .fixture(id: "old-http")))
    store.apply(.init(type: "request", flow: .fixture(id: "new-http")))
    store.apply(.init(type: "webSocketMessage", flowID: "live", socketMessage: message("later")))
    XCTAssertEqual(store.flows.map(\.id), ["live", "new-http"])
    XCTAssertEqual(store.flows.first?.socketMessages?.map(\.id), ["later"])
  }

  func testAllOpenSocketLimitRemainsBoundedAndReportsEviction() {
    let store = FlowStore(maxCount: 1)
    for id in ["one", "two"] {
      var socket = CaptureFlow.fixture(id: id)
      socket.webSocket = .init(state: "open")
      store.apply(.init(type: "request", flow: socket))
    }
    XCTAssertEqual(store.flows.map(\.id), ["two"])
    XCTAssertEqual(store.evictedOpenSocketCount, 1)
    store.clear()
    XCTAssertEqual(store.evictedOpenSocketCount, 0)
  }

  func testClosedSocketsCanBeEvictedAndFullLiveStoreRejectsOrdinaryRow() {
    let store = FlowStore(maxCount: 2)
    var open = CaptureFlow.fixture(id: "open")
    open.webSocket = .init(state: "open")
    var closed = CaptureFlow.fixture(id: "closed")
    closed.webSocket = .init(state: "closed")
    closed.socketMessages = [message("saved")]
    store.apply(.init(type: "request", flow: open))
    store.apply(.init(type: "request", flow: closed))
    var second = open
    second.id = "second"
    store.apply(.init(type: "request", flow: second))
    XCTAssertEqual(store.flows.map(\.id), ["open", "second"])
    XCTAssertEqual(store.retainedSocketBytes, 0)
    store.apply(.init(type: "request", flow: .fixture(id: "http")))
    XCTAssertEqual(store.flows.map(\.id), ["open", "second"])
    XCTAssertEqual(store.evictedOpenSocketCount, 0)
    XCTAssertEqual(store.unretainedRequestCount, 1)
    store.clear()
    XCTAssertEqual(store.unretainedRequestCount, 0)
    let zero = FlowStore(maxCount: 0)
    zero.apply(.init(type: "request", flow: open))
    XCTAssertTrue(zero.flows.isEmpty)
    XCTAssertEqual(zero.evictedOpenSocketCount, 1)
  }
  private func message(_ id: String, _ text: String = "hello", time: Double = 1) -> SocketMessage {
    SocketMessage(id: id, timestamp: time, fromClient: true, kind: "text", text: text,
      byteCount: text.utf8.count, truncated: false)
  }
  func testExpandedSocketCapacityAndSessionBoundaries() throws {
    let store = FlowStore()
    store.apply(.init(type: "request", flow: .fixture(id: "live")))
    for i in 0...2000 {
      store.apply(.init(type: "webSocketMessage", flowID: "live", socketMessage: message(String(i))))
    }
    XCTAssertEqual(store.flows.first?.socketMessages?.count, 2000)
    XCTAssertEqual(store.droppedMessages, 1)
    var flow = CaptureFlow.fixture(id: "large")
    let binary = Data(repeating: 255, count: 131072)
    flow.socketMessages = [message("text", String(repeating: "x", count: 131072)),
      .init(id: "bytes", timestamp: 1, fromClient: true, kind: "binary", base64: binary.base64EncodedString(), byteCount: binary.count, truncated: false)]
    XCTAssertEqual(try CaptureSessionCodec.flows(from: CaptureSessionCodec.data(for: [flow])), [flow])
    flow.socketMessages?[1].base64 = (binary + Data([1])).base64EncodedString()
    XCTAssertThrowsError(try CaptureSessionCodec.data(for: [flow]))
  }

  func testRollingWindowLookupAndSavedSessionStayInSync() throws {
    let store = FlowStore(maxCount: 2, maxSocketMessages: 500)
    for id in ["evicted", "live", "other"] {
      store.apply(.init(type: "request", flow: .fixture(id: id)))
    }
    XCTAssertNil(store.flow(id: "evicted"))
    for i in 0..<100_000 {
      let frame = message(String(i), time: Double(i))
      store.apply(.init(type: "webSocketMessage", flowID: "live", socketMessage: frame))
    }
    let retained = try XCTUnwrap(store.flow(id: "live")?.socketMessages)
    XCTAssertEqual(retained.map(\.id), (99_500..<100_000).map(String.init))
    XCTAssertEqual(store.retainedSocketBytes, retained.reduce(0) { $0 + $1.retainedBytes })
    XCTAssertEqual(store.droppedMessages, 99_500)
    let saved = try CaptureSessionCodec.data(for: store.flows)
    XCTAssertTrue(store.clearSocketMessages(for: "live"))
    XCTAssertEqual(store.retainedSocketBytes, 0)
    let restored = try CaptureSessionCodec.flows(from: saved)
    XCTAssertEqual(restored.first?.socketMessages, retained)
    XCTAssertEqual(restored.first?.socketDroppedMessages, 99_500)
  }

  func testIncrementalMessagesSurviveFlowUpdatesAndClearDoesNotResurrect() {
    let store = FlowStore()
    var flow = CaptureFlow.fixture(id: "ws", statusCode: 101)
    flow.webSocket = WebSocketInfo(state: "open", subprotocol: "mqtt")
    store.apply(.init(type: "request", flow: flow))
    store.apply(.init(type: "webSocketMessage", flowID: "ws", socketMessage: message("m1")))
    store.apply(.init(type: "webSocketMessage", flowID: "ws", socketMessage: message("m1")))
    flow.webSocket = WebSocketInfo(state: "closed", closeCode: 1000, endedAt: 3)
    store.apply(.init(type: "update", flow: flow))
    XCTAssertEqual(store.flows[0].socketMessages?.map(\.id), ["m1"])
    XCTAssertEqual(store.flows[0].webSocket?.state, "closed")
    store.clear()
    store.apply(.init(type: "webSocketMessage", flowID: "ws", socketMessage: message("late")))
    XCTAssertTrue(store.flows.isEmpty)
    XCTAssertEqual(store.retainedSocketBytes, 0)
  }
  func testPerConnectionAndGlobalBudgetsEvictOldMessages() {
    let store = FlowStore(maxSocketMessages: 2, maxSocketBytesPerFlow: 10_000, maxRetainedSocketBytes: 10_000)
    store.apply(.init(type: "request", flow: .fixture(id: "ws")))
    for id in ["1", "2", "3"] {
      store.apply(.init(type: "webSocketMessage", flowID: "ws", socketMessage: message(id)))
    }
    XCTAssertEqual(store.flows[0].socketMessages?.map(\.id), ["2", "3"])
    XCTAssertEqual(store.flows[0].socketDroppedMessages, 1)
    let bounded = FlowStore(maxRetainedSocketBytes: 10)
    bounded.apply(.init(type: "request", flow: .fixture(id: "ws")))
    bounded.apply(.init(type: "webSocketMessage", flowID: "ws", socketMessage: message("large", String(repeating: "a", count: 100))))
    XCTAssertEqual(bounded.flows[0].socketMessages?.count, 0)
    XCTAssertEqual(bounded.flows[0].socketDroppedMessages, 1)
    XCTAssertLessThanOrEqual(bounded.retainedSocketBytes, 10)
  }
  func testClearSocketMessagesPreservesConnectionAndReclaimsItsBudget() {
    let previous = message("old"), other = message("two"), next = message("new")
    let store = FlowStore(maxSocketBytesPerFlow: next.retainedBytes,
      maxRetainedSocketBytes: other.retainedBytes + next.retainedBytes)
    var stale = CaptureFlow.fixture(id: "first", statusCode: 101)
    stale.webSocket = .init(state: "open", subprotocol: "mqtt")
    stale.socketMessages = [previous]
    stale.socketDroppedMessages = 3
    store.apply(.init(type: "request", flow: stale))
    var second = CaptureFlow.fixture(id: "second")
    second.socketMessages = [other]
    store.apply(.init(type: "request", flow: second))

    XCTAssertTrue(store.clearSocketMessages(for: "first"))
    XCTAssertFalse(store.clearSocketMessages(for: "first"))
    XCTAssertFalse(store.clearSocketMessages(for: "missing"))
    store.apply(.init(type: "update", flow: stale))
    XCTAssertEqual(store.flows[0].webSocket, stale.webSocket)
    XCTAssertEqual(store.flows[0].socketMessages, [])
    XCTAssertEqual(store.flows[0].socketDroppedMessages, 0)
    XCTAssertEqual(store.retainedSocketBytes, other.retainedBytes)
    store.apply(.init(type: "webSocketMessage", flowID: "first", socketMessage: next))
    XCTAssertEqual(store.flows[0].socketMessages, [next])
    XCTAssertEqual(store.flows[1], second)
    XCTAssertEqual(store.retainedSocketBytes, other.retainedBytes + next.retainedBytes)
  }
  func testSessionAndNavigationPreserveMetadataWithoutRetainingMessages() throws {
    var flow = CaptureFlow.fixture(id: "ws", statusCode: 101)
    flow.webSocket = WebSocketInfo(state: "open")
    flow.socketMessages = [message("m")]
    XCTAssertEqual(RequestVisualState(flow: flow), .receiving)
    XCTAssertEqual(try CaptureSessionCodec.flows(from: CaptureSessionCodec.data(for: [flow])), [flow])
    let treeFlow = try XCTUnwrap(FlowURLTree.nodes(for: [flow]).first?.children?.first?.flow)
    XCTAssertNil(treeFlow.socketMessages)
    flow.socketMessages?[0].timestamp = .infinity
    XCTAssertThrowsError(try CaptureSessionCodec.data(for: [flow]))
    flow.socketMessages = [.init(id: "m", timestamp: 1, fromClient: false, kind: "binary", base64: "invalid!", byteCount: 3, truncated: false)]
    XCTAssertThrowsError(try CaptureSessionCodec.data(for: [flow]))
  }
  func testLegacyFlowAndEventDecodeWithoutSocketFields() throws {
    let data = try JSONEncoder().encode(CaptureFlow.fixture())
    let flow = try JSONDecoder().decode(CaptureFlow.self, from: data)
    XCTAssertNil(flow.webSocket)
    XCTAssertNil(flow.socketMessages)
    let event = try JSONDecoder().decode(CaptureEvent.self, from: Data(#"{"type":"webSocketMessage","flowID":"ws","socketMessage":{"id":"m","timestamp":1,"fromClient":true,"kind":"text","text":"hi","byteCount":2,"truncated":false}}"#.utf8))
    XCTAssertEqual(event.socketMessage?.text, "hi")
  }
  func testStoppedOrRestoredSocketIsNoLongerLive() {
    var flow = CaptureFlow.fixture(id: "ws", statusCode: 101)
    flow.endedAt = nil
    flow.webSocket = WebSocketInfo(state: "open")
    for reason in [CaptureEndReason.stopped, .failed, .snapshot] {
      let store = FlowStore()
      XCTAssertTrue(store.apply(.init(type: "request", flow: flow)))
      XCTAssertTrue(store.finishCapture(reason: reason))
      XCTAssertFalse(store.finishCapture(reason: .stopped))
      let ended = store.flows[0]
      XCTAssertEqual(ended.webSocket?.state, "closed")
      XCTAssertNil(ended.webSocket?.endedAt)
      XCTAssertNil(ended.webSocket?.closeReason)
      XCTAssertNil(ended.webSocket?.closeCode)
      XCTAssertEqual(ended.captureEndReason, reason)
      XCTAssertEqual(RequestVisualState(flow: ended), .interrupted)
      XCTAssertEqual(ended.durationText, reason == .snapshot ? "离线快照" : "记录中断")
      XCTAssertTrue(FlowActions.filter([ended], query: "", method: "", status: "进行中", host: "").isEmpty)
    }
    flow.webSocket = WebSocketInfo(state: "closed", closeCode: 1000, endedAt: 5)
    XCTAssertEqual(flow.durationText, "4000.0 ms")
    flow.webSocket?.endedAt = nil
    XCTAssertEqual(flow.durationText, "耗时未知")
  }
  func testOnlyChangesToRetainedContentCountAsSessionEdits() {
    let store = FlowStore(maxCount: 1)
    var open = CaptureFlow.fixture(id: "ws")
    open.webSocket = WebSocketInfo(state: "open")
    XCTAssertTrue(store.apply(.init(type: "request", flow: open)))
    XCTAssertFalse(store.apply(.init(type: "update", flow: open)))
    XCTAssertFalse(store.apply(.init(type: "request", flow: .fixture(id: "unretained"))))
    XCTAssertEqual(store.unretainedRequestCount, 1)
    let event = CaptureEvent(type: "webSocketMessage", flowID: "ws", socketMessage: message("m1"))
    XCTAssertTrue(store.apply(event))
    XCTAssertFalse(store.apply(event))
    store.clear()
    XCTAssertFalse(store.apply(event))
    XCTAssertFalse(store.apply(.init(type: "update", flow: open)))
  }
  func testFullHARExtensionsAndRedactedHARDoesNotLeakSocketPayloads() throws {
    var flow = CaptureFlow.fixture(id: "ws", statusCode: 101)
    flow.webSocket = .init(state: "open", subprotocol: "mqtt", closeReason: "private-close")
    flow.socketMessages = [.init(id: "m", timestamp: 1, fromClient: true, kind: "text", text: "private-payload",
      byteCount: 15, truncated: false, mqtt: [.init(packetType: "PUBLISH", topic: "private-topic", payloadText: "private-body")])]
    let full = String(decoding: try HARExporter.data(for: [flow]), as: UTF8.self)
    XCTAssertTrue(full.contains("_starRaftSocketMessages"))
    XCTAssertTrue(full.contains("private-payload"))
    let redacted = String(decoding: try HARExporter.data(for: [flow], redactSensitive: true), as: UTF8.self)
    for secret in ["private-payload", "private-topic", "private-body", "private-close"] { XCTAssertFalse(redacted.contains(secret)) }
    XCTAssertEqual(FlowActions.filter([flow], query: "", method: "", status: "进行中", host: "").count, 1)
  }
  func testGlobalBudgetEvictsAcrossConnectionsAndFlowEvictionReclaimsBytes() {
    let sample = message("m", String(repeating: "a", count: 50))
    let store = FlowStore(maxCount: 2, maxRetainedSocketBytes: sample.retainedBytes + 5)
    for (index, id) in ["old", "new"].enumerated() {
      store.apply(.init(type: "request", flow: .fixture(id: id)))
      store.apply(.init(type: "webSocketMessage", flowID: id, socketMessage: message("m", String(repeating: "a", count: 50), time: Double(index))))
    }
    XCTAssertTrue(store.flows[0].socketMessages?.isEmpty == true)
    XCTAssertEqual(store.flows[0].socketDroppedMessages, 1)
    XCTAssertEqual(store.flows[1].socketMessages?.count, 1)
    store.apply(.init(type: "request", flow: .fixture(id: "third")))
    store.apply(.init(type: "request", flow: .fixture(id: "fourth")))
    XCTAssertEqual(store.retainedSocketBytes, 0)
  }

  func testSocketByteAccountingSurvivesImportUpdatesEvictionAndIDReuse() {
    let sample = message("sample")
    let store = FlowStore(maxCount: 1, maxSocketMessages: 2,
      maxSocketBytesPerFlow: sample.retainedBytes * 3,
      maxRetainedSocketBytes: sample.retainedBytes * 3)
    func checkBytes() {
      XCTAssertEqual(store.retainedSocketBytes,
        store.flows.flatMap { $0.socketMessages ?? [] }.reduce(0) { $0 + $1.retainedBytes })
    }
    var imported = CaptureFlow.fixture(id: "reused")
    imported.socketMessages = [sample]
    store.apply(.init(type: "request", flow: imported))
    checkBytes()
    // An incoming snapshot must not replace incrementally retained messages.
    imported.socketMessages = [message("ignored", String(repeating: "x", count: 1000))]
    store.apply(.init(type: "update", flow: imported))
    XCTAssertEqual(store.flows[0].socketMessages?.map(\.id), ["sample"])
    checkBytes()
    for id in ["second", "third", "fourth"] {
      store.apply(.init(type: "webSocketMessage", flowID: "reused", socketMessage: message(id)))
      checkBytes()
    }
    store.apply(.init(type: "request", flow: .fixture(id: "replacement")))
    checkBytes()
    store.apply(.init(type: "request", flow: .fixture(id: "reused")))
    // A snapshot can introduce messages when the previous flow had none.
    imported.socketMessages = [sample]
    store.apply(.init(type: "update", flow: imported))
    checkBytes()
    XCTAssertEqual(store.retainedSocketBytes, sample.retainedBytes)
    store.clear()
    store.apply(.init(type: "request", flow: .fixture(id: "reused")))
    store.apply(.init(type: "webSocketMessage", flowID: "reused", socketMessage: sample))
    checkBytes()
    XCTAssertEqual(store.retainedSocketBytes, sample.retainedBytes)
  }
}

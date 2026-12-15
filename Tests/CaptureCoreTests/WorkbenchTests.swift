import XCTest
@testable import CaptureCore

final class WorkbenchTests: XCTestCase {
  func testCombinedFilter() {
    var flow = CaptureFlow.fixture(id: "a", url: "https://api.example.com/status", statusCode: 403)
    flow.endedAt = flow.startedAt + 2
    flow.responseBody = CapturedBody(text: #"{"data":[{"id":"example"}]}"#, base64: nil, byteCount: 2048, truncated: false, mimeType: "application/json")
    XCTAssertTrue(CaptureQuery.predicate("method:GET status:>=400 duration:>1s size:>=2kb type:json body:EXAMPLE json:data.0.id -is:static")(flow))
    XCTAssertFalse(CaptureQuery.predicate("is:error -url:status")(flow))
    XCTAssertTrue(CaptureQuery.predicate("https://api.example.com")(flow))
    XCTAssertFalse(CaptureQuery.predicate("regex:[")(flow))
    XCTAssertEqual(CaptureQuery.field(#"{"a":"{\"b\":5}"}"#, path: "a.b"), "5")
  }

  func testBatchRemovalPreservesNewRequestsAndLiveSockets() {
    let store = FlowStore(maxCount: 3)
    var live = CaptureFlow.fixture(id: "live")
    live.webSocket = WebSocketInfo(state: "open")
    store.apply(.init(type: "request", flow: live))
    store.apply(.init(type: "request", flow: .fixture(id: "old")))
    store.apply(.init(type: "request", flow: .fixture(id: "new")))
    XCTAssertEqual(store.removeRequests(["old", "live"]), 1)
    store.apply(.init(type: "response", flow: .fixture(id: "new", statusCode: 201)))
    XCTAssertEqual(store.flows.map(\.id), ["live", "new"])
    XCTAssertEqual(store.flows.last?.statusCode, 201)
  }

  func testTopic() {
    XCTAssertTrue(CaptureQuery.matchesTopic("dev//status", filter: "dev/+/status"))
    XCTAssertTrue(CaptureQuery.matchesTopic("dev", filter: "dev/#"))
    XCTAssertFalse(CaptureQuery.matchesTopic("Dev/a", filter: "dev/+"))
    XCTAssertFalse(CaptureQuery.matchesTopic("$SYS/a", filter: "#"))
    XCTAssertFalse(CaptureQuery.matchesTopic("dev/a", filter: "dev/#/a"))
  }

  func testFavoritesSurviveAndPressureRemainsBounded() {
    let store = FlowStore(maxCount: 2)
    var mark = CaptureAnnotation()
    mark.isFavorite = true
    store.apply(.init(type: "request", flow: .fixture(id: "saved")))
    XCTAssertTrue(store.annotate("saved", with: mark))
    for i in 1...100 { store.apply(.init(type: "request", flow: .fixture(id: String(i)))) }
    XCTAssertEqual(store.flows.map(\.id), ["saved", "100"])
    XCTAssertEqual(store.evictions, 99)
  }

  func testSessionAndCustomComparison() async throws {
    var flow = CaptureFlow.fixture(id: "f")
    let messages = (0...600).map { n in
      SocketMessage(id: String(n), timestamp: 1, fromClient: false, kind: "binary", byteCount: 0, truncated: false,
        mqtt: [.init(packetType: "PUBLISH", topic: "a/\(n)", payloadText: "{\"n\":\(n)}")])
    }
    flow.socketMessages = messages
    let decoded = try CaptureSessionCodec.flows(from: CaptureSessionCodec.data(for: [flow]))
    XCTAssertEqual(decoded.first?.socketMessages?.count, 601)
    let result = try await MQTTComparison.compare(messages: messages, messageID: "600", packetIndex: 0, baseline: messages[1])
    XCTAssertEqual(result.comparison.differences.first?.before, "1")
    XCTAssertEqual(result.comparison.differences.first?.after, "600")
  }
}

extension WorkbenchTests {
  func testOptionalListener() throws {
    XCTAssertNil(try MQTTListener.mode(target: "", port: 11883, proxyPort: 8080))
    XCTAssertEqual(try MQTTListener.mode(target: "mqtts://example.org", port: 11883, proxyPort: 8080),
      "reverse:tls://example.org:8883@127.0.0.1:11883")
    for value in ["mqtt://localhost:11883", "mqtt://a:0", "mqtt://a:65536", "mqtt://user@host", "http://example.org", "mqtt://a/path"] {
      XCTAssertThrowsError(try MQTTListener.mode(target: value, port: 11883, proxyPort: 8080))
    }
    XCTAssertThrowsError(try MQTTListener.mode(target: "mqtt://host", port: 8080, proxyPort: 8080))
  }
}

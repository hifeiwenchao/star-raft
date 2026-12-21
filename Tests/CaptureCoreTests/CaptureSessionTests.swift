import Foundation
import XCTest
@testable import CaptureCore

final class CaptureSessionTests: XCTestCase {
  func testRoundTripPreservesBodiesMappingAndIncompleteState() throws {
    var flow = CaptureFlow.fixture(id: "session", statusCode: 200)
    flow.mappedURL = "http://localhost:8000/api"
    flow.endedAt = nil
    flow.responseBody = .init(text: nil, base64: "AP+A", byteCount: 3, truncated: true, mimeType: "application/octet-stream", truncationReason: "streamInProgress", wireByteCount: 3)
    XCTAssertEqual(try CaptureSessionCodec.flows(from: CaptureSessionCodec.data(for: [flow])), [flow])
  }
  func testRejectsUnknownVersionDuplicateIDsAndInvalidBody() throws {
    let flow = CaptureFlow.fixture()
    XCTAssertThrowsError(try CaptureSessionCodec.data(for: [flow, flow]))
    var invalid = flow
    invalid.responseBody = .init(text: nil, base64: "!invalid!", byteCount: 3, truncated: false, mimeType: "")
    XCTAssertThrowsError(try CaptureSessionCodec.data(for: [invalid]))
    let data = try CaptureSessionCodec.data(for: [flow])
    var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    object["version"] = 999
    XCTAssertThrowsError(try CaptureSessionCodec.flows(from: JSONSerialization.data(withJSONObject: object)))
    XCTAssertThrowsError(try CaptureSessionCodec.flows(from: Data("garbage".utf8)))
  }
  func testLargeDocumentStillEnforcesSingleConnectionBudget() {
    var flow = CaptureFlow.fixture()
    flow.webSocket = .init(state: "closed")
    let payload = String(repeating: "a", count: SocketMessage.maximumBytes)
    flow.socketMessages = (0..<129).map { index in
      SocketMessage(id: String(index), timestamp: 1, fromClient: false, kind: "text",
        text: payload, byteCount: payload.utf8.count, truncated: false)
    }
    XCTAssertThrowsError(try CaptureSessionCodec.data(for: [flow])) { error in
      XCTAssertTrue(error.localizedDescription.contains("16 MiB"))
    }
  }
  func testRejectsOutOfRangeMetadataAndRestoresStoreBudget() throws {
    var flow = CaptureFlow.fixture()
    flow.port = 0
    XCTAssertThrowsError(try CaptureSessionCodec.data(for: [flow]))
    flow.port = 443
    flow.startedAt = .infinity
    XCTAssertThrowsError(try CaptureSessionCodec.data(for: [flow]))
    flow.startedAt = 1
    flow.responseBody = .init(text: "123456", base64: nil, byteCount: 6, truncated: false, mimeType: "text/plain")
    let restored = try CaptureSessionCodec.flows(from: CaptureSessionCodec.data(for: [flow]))
    let store = FlowStore(maxRetainedBodyBytes: 3)
    restored.forEach { store.apply(.init(type: "request", flow: $0)) }
    XCTAssertNil(store.flows[0].responseBody?.text)
    XCTAssertEqual(store.flows[0].responseBody?.truncationReason, "retained-body-budget")
  }
}

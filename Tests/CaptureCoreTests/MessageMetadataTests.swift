import XCTest
@testable import CaptureCore

final class MessageMetadataTests: XCTestCase {
  func testMarkBudgetAndSession() throws {
    let store = FlowStore()
    var flow = CaptureFlow.fixture(id: "one")
    flow.socketMessages = [.init(id: "m", timestamp: 1, fromClient: false, kind: "binary", byteCount: 0, truncated: false)]
    store.apply(.init(type: "request", flow: flow))
    let original = store.retainedSocketBytes
    var mark = CaptureAnnotation()
    mark.isFavorite = true
    mark.note = "内容"
    XCTAssertTrue(store.markMessage("m", in: "one", with: mark))
    XCTAssertEqual(store.retainedSocketBytes, original + mark.note.utf8.count)
    let restored = try CaptureSessionCodec.flows(from: CaptureSessionCodec.data(for: store.flows))
    XCTAssertEqual(restored[0].socketMessages?[0].annotation, mark)
    XCTAssertTrue(store.clearSocketMessages(for: "one"))
    XCTAssertFalse(store.markMessage("m", in: "one", with: mark))
    XCTAssertEqual(store.retainedSocketBytes, 0)
  }

  func testReorderedArrays() {
    func body(_ s: String) -> CapturedBody { .init(text: s, base64: nil, byteCount: s.utf8.count, truncated: false, mimeType: "application/json") }
    let first = body(#"[{"id":1,"v":0},{"id":2,"v":3}]"#)
    let second = body(#"[{"id":2,"v":3},{"id":1,"v":1}]"#)
    let rows = CaptureComparison.comparePayloads(first, second, ignoring: []).differences
    XCTAssertEqual(rows.map(\.field), ["负载[id=1]/v"])
    let duplicate = body(#"[{"id":1,"v":0},{"id":1,"v":1}]"#)
    XCTAssertEqual(CaptureComparison.comparePayloads(first, duplicate, ignoring: []).differences.count, 2)
  }
}

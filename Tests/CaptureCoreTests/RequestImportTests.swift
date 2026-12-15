import XCTest
@testable import CaptureCore

final class RequestImportTests: XCTestCase {
  func testLiteralDraft() throws {
    let draft = try RequestDraft.curl(#"curl 'https://example.test/a?q=2&x=1' -H 'X-Test: demo' --data-raw '{"name":"a b"}'"#)
    XCTAssertEqual(draft.method, "POST")
    XCTAssertEqual(draft.headers.first?.value, "demo")
    XCTAssertEqual(draft.bodyBase64, Data(#"{"name":"a b"}"#.utf8).base64EncodedString())
    let flow = CaptureFlow.fixture(id: "a")
    XCTAssertEqual(try RequestDraft.curl(FlowActions.curlCommand(for: flow)).url, flow.url)
  }
  func testUnsupportedInput() {
    for text in ["curl", "curl https://example.org | cat", "curl https://example.org -d @local", "curl file:///tmp/a", "curl 'https://example.org", "curl https://example.org -K local"] {
      XCTAssertThrowsError(try RequestDraft.curl(text))
    }
  }
  func testJSONPath() {
    let text = #"{"data":[{"0":{"a~b":1}}]}"#
    XCTAssertEqual(JSONInspection.path(pointer: "/data/0/0/a~0b", from: text), #"$["data"][0]["0"]["a~b"]"#)
    XCTAssertNil(JSONInspection.path(pointer: "/data/1", from: text))
  }
}

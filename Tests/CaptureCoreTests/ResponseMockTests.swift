import Foundation
import XCTest
@testable import CaptureCore

final class ResponseMockTests: XCTestCase {
  private func flow(_ status: Int = 200) -> CaptureFlow {
    CaptureFlow(id: "mock", url: "https://app.test/path", method: "GET", scheme: "https",
      host: "app.test", path: "/path", port: 443, httpVersion: "HTTP/1.1",
      startedAt: 1, endedAt: 2, statusCode: status, reason: nil,
      requestHeaders: [], responseHeaders: [], requestBody: nil, responseBody: nil, error: nil)
  }

  func testCapturedTextRoundTripsLatin1AndPreservesMediaTypeParameters() throws {
    var value = flow(503)
    let type = #"text/plain; charset="ISO-8859-1"; format=flowed"#
    value.responseBody = .init(text: "café", base64: nil, byteCount: 4, truncated: false, mimeType: type)
    let mock = try XCTUnwrap(ResponseMockTemplate.captured(from: value))
    XCTAssertEqual(mock.statusCode, 503)
    XCTAssertEqual(mock.contentType, type)
    XCTAssertEqual(mock.data, Data([0x63, 0x61, 0x66, 0xE9]))
    value.responseBody?.text = "星舟"
    let fallback = try XCTUnwrap(ResponseMockTemplate.captured(from: value))
    XCTAssertEqual(fallback.data, Data("星舟".utf8))
    XCTAssertEqual(fallback.contentType, #"text/plain; charset="utf-8"; format=flowed"#)
  }

  func testEmptyResponsesAndLostBodyAreDistinguished() {
    var value = flow()
    XCTAssertNil(ResponseMockTemplate.captured(from: value))
    value.responseHeaders = [.init(name: "content-length", value: "0")]
    XCTAssertEqual(ResponseMockTemplate.captured(from: value)?.data, Data())
    value.responseBody = .init(text: nil, base64: nil, byteCount: 1, truncated: true, mimeType: "")
    XCTAssertNil(ResponseMockTemplate.captured(from: value))
    XCTAssertEqual(ResponseMockTemplate.captured(from: flow(204))?.data, Data())
    value = flow(200)
    value.method = "HEAD"
    XCTAssertEqual(ResponseMockTemplate.captured(from: value)?.data, Data())
  }

  func testBinaryAndIndependentScenarioPresets() throws {
    var value = flow()
    value.responseBody = .init(text: nil, base64: "/wA=", byteCount: 2, truncated: false, mimeType: "image/png")
    XCTAssertEqual(ResponseMockTemplate.captured(from: value)?.data, Data([255, 0]))
    XCTAssertEqual(ResponseMockTemplate.scenarios.map(\.statusCode), [200, 200, 500])
    XCTAssertEqual(try JSONSerialization.jsonObject(with: ResponseMockTemplate.scenarios[1].data) as? [String], [])
    for item in ResponseMockTemplate.scenarios { XCTAssertNoThrow(try JSONSerialization.jsonObject(with: item.data)) }
  }
}

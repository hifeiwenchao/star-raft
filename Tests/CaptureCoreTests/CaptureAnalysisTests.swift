import Foundation
import XCTest
@testable import CaptureCore

final class CaptureAnalysisTests: XCTestCase {
  private func flow(_ id: String) -> CaptureFlow {
    CaptureFlow(id: id, url: "https://example.com/api?order=1", method: "GET", scheme: "https",
      host: "example.com", path: "/api?order=1", port: 443, httpVersion: "HTTP/2", startedAt: 1,
      endedAt: 1.5, statusCode: 200, reason: nil, requestHeaders: [], responseHeaders: [],
      requestBody: nil, responseBody: nil, error: nil)
  }

  private func text(_ value: String, truncated: Bool = false) -> CapturedBody {
    CapturedBody(text: value, base64: nil, byteCount: value.utf8.count,
      truncated: truncated, mimeType: "text/plain")
  }

  func testSearchFindsBothDirectionsInRetainedTextButNotEncodedBinary() async {
    var first = flow("a"), second = flow("b")
    first.requestBody = text(String(repeating: "长", count: 10_000) + "Order-42")
    first.responseBody = text("order-42 ✅", truncated: true)
    second.responseBody = CapturedBody(text: nil, base64: Data("Order-42".utf8).base64EncodedString(),
      byteCount: 8, truncated: false, mimeType: "application/octet-stream")
    let hits = await CaptureAnalysis.search("ORDER-42", flows: [first, second])
    XCTAssertEqual(hits.map(\.id), ["a/request", "a/response"])
    XCTAssertTrue(hits[0].snippet.contains("Order-42"))
    XCTAssertLessThan(hits[0].snippet.count, 150)
  }

  func testComparisonHandlesRepeatedHeadersQueriesIgnoredNestedKeysAndJSONTypes() async {
    var a = flow("a"), b = flow("b")
    a.url += "&x"; b.url += "&x="
    a.responseHeaders = [.init(name: "X-Tags", value: "one"), .init(name: "X-Tags", value: "two")]
    b.responseHeaders = [.init(name: "x-tags", value: "one"), .init(name: "x-tags", value: "three")]
    a.responseBody = text(#"{"arr":[{"timestamp":1,"ok":true,"removed":null}]}"#)
    b.responseBody = text(#"{"arr":[{"timestamp":2,"ok":1,"added":"v"}]}"#)
    let result = await CaptureComparison.compare(a, b, ignoring: ["timestamp"])
    let rows = Dictionary(uniqueKeysWithValues: result.differences.map { ($0.field, $0) })
    XCTAssertEqual(rows["查询参数 / x"]?.after, "=")
    XCTAssertEqual(rows["响应头 / x-tags[1]"]?.before, "two")
    XCTAssertEqual(rows["响应正文/arr/0/ok"]?.before, "true")
    XCTAssertEqual(rows["响应正文/arr/0/ok"]?.after, "1")
    XCTAssertNil(rows["响应正文/arr/0/timestamp"])
    XCTAssertEqual(rows["响应正文/arr/0/removed"]?.before, "null")
    XCTAssertNil(rows["响应正文/arr/0/added"]?.before)
    XCTAssertFalse(result.limited)
  }

  func testComparisonHandlesMidTextInsertionWithoutReportingTrailingLines() async {
    var a = flow("a"), b = flow("b")
    a.requestBody = text("first\nlast"); b.requestBody = text("first\nmiddle\nlast", truncated: true)
    let result = await CaptureComparison.compare(a, b)
    XCTAssertEqual(result.differences.count, 1)
    XCTAssertEqual(result.differences.first?.after, "middle")
    XCTAssertTrue(result.incompleteBody)
  }

  func testStatisticsGroupByEffectiveTargetIgnoreQueryExcludeOpenDurationsAndClampSize() async throws {
    var quick = flow("ok"), failed = flow("bad"), socket = flow("ws"), pending = flow("pending")
    quick.mappedURL = "http://localhost:8000/api?token=abc"
    failed.mappedURL = "http://localhost:8000/api?token=def"
    failed.statusCode = 503
    failed.endedAt = 4
    socket.mappedURL = quick.mappedURL
    pending.mappedURL = quick.mappedURL
    pending.endedAt = nil
    socket.endedAt = 100
    socket.webSocket = WebSocketInfo(state: "closed")
    quick.responseBody = text("hi")
    failed.responseBody = CapturedBody(text: nil, base64: nil, byteCount: Int.max,
      truncated: true, mimeType: "image/png")
    let rows = await CaptureAnalysis.statistics([quick, failed, socket, pending], grouping: .endpoint)
    let row = try XCTUnwrap(rows.first)
    XCTAssertEqual(rows.count, 1)
    XCTAssertEqual(row.id, "GET http://localhost:8000/api")
    XCTAssertEqual(row.count, 4)
    XCTAssertEqual(row.failures, 1)
    XCTAssertEqual(row.averageDuration, 1.75)
    XCTAssertEqual(row.slowestFlowID, "bad")
    XCTAssertEqual(row.bodyBytes, .max)
  }
}

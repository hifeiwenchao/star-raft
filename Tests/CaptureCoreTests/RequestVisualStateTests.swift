import XCTest
@testable import CaptureCore

final class RequestVisualStateTests: XCTestCase {
  private func flow() -> CaptureFlow {
    CaptureFlow(id: "request", url: "https://example.test/", method: "GET", scheme: "https",
      host: "example.test", path: "/", port: 443, httpVersion: "HTTP/2", startedAt: 1,
      endedAt: nil, statusCode: nil, reason: nil, requestHeaders: [], responseHeaders: [],
      requestBody: nil, responseBody: nil, error: nil)
  }

  func testObservedBodyDistinguishesWaitingPartialAndEmptyResponses() {
    var request = flow()
    XCTAssertNil(request.observedResponseBytes)
    request.responseBody = CapturedBody(text: "", base64: nil, byteCount: 0, truncated: true, mimeType: "")
    XCTAssertNil(request.observedResponseBytes)
    request.responseBody?.byteCount = 12
    XCTAssertEqual(request.observedResponseBytes, 12)
    request.endedAt = 2
    request.responseBody?.byteCount = 0
    XCTAssertNil(request.observedResponseBytes)
    request.responseBody?.truncated = false
    XCTAssertEqual(request.observedResponseBytes, 0)
  }

  func testReceivingUntilResponseEnds() {
    var request = flow()
    XCTAssertEqual(RequestVisualState(flow: request), .receiving)
    request.statusCode = 200
    XCTAssertEqual(RequestVisualState(flow: request), .receiving)
    request.endedAt = 2
    XCTAssertEqual(RequestVisualState(flow: request), .complete)
  }

  func testFailureTakesPrecedenceOverReceivingAndSuccessfulCode() {
    var request = flow()
    request.statusCode = 404
    XCTAssertEqual(RequestVisualState(flow: request), .failed)
    request.statusCode = 200
    request.error = "connection closed"
    XCTAssertEqual(RequestVisualState(flow: request), .failed)
    request.endedAt = 2
    XCTAssertEqual(RequestVisualState(flow: request), .failed)
  }

  func testRedirectIsCompleteAndStateDescriptionsAreDistinct() {
    var request = flow()
    request.statusCode = 302
    request.endedAt = 2
    XCTAssertEqual(RequestVisualState(flow: request), .complete)
    XCTAssertEqual(Set([RequestVisualState.receiving.description,
      RequestVisualState.complete.description, RequestVisualState.failed.description]).count, 3)
  }
}

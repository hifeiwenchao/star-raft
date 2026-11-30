import Foundation
import XCTest
@testable import CaptureCore

final class BreakpointControlTests: XCTestCase {
  private func flow() -> CaptureFlow {
    CaptureFlow(id: "flow", url: "https://example.com/", method: "GET", scheme: "https", host: "example.com", path: "/", port: 443, httpVersion: "HTTP/1.1", startedAt: 1, endedAt: nil, statusCode: nil, reason: nil, requestHeaders: [], responseHeaders: [], requestBody: nil, responseBody: nil, error: nil)
  }

  func testPendingBreakpointRequiresKnownEventShape() throws {
    let id = UUID().uuidString
    for stage in ["request", "response"] {
      let pending = try XCTUnwrap(PendingBreakpoint(event: .init(type: "breakpoint", flow: flow(), breakpointID: id, breakpointStage: stage)))
      XCTAssertEqual(pending.id, id)
      XCTAssertEqual(pending.stage, stage)
      XCTAssertEqual(pending.flow.id, "flow")
    }
    for event in [
      CaptureEvent(type: "update", flow: flow(), breakpointID: id, breakpointStage: "request"),
      CaptureEvent(type: "breakpoint", flow: flow(), breakpointID: "../../outside", breakpointStage: "request"),
      CaptureEvent(type: "breakpoint", flow: flow(), breakpointID: id, breakpointStage: "headers"),
      CaptureEvent(type: "breakpoint", breakpointID: id, breakpointStage: "request"),
      CaptureEvent(type: "breakpoint", flow: flow(), breakpointStage: "request")
    ] { XCTAssertNil(PendingBreakpoint(event: event)) }
  }

  func testInvalidCommandCombinationsCannotBeWritten() {
    let request = RequestDraft(method: "GET", url: "https://example.com/")
    let response = ResponseDraft(statusCode: 200, headers: [], bodyBase64: nil)
    for command in [
      BreakpointCommand(action: "unknown"),
      BreakpointCommand(action: "abort", request: request),
      BreakpointCommand(action: "abort", response: response),
      BreakpointCommand(action: "continue", request: request, response: response),
      BreakpointCommand(action: "continue", request: RequestDraft(method: "GET\r\n", url: "https://example.com/")),
      BreakpointCommand(action: "continue", response: ResponseDraft(statusCode: 199, headers: [], bodyBase64: nil)),
      BreakpointCommand(action: "continue", response: ResponseDraft(statusCode: 200, headers: [.init(name: "X", value: "a\r\nb")], bodyBase64: nil)),
      BreakpointCommand(action: "continue", response: ResponseDraft(statusCode: 200, headers: [], bodyBase64: "invalid!"))
    ] {
      XCTAssertThrowsError(try command.validate())
      XCTAssertThrowsError(try command.data())
    }
    XCTAssertNoThrow(try BreakpointCommand(action: "abort").data())
    XCTAssertNoThrow(try BreakpointCommand(action: "continue").data())
  }

  func testCommandEncodingPreservesBinaryAndRepeatedHeaders() throws {
    let body = Data([0, 128, 255, 13, 10])
    let headers = [Header(name: "Set-Cookie", value: "a=1"), Header(name: "Set-Cookie", value: "b=2")]
    let response = ResponseDraft(statusCode: 418, headers: headers, bodyBase64: body.base64EncodedString())
    let command = try XCTUnwrap(JSONSerialization.jsonObject(with: BreakpointCommand(action: "continue", response: response).data()) as? [String: Any])
    XCTAssertEqual(command["action"] as? String, "continue")
    XCTAssertNil(command["request"])
    let encoded = try XCTUnwrap(command["response"] as? [String: Any])
    XCTAssertEqual(encoded["statusCode"] as? Int, 418)
    XCTAssertEqual((encoded["headers"] as? [[String: String]])?.map { $0["value"] }, ["a=1", "b=2"])
    XCTAssertEqual((encoded["bodyBase64"] as? String).flatMap { Data(base64Encoded: $0) }, body)
    let request = RequestDraft(method: "POST", url: "https://example.com/", headers: headers, bodyBase64: body.base64EncodedString())
    let requestCommand = try XCTUnwrap(JSONSerialization.jsonObject(with: BreakpointCommand(action: "continue", request: request).data()) as? [String: Any])
    XCTAssertNil(requestCommand["response"])
    let requestObject = try XCTUnwrap(requestCommand["request"] as? [String: Any])
    XCTAssertEqual(requestObject["bodyBase64"] as? String, body.base64EncodedString())
  }

  func testCommandRejectsEditsBeyondEngineLimits() {
    let oversized = Data(repeating: 1, count: 1024 * 1024 + 1).base64EncodedString()
    let tooManyHeaders = Array(repeating: Header(name: "X", value: "a"), count: 1001)
    for response in [
      ResponseDraft(statusCode: 200, headers: [], bodyBase64: oversized),
      ResponseDraft(statusCode: 200, headers: tooManyHeaders, bodyBase64: nil),
      ResponseDraft(statusCode: 200, headers: [.init(name: "X", value: "中文")], bodyBase64: nil)
    ] {
      let command = BreakpointCommand(action: "continue", response: response)
      XCTAssertThrowsError(try command.validate())
      XCTAssertThrowsError(try command.data())
    }
    for request in [
      RequestDraft(method: "POST", url: "https://example.com/", bodyBase64: oversized),
      RequestDraft(method: "GET", url: "https://example.com/", headers: tooManyHeaders),
      RequestDraft(method: "GET", url: "https://example.com/中文"),
      RequestDraft(method: "GET", url: "https://example.com/", headers: [.init(name: "X", value: "中文")])
    ] {
      let command = BreakpointCommand(action: "continue", request: request)
      XCTAssertThrowsError(try command.validate())
      XCTAssertThrowsError(try command.data())
    }
  }

  func testCommandValidationAcceptsMaximumBodyWithoutChangingIt() throws {
    let body = Data(repeating: 255, count: 1_048_576).base64EncodedString()
    for command in [
      BreakpointCommand(action: "continue", request: RequestDraft(method: "POST", url: "https://example.com/", bodyBase64: body)),
      BreakpointCommand(action: "continue", response: ResponseDraft(statusCode: 200, headers: [], bodyBase64: body))
    ] {
      XCTAssertNoThrow(try command.validate())
      XCTAssertEqual(command.request?.bodyBase64 ?? command.response?.bodyBase64, body)
    }
  }
}

import Foundation
import XCTest
@testable import CaptureCore

final class RequestDraftTests: XCTestCase {
  private func flow() -> CaptureFlow {
    CaptureFlow(id: "1", url: "https://example.com/api", method: "POST", scheme: "https", host: "example.com", path: "/api", port: 443, httpVersion: "HTTP/2", startedAt: 1, endedAt: 2, statusCode: 200, reason: "OK", requestHeaders: [], responseHeaders: [], requestBody: nil, responseBody: nil, error: nil)
  }

  func testCapturedBinaryAndRepeatedHeadersSurviveDraftRoundTrip() throws {
    var flow = flow()
    let bytes = Data([0, 255, 128, 10])
    flow.requestBody = .init(text: nil, base64: bytes.base64EncodedString(), byteCount: bytes.count, truncated: false, mimeType: "application/octet-stream")
    flow.requestHeaders = [.init(name: "X-Tag", value: "a"), .init(name: "X-Tag", value: "b")]
    let draft = try RequestDraft(flow: flow)
    XCTAssertEqual(Data(base64Encoded: draft.bodyBase64!), bytes)
    XCTAssertEqual(draft.headers, flow.requestHeaders)
    XCTAssertEqual(try JSONDecoder().decode(RequestDraft.self, from: JSONEncoder().encode(draft)), draft)
  }

  func testUnavailableOrTruncatedBodyCannotBecomeSendableDraft() {
    var flow = flow()
    for body in [CapturedBody(text: "prefix", base64: nil, byteCount: 20, truncated: true, mimeType: "text/plain"),
                 CapturedBody(text: nil, base64: nil, byteCount: 20, truncated: false, mimeType: "text/plain"),
                 CapturedBody(text: "", base64: nil, byteCount: 20, truncated: false, mimeType: "text/plain"),
                 CapturedBody(text: nil, base64: "", byteCount: 20, truncated: false, mimeType: "application/octet-stream")] {
      flow.requestBody = body
      XCTAssertThrowsError(try RequestDraft(flow: flow))
      XCTAssertTrue(FlowActions.curlCommand(for: flow).hasPrefix("#"))
    }
  }

  func testLegacySessionWithMissingUploadCannotBeReplayedOrCopiedAsCurl() throws {
    for header in [Header(name: "content-LENGTH", value: " 7 "), Header(name: "Transfer-Encoding", value: "chunked")] {
      var source = flow()
      source.requestHeaders = [header]
      let restored = try CaptureSessionCodec.flows(from: CaptureSessionCodec.data(for: [source]))[0]
      XCTAssertThrowsError(try RequestDraft(flow: restored))
      XCTAssertTrue(FlowActions.curlCommand(for: restored).hasPrefix("#"))
      XCTAssertTrue(FlowActions.curlCommand(for: restored, useMappedURL: true).hasPrefix("#"))
    }
    var empty = flow()
    empty.requestHeaders = [.init(name: "Content-Length", value: "0")]
    XCTAssertNoThrow(try RequestDraft(flow: empty))
    XCTAssertTrue(FlowActions.curlCommand(for: empty).hasPrefix("curl "))
  }

  func testMetadataCopyKeepsOmissionDistinctFromAnEmptyBodyWithoutLengthHeaders() throws {
    var source = flow()
    source.requestBody = .init(text: "private", base64: nil, byteCount: 7, truncated: false, mimeType: "text/plain")
    source.responseBody = source.requestBody
    source.socketMessages = [.init(id: "m", timestamp: 1, fromClient: true, kind: "text",
      text: "private", byteCount: 7, truncated: false)]
    let data = try CaptureSessionCodec.data(for: [source], omitBodies: true)
    let copy = try CaptureSessionCodec.flows(from: data)[0]
    XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("private"))
    XCTAssertEqual(copy.requestBody?.byteCount, 7)
    XCTAssertNil(copy.socketMessages)
    XCTAssertThrowsError(try RequestDraft(flow: copy))
    XCTAssertTrue(FlowActions.curlCommand(for: copy).hasPrefix("#"))
    XCTAssertEqual(try RequestDraft(flow: source).bodyBase64, "cHJpdmF0ZQ==")
    source.requestBody = .init(text: "", base64: nil, byteCount: 0, truncated: false, mimeType: "")
    let empty = try CaptureSessionCodec.flows(from: CaptureSessionCodec.data(for: [source], omitBodies: true))[0]
    XCTAssertNoThrow(try RequestDraft(flow: empty))
    XCTAssertTrue(FlowActions.curlCommand(for: empty).hasPrefix("curl "))
  }

  func testDecodedTextDropsEncodingAndUpdatesCharset() throws {
    var flow = flow()
    flow.mappedURL = "http://localhost:8000/mock"
    flow.requestBody = .init(text: "café", base64: nil, byteCount: 4, truncated: false, mimeType: "text/plain")
    flow.requestHeaders = [.init(name: "Content-Encoding", value: "gzip"), .init(name: "Content-Type", value: "text/plain; charset=iso-8859-1")]
    let draft = try RequestDraft(flow: flow, useMappedURL: true)
    XCTAssertEqual(draft.url, flow.mappedURL)
    XCTAssertEqual(Data(base64Encoded: draft.bodyBase64!), Data("café".utf8))
    XCTAssertFalse(draft.headers.contains { $0.name.lowercased() == "content-encoding" })
    XCTAssertEqual(draft.headers.first?.value, "text/plain; charset=utf-8")
  }

  func testValidationRejectsMalformedRequestsAndInjection() throws {
    let valid = RequestDraft(method: "POST", url: "https://example.com/api?q=1", headers: [.init(name: "X-Tag", value: "a\tb")], bodyBase64: "AA==")
    XCTAssertNoThrow(try valid.validate())
    for url in ["file:///tmp/a", "https://user:pass@example.com/", "https://example.com/#fragment", "https:///", "https://example.com/a\nb", "https://example.com:0/", "https://example.com:70000/"] {
      var bad = valid; bad.url = url
      XCTAssertThrowsError(try bad.validate(), url)
    }
    for method in ["", "GET\r\nX: a", "GET /", "请求"] {
      var bad = valid; bad.method = method
      XCTAssertThrowsError(try bad.validate())
    }
    for header in [Header(name: "Bad Name", value: "a"), Header(name: "X", value: "a\nb"), Header(name: "X", value: "a\0b")] {
      var bad = valid; bad.headers = [header]
      XCTAssertThrowsError(try bad.validate())
    }
    var bad = valid; bad.bodyBase64 = "not-base64"
    XCTAssertThrowsError(try bad.validate())
  }

  func testRawHeaderEditorPreservesDuplicatesAndColons() throws {
    let headers = try RequestDraft.parseHeaders("X-Tag: a\nX-Tag: b:c\nEmpty:\n")
    XCTAssertEqual(headers, [.init(name: "X-Tag", value: "a"), .init(name: "X-Tag", value: "b:c"), .init(name: "Empty", value: "")])
    XCTAssertThrowsError(try RequestDraft.parseHeaders("X: a\n folded"))
    XCTAssertEqual(try RequestDraft.parseHeaders(RequestDraft.headerText(headers)), headers)
  }

  func testReplayBoundsRejectOversizeArgumentsAndBodies() throws {
    let valid = RequestDraft(method: "POST", url: "https://example.com/")
    var oversized = valid
    oversized.method = String(repeating: "X", count: 33)
    XCTAssertThrowsError(try oversized.validate())
    oversized = valid; oversized.url += String(repeating: "a", count: 16_384)
    XCTAssertThrowsError(try oversized.validate())
    oversized = valid; oversized.headers = Array(repeating: .init(name: "X", value: "a"), count: 257)
    XCTAssertThrowsError(try oversized.validate())
    oversized = valid; oversized.headers = [.init(name: "X", value: String(repeating: "a", count: 131_072))]
    XCTAssertThrowsError(try oversized.validate())
    oversized = valid; oversized.bodyBase64 = Data(repeating: 0, count: 1_048_577).base64EncodedString()
    XCTAssertThrowsError(try oversized.validate())
    oversized.bodyBase64 = Data(repeating: 0, count: 1_048_576).base64EncodedString()
    XCTAssertNoThrow(try oversized.validate())
  }

  func testCapturedHostIsDroppedForOriginalAndRetainedForMappedURL() throws {
    var flow = flow()
    flow.mappedURL = "http://localhost:8000/mock"
    flow.requestHeaders = [.init(name: "Host", value: "virtual.example")]
    XCTAssertTrue(try RequestDraft(flow: flow).headers.isEmpty)
    XCTAssertEqual(try RequestDraft(flow: flow, useMappedURL: true).headers, flow.requestHeaders)
    XCTAssertNoThrow(try RequestDraft(method: "GET", url: flow.url, headers: flow.requestHeaders).validate())
  }

  func testRawCompressedBytesKeepEncodingWhenNotDecoded() throws {
    var flow = flow()
    flow.requestHeaders = [.init(name: "Content-Encoding", value: "gzip")]
    flow.requestBody = .init(text: nil, base64: "AAE=", byteCount: 2, truncated: false, mimeType: "text/plain", truncationReason: "invalidEncoding")
    XCTAssertEqual(try RequestDraft(flow: flow).headers, flow.requestHeaders)
    flow.requestBody?.truncated = true
    XCTAssertThrowsError(try RequestDraft(flow: flow))
  }

  func testReplayRejectsTunnelsAndProtocolUpgrade() throws {
    XCTAssertThrowsError(try RequestDraft(method: "CONNECT", url: "https://example.com/").validate())
    XCTAssertThrowsError(try RequestDraft(method: "GET", url: "https://example.com/", headers: [.init(name: "Upgrade", value: "websocket")]).validate())
    var flow = flow(); flow.webSocket = WebSocketInfo(state: "closed")
    XCTAssertThrowsError(try RequestDraft(flow: flow))
  }

  func testHeadAllowsAbsentOrEmptyBodyButRejectsPayload() throws {
    var draft = RequestDraft(method: "HEAD", url: "https://example.com/")
    XCTAssertNoThrow(try draft.validate())
    draft.bodyBase64 = ""
    XCTAssertNoThrow(try draft.validate())
    draft.bodyBase64 = "AA=="
    XCTAssertThrowsError(try draft.validate()) { error in
      XCTAssertTrue(error.localizedDescription.contains("HEAD"))
    }
  }
}

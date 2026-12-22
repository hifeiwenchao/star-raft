import ImageIO
import XCTest
@testable import CaptureCore

private let submitURL = "https://api.feiwenchao.com/api/telemetry/v1/feedback/submit"
private let tokenURL = "https://api.feiwenchao.com/api/telemetry/v1/oss_token"
private let inboxURL = "https://star-raft.oss-cn-hangzhou.aliyuncs.com"
private let receipt = "f0e4b8bd-6622-4180-b1cb-b324194bd39a"

private actor Server {
  var requests: [URLRequest] = []
  var delays: [Int] = []
  var replies: [TelemetryAPI.Response?]
  init(_ replies: [TelemetryAPI.Response?]) { self.replies = replies }
  func send(_ request: URLRequest) throws -> TelemetryAPI.Response {
    requests.append(request)
    guard !replies.isEmpty else { XCTFail("意外的请求"); throw URLError(.badURL) }
    guard let response = replies.removeFirst() else { throw URLError(.timedOut) }
    return response
  }
  func record(_ seconds: Int) { delays.append(seconds) }
}

final class FeedbackTests: XCTestCase {
  // Tiny synthetic fixtures. The PNG and JPEG include private metadata, the JPEG is rotated.
  let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAACgAAAAYCAIAAAAH5iiXAAAAFXRFWHRDb21tZW50AC9Vc2Vycy9zZWNyZXTy0wsTAAAAOElEQVR4nO3NsQEAIAzDsOL/f4Y5D7gD0QM6d3aw9E5jDV6VGmvwqtRYg1elxhq8KjXW4FXzefwAZ/UBL9wJ8XkAAAAASUVORK5CYII=")!
  let jpeg = Data(base64Encoded: "/9j/4AAQSkZJRgABAQAAAQABAAD/4QA8RXhpZgAATU0AKgAAAAgAAgEOAAIAAAAOAAAAJgESAAMAAAABAAYAAAAAAAAvVXNlcnMvc2VjcmV0AP/bAEMACAYGBwYFCAcHBwkJCAoMFA0MCwsMGRITDxQdGh8eHRocHCAkLicgIiwjHBwoNyksMDE0NDQfJzk9ODI8LjM0Mv/bAEMBCQkJDAsMGA0NGDIhHCEyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMv/AABEIABgAKAMBIgACEQEDEQH/xAAVAAEBAAAAAAAAAAAAAAAAAAAABv/EABQQAQAAAAAAAAAAAAAAAAAAAAD/xAAWAQEBAQAAAAAAAAAAAAAAAAAABgf/xAAUEQEAAAAAAAAAAAAAAAAAAAAA/9oADAMBAAIRAxEAPwCLATLcQAAAAAAAAAH/2Q==")!
  let webp = Data(base64Encoded: "UklGRk4AAABXRUJQVlA4IEIAAACQAwCdASooABgAPm02l0ikIyIhJWgAgA2JZwDPkoB+AAAr98NwAP7wm0P/5BcsLrka//yA/5Af8gP/498Ql180AAA=")!
  let animated = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAACgAAAAYCAIAAAAH5iiXAAAACGFjVEwAAAACAAAAAPONk3AAAAAaZmNUTAAAAAAAAAAoAAAAGAAAAAAAAAAAAAAAAQAAoZ2VaAAAADhJREFUeJztzbEBACAMw7Di/3+GOQ+4A9EDOnd2sPROYw1elRpr8KrUWINXpcYavCo11uBV83n8AGf1AS/cCfF5AAAAGmZjVEwAAAABAAAAKAAAABgAAAAAAAAAAAAAAAEAADruf7wAAAAeZmRBVAAAAAJ4nO3BMQEAAADCoPVPbQhfoAAAgE4DC1gAAYJlBJQAAAAASUVORK5CYII=")!
  let tooWide = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAIAEAAAABCAAAAAC84hSCAAAAH0lEQVR4nO3BAQ0AAADCoPdPbQ43oAAAAAAAAACA7g0gAgABzsdw4AAAAABJRU5ErkJggg==")!
  let gif = Data(base64Encoded: "R0lGODdhKAAYAIEAAP8AAAAAAAAAAAAAACwAAAAAKAAYAEAINAABCBxIsKDBgwgTKlzIsKHDhxAjSpxIsaLFixgzatzIsaPHjyBDihxJsqTJkyhTqlzpMCAAOw==")!
  private func image() throws -> FeedbackScreenshot { try FeedbackScreenshot(data: png) }
  private func reply(_ fields: [String: Any]) throws -> TelemetryAPI.Response {
    (200, nil, try JSONSerialization.data(withJSONObject: ["code": 0, "message": "ok", "data": fields]))
  }
  private func form(_ id: String, url: String = inboxURL, expiry: Double = 300) -> [String: Any] {
    let formatter = ISO8601DateFormatter()
    return ["upload_url": url, "upload_id": id, "expires_at": formatter.string(from: Date(timeIntervalSinceNow: expiry)),
      "bind_expires_at": formatter.string(from: Date(timeIntervalSinceNow: 2100)),
      "fields": ["key": "incoming/feedback_screenshot/test.png", "Content-Type": "image/png",
        "Cache-Control": "no-store", "success_action_status": "201", "x-oss-forbid-overwrite": "true",
        "x-oss-signature-version": "OSS4-HMAC-SHA256", "x-oss-credential": "example", "x-oss-date": "20261221T040000Z",
        "x-oss-security-token": "temporary-only", "policy": "sample-policy", "x-oss-signature": "test"]]
  }

  private func fields(_ request: URLRequest) throws -> [String: Any] {
    XCTAssertEqual(request.httpMethod, "POST")
    XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
    XCTAssertFalse(request.httpShouldHandleCookies)
    let body = try XCTUnwrap(request.httpBody)
    XCTAssertLessThanOrEqual(body.count, 32768)
    return try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
  }

  func testImageOnlyUploadsOnSubmitAndReusesReceipt() async throws {
    let id = UUID().uuidString.lowercased()
    let server = Server([try reply(["uploads": [form(id)]]), (201, nil, Data()), try reply(["feedback_id": receipt])])
    let operation = FeedbackSubmission(try FeedbackDraft(images: [image()]), send: { try await server.send($0) })
    let before = await server.requests
    XCTAssertTrue(before.isEmpty)
    for _ in 0..<2 {
      let result = try await operation.submit()
      XCTAssertEqual(result, receipt)
    }
    let requests = await server.requests
    XCTAssertEqual(requests.map { $0.url?.absoluteString }, [tokenURL, inboxURL, submitURL])
    let body = try fields(XCTUnwrap(requests.last))
    XCTAssertEqual(body["upload_ids"] as? [String], [id])
  }

  func testValidationCountsUnicodeScalarsAndChecksOptionalMail() throws {
    for text in ["", "  \n\t", "a\u{0}b", "a\u{7f}", String(repeating: "👍", count: 2001),
                 String(repeating: "e\u{301}", count: 1001)] {
      XCTAssertThrowsError(try FeedbackDraft(content: text))
    }
    for address in ["a@x.test,b@y.test", "a@bad_domain.test", "a\nb@example.com", "a..b@x.test", "a@"] {
      XCTAssertThrowsError(try FeedbackDraft(content: "valid", email: address))
    }
    XCTAssertEqual(try FeedbackDraft(content: "a\r\nb\rc").content, "a\nb\nc")
    XCTAssertNoThrow(try FeedbackDraft(content: String(repeating: "👍", count: 2000)))
    XCTAssertNoThrow(try FeedbackDraft(content: "ok", email: "你好@例子.中国"))
    for email in ["a@example.test", "a@host.123", "a@local.invalid", "a@" + String(repeating: "x", count: 64) + ".cn"] {
      XCTAssertThrowsError(try FeedbackDraft(content: "ok", email: email))
    }
    XCTAssertThrowsError(try FeedbackDraft(images: Array(repeating: image(), count: 4)))
  }

  func testSanitizesMetadataAndRejectsAnimatedOversizeOrUnsupportedImages() throws {
    for source in [png, jpeg, webp] {
      let result = try FeedbackScreenshot(data: source)
      XCTAssertNil(result.data.range(of: Data("/Users/secret".utf8)))
      let output = try XCTUnwrap(CGImageSourceCreateWithData(result.data as CFData, nil))
      let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(output, 0, nil))
      XCTAssertEqual(image.width, source == jpeg ? 24 : 40)
      XCTAssertEqual(image.height, source == jpeg ? 40 : 24)
    }
    for raw in [Data(), gif, animated, tooWide, png.prefix(45), Data(count: 5242881)] {
      XCTAssertThrowsError(try FeedbackScreenshot(data: raw))
    }
  }

  func testTextOnlyAndReceiptAreIndependentOfInstallation() async throws {
    let server = Server([try reply(["feedback_id": receipt])])
    let draft = try FeedbackDraft(content: "希望增加快捷键", category: .suggestion, email: "  ")
    let operation = FeedbackSubmission(draft, send: { try await server.send($0) })
    for _ in 0..<2 {
      let result = try await operation.submit()
      XCTAssertEqual(result, receipt)
    }
    let requests = await server.requests
    XCTAssertEqual(requests.map { $0.url?.absoluteString }, [submitURL])
    let body = try fields(XCTUnwrap(requests.first))
    XCTAssertEqual(Set(body.keys), ["app_id", "request_id", "content", "category"])
    XCTAssertEqual(body["app_id"] as? String, "star-raft")
    XCTAssertEqual(body["content"] as? String, "希望增加快捷键")
    XCTAssertEqual(body["category"] as? String, "suggestion")
    let id = try XCTUnwrap(body["request_id"] as? String)
    XCTAssertTrue(id.wholeMatch(of: #/[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}/#) != nil)
  }

  func testPartialUploadAndRetryKeepOrderAndOriginalBytes() async throws {
    let ids = (0..<3).map { _ in UUID().uuidString.lowercased() }
    let server = Server([try reply(["uploads": [form(ids[0]), form(ids[1])]]), (201, nil, Data()), (403, nil, Data()),
      try reply(["uploads": [form(ids[2])]]), (201, nil, Data()), nil, (429, "90", Data()), try reply(["feedback_id": receipt])])
    let picture = try image()
    let draft = try FeedbackDraft(content: "问题", category: .bug, email: "user@example.com", images: [picture, picture])
    let operation = FeedbackSubmission(draft, send: { try await server.send($0) }, sleep: { await server.record($0) })
    do { _ = try await operation.submit(); XCTFail() } catch { XCTAssertEqual(error as? FeedbackError, .upload) }
    let result = try await operation.submit()
    XCTAssertEqual(result, receipt)
    let requests = await server.requests
    XCTAssertEqual(requests.map { $0.url?.absoluteString }, [tokenURL, inboxURL, inboxURL, tokenURL, inboxURL, submitURL, submitURL, submitURL])
    let waits = await server.delays
    XCTAssertEqual(waits, [5, 90])
    guard requests.count == 8 else { return }
    let token = try fields(requests[0]), next = try fields(requests[3]), final = try fields(requests[5])
    XCTAssertEqual(Set(token.keys), ["app_id", "request_id", "scene", "files"])
    XCTAssertEqual(token["scene"] as? String, "feedback_screenshot")
    XCTAssertEqual(token["request_id"] as? String, next["request_id"] as? String)
    XCTAssertEqual(token["request_id"] as? String, final["request_id"] as? String)
    let metadata = try XCTUnwrap(token["files"] as? [[String: Any]])
    XCTAssertEqual(metadata.count, 2)
    XCTAssertEqual(metadata.first?["content_type"] as? String, "image/png")
    XCTAssertEqual(metadata.first?["size"] as? Int, picture.data.count)
    XCTAssertEqual((next["files"] as? [[String: Any]])?.count, 1)
    XCTAssertEqual(Set(final.keys), ["app_id", "request_id", "content", "email", "category", "upload_ids"])
    XCTAssertEqual(final["upload_ids"] as? [String], [ids[0], ids[2]])
    XCTAssertEqual(Set(requests.suffix(3).compactMap(\.httpBody)).count, 1)
    for i in [1, 2, 4] {
      let data = try XCTUnwrap(requests[i].httpBody)
      let type = try XCTUnwrap(requests[i].value(forHTTPHeaderField: "Content-Type"))
      let boundary = try XCTUnwrap(type.components(separatedBy: "boundary=").last)
      let suffix = picture.data + Data("\r\n--\(boundary)--\r\n".utf8)
      XCTAssertEqual(data.suffix(suffix.count), suffix)
      for field in ["temporary-only", "name=\"Content-Type\"\r\n\r\nimage/png", "name=\"file\"; filename=\"screenshot\""] {
        XCTAssertNotNil(data.range(of: Data(field.utf8)))
      }
      XCTAssertNil(data.range(of: Data("user@example.com".utf8)))
      XCTAssertFalse(requests[i].httpShouldHandleCookies)
    }
  }

  func testImageOnlyAndAmbiguousResponseReuseSubmit() async throws {
    let id = UUID().uuidString.lowercased()
    let server = Server([try reply(["uploads": [form(id)]]), (201, nil, Data()), (200, nil, Data("{}".utf8)),
                         try reply(["feedback_id": receipt])])
    let task = FeedbackSubmission(try FeedbackDraft(images: [image()]), send: { try await server.send($0) })
    do { _ = try await task.submit(); XCTFail() } catch { XCTAssertEqual(error as? FeedbackError, .uncertain) }
    let result = try await task.submit()
    XCTAssertEqual(result, receipt)
    let requests = await server.requests
    XCTAssertEqual(requests.map { $0.url?.absoluteString }, [tokenURL, inboxURL, submitURL, submitURL])
    let last = try XCTUnwrap(requests.last)
    // The server can spend up to 45 seconds verifying uploaded images.
    XCTAssertGreaterThan(last.timeoutInterval, 45)
    XCTAssertEqual(Set(try fields(last).keys), ["app_id", "request_id", "upload_ids"])
    XCTAssertEqual(Set(requests.suffix(2).compactMap(\.httpBody)).count, 1)
  }

  func testRejectedRenewalKeepsEarlierSuccessfulUpload() async throws {
    let ids = (0..<3).map { _ in UUID().uuidString.lowercased() }
    let server = Server([try reply(["uploads": [form(ids[0]), form(ids[1])]]), (201, nil, Data()),
      (403, nil, Data()), (422, nil, Data()), try reply(["uploads": [form(ids[2])]]),
      (201, nil, Data()), try reply(["feedback_id": receipt])])
    let draft = try FeedbackDraft(images: [image(), image()])
    let task = FeedbackSubmission(draft, send: { try await server.send($0) })
    for _ in 0..<2 {
      do { _ = try await task.submit(); XCTFail() } catch { }
    }
    let result = try await task.submit()
    XCTAssertEqual(result, receipt)
    let requests = await server.requests
    let final = try fields(XCTUnwrap(requests.last))
    XCTAssertEqual(final["upload_ids"] as? [String], [ids[0], ids[2]])
    let sizes = try requests.filter { $0.url?.absoluteString == tokenURL }.map {
      try XCTUnwrap(fields($0)["files"] as? [[String: Any]]).count
    }
    XCTAssertEqual(sizes, [2, 1, 1])
  }

  func testMalformedAndExpiredGrantsNeverUpload() async throws {
    let id = UUID().uuidString.lowercased()
    var offset = form(id)
    offset["expires_at"] = (offset["expires_at"] as? String)?.replacingOccurrences(of: "Z", with: "+00:00")
    for item in [offset, form("bad"), form(id, url: "http://example.test"), form(id, url: "https://u:p@example.com"),
                 form(id, url: "https://other.oss-cn-hangzhou.aliyuncs.com"), form(id, url: inboxURL + ".example.com"),
                 form(id, url: inboxURL + "/?private"), form(id, expiry: -1),
                 form(id, url: "https://api.feiwenchao.com."), form(id, url: "https://127.0.0.1")] {
      let server = Server([try reply(["uploads": [item]])])
      let task = FeedbackSubmission(try FeedbackDraft(images: [image()]), send: { try await server.send($0) })
      do { _ = try await task.submit(); XCTFail() }
      catch { XCTAssertEqual(error as? FeedbackError, .credentials) }
      let requests = await server.requests
      XCTAssertEqual(requests.map { $0.url?.absoluteString }, [tokenURL])
    }
  }

  func testWholeGrantBatchIsCheckedBeforeFirstUpload() async throws {
    let first = form(UUID().uuidString.lowercased())
    let id = UUID().uuidString.lowercased()
    var invalid = form(id)
    var fields = try XCTUnwrap(invalid["fields"] as? [String: String])
    fields["FILE"] = "unexpected"
    invalid["fields"] = fields
    let draft = try FeedbackDraft(images: [image(), image()])
    for last in [first, invalid, form(id, expiry: -1)] {
      let server = Server([try reply(["uploads": [first, last]])])
      let operation = FeedbackSubmission(draft, send: { try await server.send($0) })
      do { _ = try await operation.submit(); XCTFail() }
      catch { XCTAssertEqual(error as? FeedbackError, .credentials) }
      let requests = await server.requests
      XCTAssertEqual(requests.count, 1)
    }
  }

  func testUncertainSubmitStaysLockedThroughGatewayFailure() async throws {
    let server = Server([nil, (403, nil, Data()), (404, nil, Data()), try reply(["feedback_id": receipt])])
    let task = FeedbackSubmission(try FeedbackDraft(content: "test"), send: { try await server.send($0) },
      sleep: { await server.record($0) })
    for _ in 0..<2 {
      do { _ = try await task.submit(); XCTFail() } catch { XCTAssertEqual(error as? FeedbackError, .uncertain) }
      let locked = await task.needsOriginalRequest
      XCTAssertTrue(locked)
    }
    let result = try await task.submit()
    XCTAssertEqual(result, receipt)
    let requests = await server.requests
    XCTAssertEqual(requests.count, 4)
    XCTAssertEqual(Set(requests.compactMap(\.httpBody)).count, 1)
  }

  func testDefinitiveRejectionAllowsCorrection() async throws {
    let server = Server([(422, nil, Data(#"{"code":10422}"#.utf8))])
    let task = FeedbackSubmission(try FeedbackDraft(content: "test"), send: { try await server.send($0) })
    do { _ = try await task.submit(); XCTFail() } catch { XCTAssertEqual(error as? FeedbackError, .invalid) }
    let locked = await task.needsOriginalRequest
    XCTAssertFalse(locked)
  }

  func testCorrectionKeepsValidImagesEvenWhenOrderChanges() async throws {
    let ids = (0..<3).map { _ in UUID().uuidString.lowercased() }
    let server = Server([try reply(["uploads": [form(ids[0]), form(ids[1])]]), (201, nil, Data()),
      (201, nil, Data()), (422, nil, Data()), try reply(["uploads": [form(ids[2])]]), (201, nil, Data()),
      try reply(["feedback_id": receipt])])
    let retained = try image()
    let original = try FeedbackDraft(content: "原内容", images: [image(), retained])
    let operation = FeedbackSubmission(original, send: { try await server.send($0) })
    do { _ = try await operation.submit(); XCTFail() } catch { XCTAssertEqual(error as? FeedbackError, .invalid) }
    let revised = try FeedbackDraft(content: "已修改", images: [retained, image()])
    let result = try await operation.submit(draft: revised)
    XCTAssertEqual(result, receipt)
    let requests = await server.requests
    let calls = try requests.filter { $0.url?.absoluteString != inboxURL }.map(fields)
    XCTAssertEqual(Set(calls.compactMap { $0["request_id"] as? String }).count, 1)
    XCTAssertEqual(calls.compactMap { ($0["files"] as? [[String: Any]])?.count }, [2, 1])
    XCTAssertEqual(calls.last?["upload_ids"] as? [String], [ids[1], ids[2]])
    XCTAssertEqual(calls.last?["content"] as? String, "已修改")
  }

  func testRetryWith422AfterTimeoutKeepsOriginalSubmitLocked() async throws {
    let id = UUID().uuidString.lowercased()
    let server = Server([try reply(["uploads": [form(id)]]), (201, nil, Data()), nil, (422, nil, Data()),
                         try reply(["feedback_id": receipt])])
    let task = FeedbackSubmission(try FeedbackDraft(images: [image()]), send: { try await server.send($0) },
      sleep: { await server.record($0) })
    do { _ = try await task.submit(); XCTFail() } catch { XCTAssertEqual(error as? FeedbackError, .uncertain) }
    let locked = await task.needsOriginalRequest
    XCTAssertTrue(locked)
    let result = try await task.submit()
    XCTAssertEqual(result, receipt)
    let requests = await server.requests
    XCTAssertEqual(requests.map { $0.url?.absoluteString }, [tokenURL, inboxURL, submitURL, submitURL, submitURL])
    XCTAssertEqual(Set(requests.suffix(3).compactMap(\.httpBody)).count, 1)
  }

  func testCancellationDuringBackoffPreventsRetry() async throws {
    let server = Server([(429, "90", Data())])
    let task = FeedbackSubmission(try FeedbackDraft(content: "test"), send: { try await server.send($0) },
      sleep: { seconds in await server.record(seconds); throw CancellationError() })
    do { _ = try await task.submit(); XCTFail() } catch { XCTAssertTrue(error is CancellationError) }
    do { _ = try await task.submit(); XCTFail() } catch { XCTAssertEqual(error as? FeedbackError, .retryLater) }
    let requests = await server.requests, delays = await server.delays
    XCTAssertEqual(requests.count, 1)
    XCTAssertEqual(delays, [90])
  }

  func testConflictPreventsAnyFurtherRequest() async throws {
    let server = Server([(409, nil, Data("secret".utf8))])
    let task = FeedbackSubmission(try FeedbackDraft(content: "test"), send: { try await server.send($0) })
    for _ in 0..<2 {
      do { _ = try await task.submit(); XCTFail() } catch { XCTAssertEqual(error as? FeedbackError, .conflict) }
    }
    let requests = await server.requests
    XCTAssertEqual(requests.count, 1)
  }
}

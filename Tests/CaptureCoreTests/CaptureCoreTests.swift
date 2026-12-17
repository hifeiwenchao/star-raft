import XCTest
@testable import CaptureCore

final class CaptureCoreTests: XCTestCase {
    func testStoreMergesResponseAndFilters() {
        let store = FlowStore(maxCount: 2)
        let first = CaptureFlow.fixture(id: "1", url: "https://api.example.com/items")
        store.apply(.init(type: "request", flow: first))
        var completed = first
        completed.statusCode = 201
        store.apply(.init(type: "response", flow: completed))
        XCTAssertEqual(store.flows.count, 1)
        XCTAssertEqual(store.flows[0].statusCode, 201)
        for query in ["EXAMPLE.COM", "GET", "items", "201"] {
            XCTAssertEqual(store.filter(query).count, 1)
        }
        XCTAssertTrue(store.filter("missing").isEmpty)
    }

    func testRepeatedClearRejectsAllEarlierCompletions() {
        let store = FlowStore()
        for id in ["old", "older"] {
            store.apply(.init(type: "request", flow: .fixture(id: id)))
            store.clear()
        }
        store.apply(.init(type: "response", flow: .fixture(id: "old", statusCode: 200)))
        store.apply(.init(type: "error", flow: .fixture(id: "older")))
        store.apply(.init(type: "request", flow: .fixture(id: "new")))
        XCTAssertEqual(store.flows.map(\.id), ["new"])
    }

    func testEvictedFlowCannotBeResurrectedByResponse() {
        let store = FlowStore(maxCount: 2)
        for id in ["0", "1", "2"] {
            store.apply(.init(type: "request", flow: .fixture(id: id)))
        }
        store.apply(.init(type: "response", flow: .fixture(id: "0", statusCode: 200)))
        XCTAssertEqual(store.flows.map(\.id), ["1", "2"])
    }

    func testUnknownEventsDoNotCreateFlows() {
        let store = FlowStore()
        store.apply(.init(type: "response", flow: .fixture(id: "unknown")))
        store.apply(.init(type: "ready", flow: .fixture(id: "ready")))
        XCTAssertTrue(store.flows.isEmpty)
    }

    func testHARContainsRequiredFieldsAndRepeatedQueryParameters() throws {
        var flow = CaptureFlow.fixture(url: "https://api.test/a?tag=a&tag=b&empty=&flag&escaped=a%2Bb", statusCode: 302)
        flow.requestHeaders = [.init(name: "Cookie", value: "session=abc; theme=dark")]
        flow.responseHeaders = [.init(name: "Location", value: "/next"), .init(name: "Set-Cookie", value: "sid=42; Path=/; HttpOnly; Secure; SameSite=Lax")]
        let entry = try harEntry(flow)
        let request = try XCTUnwrap(entry["request"] as? [String: Any])
        let response = try XCTUnwrap(entry["response"] as? [String: Any])
        XCTAssertEqual(request["headersSize"] as? Int, -1)
        XCTAssertEqual(response["headersSize"] as? Int, -1)
        XCTAssertEqual(response["redirectURL"] as? String, "/next")
        let query = try XCTUnwrap(request["queryString"] as? [[String: String]])
        XCTAssertEqual(query.map { $0["name"]! }, ["tag", "tag", "empty", "flag", "escaped"])
        XCTAssertEqual(query.map { $0["value"]! }, ["a", "b", "", "", "a+b"])
        let cookies = try XCTUnwrap(request["cookies"] as? [[String: Any]])
        XCTAssertEqual(cookies.count, 2)
        let responseCookies = try XCTUnwrap(response["cookies"] as? [[String: Any]])
        XCTAssertEqual(responseCookies.first?["httpOnly"] as? Bool, true)
        XCTAssertEqual(responseCookies.first?["secure"] as? Bool, true)
        let timings = try XCTUnwrap(entry["timings"] as? [String: Any])
        XCTAssertNotNil(timings["send"])
        XCTAssertNotNil(timings["receive"])
    }

    func testHARSeparatesPostDataFromResponseContent() throws {
        var flow = CaptureFlow.fixture(statusCode: 200)
        flow.method = "POST"
        flow.requestBody = .init(text: "hello", base64: nil, byteCount: 5, truncated: false, mimeType: "text/plain")
        flow.responseBody = .init(text: nil, base64: "AAEC", byteCount: 12, truncated: true, mimeType: "application/octet-stream")
        let entry = try harEntry(flow)
        let request = try XCTUnwrap(entry["request"] as? [String: Any])
        let post = try XCTUnwrap(request["postData"] as? [String: Any])
        XCTAssertEqual(post["mimeType"] as? String, "text/plain")
        XCTAssertEqual(post["text"] as? String, "hello")
        XCTAssertNil(post["size"])
        let response = try XCTUnwrap(entry["response"] as? [String: Any])
        let content = try XCTUnwrap(response["content"] as? [String: Any])
        XCTAssertEqual(content["text"] as? String, "AAEC")
        XCTAssertEqual(content["encoding"] as? String, "base64")
        XCTAssertEqual(content["size"] as? Int, 12)
        XCTAssertEqual(content["_starRaftTruncated"] as? Bool, true)
        XCTAssertNil(content["_bangTruncated"])
        XCTAssertEqual(response["bodySize"] as? Int, -1)
    }

    func testHARMarksErrorsAndIncompleteFlowsAndClampsDuration() throws {
        var flow = CaptureFlow.fixture()
        flow.endedAt = nil
        flow.error = "TLS failure"
        let incomplete = try harEntry(flow)
        XCTAssertEqual(incomplete["_starRaftIncomplete"] as? Bool, true)
        XCTAssertEqual(incomplete["_starRaftError"] as? String, "TLS failure")
        flow.endedAt = flow.startedAt - 1
        XCTAssertEqual(try harEntry(flow)["time"] as? Double, 0)
        flow.startedAt = .infinity
        flow.endedAt = .nan
        XCTAssertEqual(try harEntry(flow)["time"] as? Double, 0)
    }

    func testRetainedBodyBudgetDiscardsOldestPayloadsWithReason() throws {
        let store = FlowStore()
        let payload = String(repeating: "x", count: 1024 * 1024)
        for index in 0..<33 {
            var flow = CaptureFlow.fixture(id: String(index), statusCode: 200)
            flow.requestBody = .init(text: payload, base64: nil, byteCount: payload.utf8.count, truncated: false, mimeType: "text/plain")
            flow.responseBody = flow.requestBody
            store.apply(.init(type: "request", flow: flow))
        }
        XCTAssertEqual(store.flows.count, 33)
        let oldest = try XCTUnwrap(store.flows.first)
        XCTAssertTrue(oldest.requestBody?.text == nil)
        XCTAssertTrue(oldest.responseBody?.text == nil)
        XCTAssertEqual(oldest.requestBody?.truncated, true)
        XCTAssertEqual(oldest.requestBody?.truncationReason, "retained-body-budget")
        XCTAssertEqual(oldest.requestBody?.byteCount, payload.utf8.count)
        XCTAssertEqual(store.flows.last?.responseBody?.text, payload)
        let total = store.flows.reduce(0) {
            $0 + ($1.requestBody?.retainedBytes ?? 0) + ($1.responseBody?.retainedBytes ?? 0)
        }
        XCTAssertLessThanOrEqual(total, 64 * 1024 * 1024)
        let entry = try harEntry(oldest)
        let request = try XCTUnwrap(entry["request"] as? [String: Any])
        let post = try XCTUnwrap(request["postData"] as? [String: Any])
        XCTAssertEqual(post["_starRaftTruncationReason"] as? String, "retained-body-budget")
        store.clear()
        var fresh = CaptureFlow.fixture(id: "fresh")
        fresh.responseBody = .init(text: payload, base64: nil, byteCount: payload.utf8.count, truncated: false, mimeType: "text/plain")
        store.apply(.init(type: "request", flow: fresh))
        XCTAssertEqual(store.flows.first?.responseBody?.text, payload)
    }

    func testDefaultCountLimitAndZeroCapacity() {
        let store = FlowStore()
        for index in 0...5000 {
            store.apply(.init(type: "request", flow: .fixture(id: String(index))))
        }
        XCTAssertEqual(store.flows.count, 5000)
        XCTAssertEqual(store.flows.first?.id, "1")
        let zero = FlowStore(maxCount: -1)
        zero.apply(.init(type: "request", flow: .fixture()))
        XCTAssertTrue(zero.flows.isEmpty)
    }

    func testPythonBodyWireFormatWithoutTruncationReasonStillDecodes() throws {
        let json = #"{"text":"hello","base64":null,"byteCount":5,"truncated":false,"mimeType":"text/plain"}"#
        let body = try JSONDecoder().decode(CapturedBody.self, from: Data(json.utf8))
        XCTAssertEqual(body.text, "hello")
        XCTAssertNil(body.truncationReason)
    }

    func testBudgetAccountsForUpdatesEvictionAndBase64Representation() {
        let store = FlowStore(maxCount: 1, maxRetainedBodyBytes: 5)
        var flow = CaptureFlow.fixture(id: "first")
        flow.responseBody = .init(text: nil, base64: "AAAA", byteCount: 3, truncated: false, mimeType: "application/octet-stream")
        store.apply(.init(type: "request", flow: flow))
        XCTAssertEqual(store.retainedBodyBytes, 4)
        flow.responseBody = .init(text: "abcde", base64: nil, byteCount: 5, truncated: false, mimeType: "text/plain")
        store.apply(.init(type: "response", flow: flow))
        XCTAssertEqual(store.retainedBodyBytes, 5)
        XCTAssertEqual(store.flows.first?.responseBody?.text, "abcde")
        var second = CaptureFlow.fixture(id: "second")
        second.responseBody = .init(text: nil, base64: "AAAAAAAA", byteCount: 6, truncated: false, mimeType: "application/octet-stream")
        store.apply(.init(type: "request", flow: second))
        XCTAssertEqual(store.retainedBodyBytes, 0)
        XCTAssertNil(store.flows.first?.responseBody?.base64)
        XCTAssertEqual(store.flows.first?.responseBody?.truncationReason, "retained-body-budget")
        store.clear()
        XCTAssertEqual(store.retainedBodyBytes, 0)
    }

    func testHARWithoutRequestBodyOmitsPostDataAndPreservesDuplicateHeaders() throws {
        var flow = CaptureFlow.fixture(statusCode: 200)
        flow.responseHeaders = [.init(name: "X-Test", value: "1"), .init(name: "X-Test", value: "2")]
        let entry = try harEntry(flow)
        let request = try XCTUnwrap(entry["request"] as? [String: Any])
        XCTAssertNil(request["postData"])
        let response = try XCTUnwrap(entry["response"] as? [String: Any])
        let headers = try XCTUnwrap(response["headers"] as? [[String: String]])
        XCTAssertEqual(headers.map { $0["value"]! }, ["1", "2"])
        XCTAssertEqual(response["redirectURL"] as? String, "")
    }

    func testUploadUpdateMergesOnlyIntoRetainedRequest() {
        let store = FlowStore(maxCount: 1)
        var flow = CaptureFlow.fixture(id: "upload")
        store.apply(.init(type: "request", flow: flow))
        flow.requestBody = .init(text: "uploaded", base64: nil, byteCount: 8, truncated: false, mimeType: "text/plain")
        store.apply(.init(type: "update", flow: flow))
        XCTAssertEqual(store.flows.first?.requestBody?.text, "uploaded")
        XCTAssertEqual(store.retainedBodyBytes, 8)
        store.clear()
        store.apply(.init(type: "update", flow: flow))
        XCTAssertTrue(store.flows.isEmpty)
        store.apply(.init(type: "request", flow: flow))
        store.apply(.init(type: "request", flow: .fixture(id: "new")))
        store.apply(.init(type: "update", flow: flow))
        XCTAssertEqual(store.flows.map(\.id), ["new"])
    }

    func testHARUsesWireBodySizeInsteadOfDecodedSize() throws {
        let json = #"{"text":"decoded body","base64":null,"byteCount":100,"wireByteCount":8,"truncated":false,"mimeType":"text/plain"}"#
        let body = try JSONDecoder().decode(CapturedBody.self, from: Data(json.utf8))
        var flow = CaptureFlow.fixture(statusCode: 200, responseBody: body)
        flow.requestBody = body
        flow.responseHeaders = [.init(name: "Content-Encoding", value: "gzip")]
        let entry = try harEntry(flow)
        let request = try XCTUnwrap(entry["request"] as? [String: Any])
        let response = try XCTUnwrap(entry["response"] as? [String: Any])
        XCTAssertEqual(request["bodySize"] as? Int, 8)
        XCTAssertEqual(response["bodySize"] as? Int, 8)
        let content = try XCTUnwrap(response["content"] as? [String: Any])
        XCTAssertEqual(content["size"] as? Int, 100)
    }

    func testHARReportsUnknownWireBodySizeForLegacySchema() throws {
        let json = #"{"text":"hello","base64":null,"byteCount":5,"truncated":false,"mimeType":"text/plain"}"#
        let body = try JSONDecoder().decode(CapturedBody.self, from: Data(json.utf8))
        var flow = CaptureFlow.fixture(statusCode: 200, responseBody: body)
        flow.requestBody = body
        let entry = try harEntry(flow)
        let request = try XCTUnwrap(entry["request"] as? [String: Any])
        let response = try XCTUnwrap(entry["response"] as? [String: Any])
        XCTAssertEqual(request["bodySize"] as? Int, -1)
        XCTAssertEqual(response["bodySize"] as? Int, -1)
    }

    private func harEntry(_ flow: CaptureFlow) throws -> [String: Any] {
        let data = try HARExporter.data(for: [flow])
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let log = try XCTUnwrap(json["log"] as? [String: Any])
        return try XCTUnwrap((log["entries"] as? [[String: Any]])?.first)
    }
}

extension CaptureFlow {
    static func fixture(id: String = "1", url: String = "https://api.test/a", method: String = "GET", statusCode: Int? = nil, responseBody: CapturedBody? = nil) -> CaptureFlow {
        let parsed = URL(string: url)
        return CaptureFlow(id: id, url: url, method: method, scheme: parsed?.scheme ?? "http", host: parsed?.host ?? "", path: parsed?.path ?? "/", port: parsed?.port ?? 80, httpVersion: "HTTP/1.1", startedAt: 1, endedAt: 2, statusCode: statusCode, reason: nil, requestHeaders: [], responseHeaders: [], requestBody: nil, responseBody: responseBody, error: nil)
    }
}

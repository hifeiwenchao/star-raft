import Foundation
import XCTest
@testable import CaptureCore

final class FlowActionsTests: XCTestCase {
  func testProtocolQueriesAndSelectorsDistinguishTransportFromMQTT() {
    let http = flow("http")
    var ws = flow("ws")
    ws.webSocket = .init(state: "open")
    var overWS = flow("mqtt-ws")
    overWS.webSocket = .init(state: "closed", subprotocol: "MQTTv3.1.1")
    var native = flow("tcp")
    native.method = "MQTT"
    native.scheme = "mqtt"
    native.httpVersion = "TCP"
    native.webSocket = .init(state: "open", subprotocol: "mqtt")
    var tls = native
    tls.id = "tls"
    tls.scheme = "mqtts"
    tls.httpVersion = "TLS"
    tls.webSocket = .init(state: "closed")
    let rows = [http, ws, overWS, native, tls]
    for (key, expected) in [("http", ["http"]), ("websocket", ["ws", "mqtt-ws"]),
                            ("ws", ["ws", "mqtt-ws"]), ("mqtt", ["mqtt-ws", "tcp", "tls"])] {
      XCTAssertEqual(FlowActions.filter(rows, query: "protocol:" + key, method: "", status: "", host: "").map(\.id), expected)
      XCTAssertEqual(FlowActions.filter(rows, query: "", method: "", status: "", host: "", protocolFilter: key).map(\.id), expected)
    }
    XCTAssertEqual(FlowActions.filter(rows, query: "protocol:mqtt -protocol:ws", method: "", status: "", host: "").map(\.id), ["tcp", "tls"])
  }

  func testSubscriptionQueriesMatchJournalTopicsAndSystemScope() {
    for kind in ["SUBSCRIBE", "UNSUBSCRIBE"] {
      var row = flow()
      let msg = SocketMessage(id: "m", timestamp: 1, fromClient: true, kind: "binary", byteCount: 5,
        truncated: false, mqtt: [.init(packetType: kind, topics: ["other", "dev/1", "$SYS/info"])])
      row.socketMessages = [msg]
      for pattern in ["dev/#", "dev/+", "$SYS/#", "missing/#"] {
        let matches = CaptureQuery.predicate("topic:" + pattern)(row)
        XCTAssertEqual(matches, SocketJournal.Record(flowID: row.id, message: msg).matches(pattern))
        XCTAssertEqual(matches, pattern != "missing/#")
        XCTAssertNotEqual(matches, CaptureQuery.predicate("-topic:" + pattern)(row))
      }
      row.socketMessages?[0].mqtt = [.init(packetType: kind, topics: ["$SYS/info"]), .init(packetType: "PINGREQ")]
      XCTAssertFalse(CaptureQuery.predicate("topic:#")(row))
    }
  }

  func testStaticMediaTypesIgnoreCaseAndParametersButRejectPartialTokens() {
    let types = ["image/png", " Image/PNG ", "TEXT/CSS; charset=utf-8", "Application/JavaScript", "font/woff2",
                 "text/cssx", "application/javascript+json", "application/json"]
    let rows = types.map { type in
      var row = flow(type)
      row.responseBody = .init(text: nil, base64: nil, byteCount: 0, truncated: false, mimeType: type)
      return row
    }
    XCTAssertEqual(rows.filter(CaptureQuery.predicate("is:static")).map(\.id), Array(types.prefix(5)))
    XCTAssertEqual(rows.filter(CaptureQuery.predicate("-is:static")).map(\.id), Array(types.suffix(3)))
    XCTAssertTrue(rows.filter(CaptureQuery.predicate("type:image -is:static")).isEmpty)
  }

  func testProtocolFiltersSeparateHTTPAndMQTTFromWebSocket() {
    let http = flow("http")
    var ws = flow("ws")
    ws.webSocket = WebSocketInfo(state: "open")
    var mqtt = flow("mqtt")
    mqtt.webSocket = WebSocketInfo(state: "open", subprotocol: "mqtt")
    let values = [http, ws, mqtt]
    func ids(_ kind: String) -> [String] {
      FlowActions.filter(values, query: "", method: "", status: "", host: "", protocolFilter: kind).map(\.id)
    }
    XCTAssertEqual(ids("http"), ["http"])
    XCTAssertEqual(ids("websocket"), ["ws", "mqtt"])
    XCTAssertEqual(ids("mqtt"), ["mqtt"])
    XCTAssertEqual(ids(""), ["http", "ws", "mqtt"])
  }
  private func flow(_ id: String = "1") -> CaptureFlow {
    CaptureFlow(id: id, url: "https://example.com/api?token=secret&name=hello", method: "POST", scheme: "https", host: "Example.com", path: "/api?token=secret&name=hello", port: 443, httpVersion: "HTTP/2", startedAt: 1, endedAt: 2, statusCode: 200, reason: "OK", requestHeaders: [], responseHeaders: [], requestBody: nil, responseBody: nil, error: nil)
  }

  func testCurlPreservesRepeatedHeadersAndEscapesShellValues() {
    var value = flow()
    value.requestHeaders = [Header(name: "Host", value: "example.com"), Header(name: "Content-Length", value: "1"), Header(name: "Transfer-Encoding", value: "chunked"), Header(name: "X-Tag", value: "one's"), Header(name: "X-Tag", value: "two")]
    value.requestBody = CapturedBody(text: "a'b", base64: nil, byteCount: 3, truncated: false, mimeType: "text/plain")
    let command = FlowActions.curlCommand(for: value)
    XCTAssertTrue(command.contains("'a'\"'\"'b'"))
    XCTAssertTrue(command.contains("'X-Tag: one'\"'\"'s'"))
    XCTAssertTrue(command.contains("'X-Tag: two'"))
    XCTAssertFalse(command.lowercased().contains("content-length"))
    XCTAssertFalse(command.contains("'Host:"))
    XCTAssertFalse(command.contains("Transfer-Encoding"))
  }

  func testMappedCurlUsesDestinationAndRetainsCapturedHost() {
    var value = flow()
    value.mappedURL = "http://127.0.0.1:8000/mock?token=secret"
    value.requestHeaders = [.init(name: "Host", value: "original-vhost.test")]
    let original = FlowActions.curlCommand(for: value)
    let mapped = FlowActions.curlCommand(for: value, useMappedURL: true)
    XCTAssertTrue(original.contains("--url 'https://example.com/api?token=secret&name=hello'"))
    XCTAssertFalse(original.contains("Host:"))
    XCTAssertTrue(mapped.contains("--url 'http://127.0.0.1:8000/mock?token=secret'"))
    XCTAssertTrue(mapped.contains("--header 'Host: original-vhost.test'"))
    value.requestBody = .init(text: "", base64: nil, byteCount: 0, truncated: false, mimeType: "text/plain")
    XCTAssertTrue(FlowActions.curlCommand(for: value, useMappedURL: true).contains("--url 'http://127.0.0.1:8000/mock?token=secret'"))
  }

  func testBinaryCurlDecodesDataAndUnavailableBodyIsExplicit() {
    var value = flow()
    let bytes = Data([0, 255, 39, 10])
    value.requestBody = CapturedBody(text: nil, base64: bytes.base64EncodedString(), byteCount: 4, truncated: false, mimeType: "application/octet-stream")
    XCTAssertEqual(FlowActions.bodyData(value.requestBody!), bytes)
    let command = FlowActions.curlCommand(for: value)
    XCTAssertTrue(command.contains("/usr/bin/base64 -D | curl"))
    XCTAssertTrue(command.contains("--data-binary @-"))
    value.requestBody?.base64 = nil
    value.requestBody?.truncated = true
    XCTAssertNil(FlowActions.bodyData(value.requestBody!))
    XCTAssertTrue(FlowActions.curlCommand(for: value).hasPrefix("#"))
    XCTAssertFalse(FlowActions.curlCommand(for: value).contains("--data-binary"))
  }

  func testCurlNegotiatesSupportedCompressionAndOmitsEmptyGETBody() {
    var value = flow()
    value.method = "GET"
    value.requestHeaders = [Header(name: "Accept-Encoding", value: "gzip, br, zstd"), Header(name: "X-Keep", value: "yes")]
    value.requestBody = CapturedBody(text: nil, base64: "", byteCount: 0, truncated: false, mimeType: "")
    let command = FlowActions.curlCommand(for: value)
    XCTAssertTrue(command.contains("--compressed"))
    XCTAssertFalse(command.lowercased().contains("accept-encoding"))
    XCTAssertFalse(command.contains("--data-binary"))
    XCTAssertFalse(command.contains("printf"))
    XCTAssertTrue(command.contains("X-Keep: yes"))
    value.requestBody = CapturedBody(text: "", base64: nil, byteCount: 0, truncated: false, mimeType: "")
    XCTAssertFalse(FlowActions.curlCommand(for: value).contains("--data-binary"))
    value.requestBody?.text = "payload"
    value.requestBody?.byteCount = 7
    XCTAssertTrue(FlowActions.curlCommand(for: value).contains("--data-binary 'payload'"))
  }

  func testCurlDropsDecodedCompressionHeaderAndUpdatesTextCharset() {
    var value = flow()
    value.requestHeaders = [Header(name: "Content-Encoding", value: "gzip"), Header(name: "Content-Type", value: "text/plain; charset=iso-8859-1")]
    value.requestBody = CapturedBody(text: "café", base64: nil, byteCount: 4, truncated: false, mimeType: "text/plain; charset=iso-8859-1")
    let command = FlowActions.curlCommand(for: value)
    XCTAssertFalse(command.contains("Content-Encoding"))
    XCTAssertTrue(command.contains("charset=utf-8"))
    XCTAssertFalse(command.contains("iso-8859-1"))
    value.requestBody?.text = nil
    value.requestBody?.base64 = "H4s="
    value.requestBody?.truncated = true
    value.requestBody?.truncationReason = "incompleteEncoding"
    XCTAssertTrue(FlowActions.curlCommand(for: value).hasPrefix("#"))
    value.requestBody?.truncated = false
    value.requestBody?.truncationReason = nil
    for encoding in ["gzip, br", "custom"] {
      value.requestHeaders[0].value = encoding
      XCTAssertTrue(FlowActions.curlCommand(for: value).contains("Content-Encoding: " + encoding))
    }
  }

  func testCurlLiteralAtPrefixUsesStdinAndDisablesURLGlobbing() {
    var value = flow()
    value.requestBody = CapturedBody(text: "@/etc/passwd", base64: nil, byteCount: 12, truncated: false, mimeType: "text/plain")
    let command = FlowActions.curlCommand(for: value)
    XCTAssertTrue(command.contains("--data-binary @-"))
    XCTAssertTrue(command.contains("--globoff"))
    XCTAssertFalse(command.contains("--data-binary '@/etc/passwd'"))
    value.requestBody?.text = String(repeating: "a", count: 70_000)
    XCTAssertTrue(FlowActions.curlCommand(for: value).contains("--data-binary @-"))
    value.requestBody?.truncated = true
    value.requestHeaders = [Header(name: "X-Test", value: "a\ntouch /tmp/unexpected")]
    let unavailable = FlowActions.curlCommand(for: value)
    XCTAssertEqual(unavailable.split(separator: "\n").count, 1)
    XCTAssertFalse(unavailable.contains("touch"))
  }

  func testGeneratedCommandTransmitsBinaryAndTreatsShellSyntaxLiterally() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let executable = directory.appendingPathComponent("curl")
    let script = "#!/bin/sh\n/bin/cat > \"$STAR_RAFT_TEST_BODY\"\nprintf '%s\\0' \"$@\" > \"$STAR_RAFT_TEST_ARGS\"\n"
    try Data(script.utf8).write(to: executable)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    let marker = directory.appendingPathComponent("unexpected")
    let malicious = "one's $(touch \(marker.path)) `touch \(marker.path)`"
    var value = flow()
    value.url = "https://example.com/?q=" + malicious
    value.requestHeaders = [Header(name: "X-Tag", value: malicious), Header(name: "X-Tag", value: "second")]
    let bytes = Data([0, 255, 39, 10, 128])
    value.requestBody = CapturedBody(text: nil, base64: bytes.base64EncodedString(), byteCount: bytes.count, truncated: false, mimeType: "application/octet-stream")
    let bodyFile = directory.appendingPathComponent("body")
    let argsFile = directory.appendingPathComponent("args")
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", FlowActions.curlCommand(for: value)]
    var environment = ProcessInfo.processInfo.environment
    environment["PATH"] = directory.path + ":/usr/bin:/bin"
    environment["STAR_RAFT_TEST_BODY"] = bodyFile.path
    environment["STAR_RAFT_TEST_ARGS"] = argsFile.path
    process.environment = environment
    try process.run()
    process.waitUntilExit()
    XCTAssertEqual(process.terminationStatus, 0)
    XCTAssertEqual(try Data(contentsOf: bodyFile), bytes)
    let arguments = try Data(contentsOf: argsFile).split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
    XCTAssertTrue(arguments.contains("X-Tag: " + malicious))
    XCTAssertTrue(arguments.contains("X-Tag: second"))
    XCTAssertEqual(arguments.last, value.url)
    XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
  }

  func testRedactionCoversCredentialsURLJSONAndUnknownBody() throws {
    var value = flow()
    value.requestHeaders = [Header(name: "Authorization", value: "Bearer private"), Header(name: "Cookie", value: "session=private"), Header(name: "Referer", value: "https://example.com/?password=private")]
    value.responseHeaders = [Header(name: "Set-Cookie", value: "session=private"), Header(name: "Location", value: "https://example.com/?api_key=private")]
    value.requestBody = CapturedBody(text: "{\"nested\":[{\"access_token\":\"private\",\"ok\":7}]}", base64: nil, byteCount: 99, truncated: false, mimeType: "application/json")
    value.responseBody = CapturedBody(text: "private unknown text", base64: nil, byteCount: 77, truncated: false, mimeType: "text/plain")
    let result = FlowActions.redacted(value)
    XCTAssertFalse(result.url.contains("secret"))
    XCTAssertFalse(result.path.contains("secret"))
    XCTAssertTrue(result.requestBody!.text!.contains("[REDACTED]"))
    XCTAssertFalse(result.requestBody!.text!.contains("private"))
    XCTAssertNil(result.responseBody!.text)
    XCTAssertEqual(result.responseBody!.byteCount, 77)
    XCTAssertEqual(result.responseBody!.truncationReason, "redacted-unrecognized-body")
    let exported = String(data: try HARExporter.data(for: [value], redactSensitive: true), encoding: .utf8)!
    XCTAssertFalse(exported.contains("private"))
    XCTAssertFalse(exported.contains("secret"))
    XCTAssertTrue(String(data: try HARExporter.data(for: [value]), encoding: .utf8)!.contains("private"))
    XCTAssertEqual(value.requestHeaders[0].value, "Bearer private")
  }

  func testFormRedactionPreservesOrdinaryFieldsAndDropsBinary() {
    var value = flow()
    value.requestBody = CapturedBody(text: "password=private&name=hello+world&token=private", base64: nil, byteCount: 56, truncated: false, mimeType: "application/x-www-form-urlencoded; charset=utf-8")
    value.responseBody = CapturedBody(text: nil, base64: "cHJpdmF0ZQ==", byteCount: 7, truncated: false, mimeType: "image/png")
    let result = FlowActions.redacted(value)
    XCTAssertFalse(result.requestBody!.text!.contains("private"))
    XCTAssertTrue(result.requestBody!.text!.contains("name=hello+world"))
    XCTAssertNil(result.responseBody!.base64)
    XCTAssertEqual(result.responseBody!.byteCount, 7)
  }

  func testRedactionRemovesURLCredentialsFragmentsAndDiagnosticDetails() throws {
    var value = flow()
    value.url = "https://private:private@example.com/api?client_secret=private#private"
    value.reason = "upstream private"
    value.error = "failed https://private:private@example.com"
    let result = FlowActions.redacted(value)
    XCTAssertNil(URLComponents(string: result.url)?.user)
    XCTAssertNil(URLComponents(string: result.url)?.password)
    XCTAssertNil(URLComponents(string: result.url)?.fragment)
    XCTAssertFalse(String(data: try HARExporter.data(for: [value], redactSensitive: true), encoding: .utf8)!.contains("private"))
  }

  func testFiltersCombineAndSupportAllStatusModes() {
    var ok = flow("ok")
    var failed = flow("failed")
    failed.statusCode = nil; failed.error = "offline"
    var pending = flow("pending")
    pending.statusCode = nil; pending.endedAt = nil
    let values = [ok, failed, pending]
    XCTAssertEqual(FlowActions.filter(values, query: "example", method: "post", status: "2xx", host: "AMPLE").map(\.id), ["ok"])
    XCTAssertEqual(FlowActions.filter(values, query: "", method: "", status: "失败", host: "").map(\.id), ["failed"])
    XCTAssertEqual(FlowActions.filter(values, query: "", method: "", status: "进行中", host: "").map(\.id), ["pending"])
    XCTAssertEqual(FlowActions.filter(values, query: "200", method: "POST", status: "200", host: "").map(\.id), ["ok"])
    ok.statusCode = 404
    XCTAssertEqual(FlowActions.filter([ok], query: "", method: "GET", status: "4xx", host: "").count, 0)
  }

  func testFailurePickerIncludesHTTPAndTransportErrorsJustLikeTheTree() {
    var offline = flow("offline")
    offline.statusCode = nil
    offline.error = "offline"
    var pending = flow("pending")
    pending.statusCode = nil
    pending.endedAt = nil
    var forbidden = flow("forbidden")
    forbidden.statusCode = 403
    var unavailable = flow("unavailable")
    unavailable.statusCode = 503
    unavailable.endedAt = nil
    let rows = [flow("ok"), offline, forbidden, pending, unavailable]
    func ids(_ status: String, query: String = "") -> [String] {
      FlowActions.filter(rows, query: query, method: "", status: status, host: "").map(\.id)
    }
    let failures = ["offline", "forbidden", "unavailable"]
    XCTAssertEqual(rows.filter { RequestVisualState(flow: $0) == .failed }.map(\.id), failures)
    XCTAssertEqual(ids("失败"), failures)
    XCTAssertEqual(ids("", query: "is:error"), failures)
    XCTAssertEqual(ids("网络错误"), ["offline"])
    XCTAssertEqual(ids("进行中"), ["pending"])
    XCTAssertEqual(ids("4xx"), ["forbidden"])
    XCTAssertEqual(ids("5xx"), ["unavailable"])
    XCTAssertEqual(ids("失败", query: "-status:>=500"), ["offline", "forbidden"])
  }

  func testCombinedSearchPreservesOrderNegationAndJSONNull() {
    var server = flow("server")
    server.statusCode = 503
    server.responseBody = .init(text: #"{"data":[{"id":null}]}"#, base64: nil, byteCount: 2048, truncated: false, mimeType: "application/json")
    var client = flow("client")
    client.statusCode = 400
    client.requestBody = .init(text: #"{"data":"[{\"id\":0}]"}"#, base64: nil, byteCount: 24, truncated: false, mimeType: "application/json")
    var missing = server
    missing.id = "missing"
    missing.responseBody?.text = #"{"data":[{}]}"#
    var ok = server
    ok.id = "ok"
    ok.statusCode = 200
    var favorite = CaptureAnnotation()
    favorite.isFavorite = true
    ok.annotation = favorite
    client.annotation = favorite
    let rows = [server, missing, ok, client]
    func ids(_ query: String, status: String = "", annotation: CaptureAnnotationFilter = .all) -> [String] {
      FlowActions.filter(rows, query: query, method: "POST", status: status, host: "EXAMPLE", annotation: annotation).map(\.id)
    }
    for query in ["json:data.0.id status:>=400", "status:>=400 json:data.0.id", "json:data.0.id -status:<400"] {
      XCTAssertEqual(ids(query), ["server", "client"])
    }
    XCTAssertEqual(ids("json:data.0.id", status: "失败"), ["server", "client"])
    XCTAssertEqual(ids("json:data.0.id -body:unrelated", status: "失败", annotation: .favorites), ["client"])
    XCTAssertEqual(ids("json:data.0.id", annotation: .favorites), ["ok", "client"])
    XCTAssertEqual(ids("-json:data.0.id status:>=400"), ["missing"])
    XCTAssertEqual(ids("json:data.0.id size:>=2kb duration:<=1s -is:error"), ["ok"])
    XCTAssertEqual(ids("json:data.0.id status:invalid"), [])
    XCTAssertEqual(ids("json:data.0.id -status:invalid"), ["server", "ok", "client"])
  }
}

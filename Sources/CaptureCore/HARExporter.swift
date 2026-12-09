import Foundation

public enum HARExporter {
  // Formatters belong to a single export, including when multiple exports run concurrently.
  private struct Dates {
    let iso = ISO8601DateFormatter()
    let cookie: DateFormatter = {
      let formatter = DateFormatter()
      formatter.locale = Locale(identifier: "en_US_POSIX")
      formatter.timeZone = TimeZone(secondsFromGMT: 0)
      formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
      return formatter
    }()
  }

  public static func data(for flows: [CaptureFlow], redactSensitive: Bool = false) throws -> Data {
    let dates = Dates()
    let object: [String: Any] = [
      "log": [
        "version": "1.2",
        "creator": ["name": "Star-Raft", "version": "1.0"],
        "entries": flows.map { entry(redactSensitive ? FlowActions.redacted($0) : $0, dates: dates) },
      ]
    ]
    return try JSONSerialization.data(
      withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
  }

  private static func headers(_ headers: [Header]) -> [[String: String]] {
    headers.map { ["name": $0.name, "value": $0.value] }
  }

  private static func truncationMetadata(_ body: CapturedBody) -> [String: Any] {
    var result: [String: Any] = [:]
    if body.truncated { result["_starRaftTruncated"] = true }
    if let reason = body.truncationReason { result["_starRaftTruncationReason"] = reason }
    return result
  }

  private static func content(_ body: CapturedBody?) -> [String: Any] {
    guard let body else { return ["size": 0, "mimeType": ""] }
    var result = truncationMetadata(body)
    result["size"] = max(0, body.byteCount)
    result["mimeType"] = body.mimeType
    if let text = body.text { result["text"] = text }
    if let base64 = body.base64 {
      result["text"] = base64
      result["encoding"] = "base64"
    }
    return result
  }

  private static func postData(_ body: CapturedBody) -> [String: Any] {
    var result = truncationMetadata(body)
    result["mimeType"] = body.mimeType
    result["text"] = body.text ?? body.base64 ?? ""
    if body.text == nil, body.base64 != nil { result["_starRaftEncoding"] = "base64" }
    return result
  }

  private static func requestCookies(_ headers: [Header]) -> [[String: Any]] {
    headers.filter { $0.name.lowercased() == "cookie" }.flatMap { header in
      header.value.split(separator: ";").compactMap { part in
        let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        guard pair.count == 2 else { return nil }
        return [
          "name": pair[0].trimmingCharacters(in: .whitespaces),
          "value": pair[1].trimmingCharacters(in: .whitespaces),
        ]
      }
    }
  }

  private static func responseCookies(_ headers: [Header], dates: Dates) -> [[String: Any]] {
    headers.filter { $0.name.lowercased() == "set-cookie" }.compactMap { header in
      let parts = header.value.split(separator: ";")
      guard let first = parts.first else { return nil }
      let pair = first.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
      guard pair.count == 2 else { return nil }
      var cookie: [String: Any] = [
        "name": pair[0].trimmingCharacters(in: .whitespaces),
        "value": String(pair[1]), "httpOnly": false, "secure": false,
      ]
      for part in parts.dropFirst() {
        let attribute = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        let name = attribute[0].trimmingCharacters(in: .whitespaces).lowercased()
        if name == "httponly" { cookie["httpOnly"] = true }
        if name == "secure" { cookie["secure"] = true }
        if attribute.count == 2, ["domain", "path"].contains(name) {
          cookie[name] = attribute[1].trimmingCharacters(in: .whitespaces)
        }
        if attribute.count == 2, name == "expires" {
          if let date = dates.cookie.date(
            from: String(attribute[1]).trimmingCharacters(in: .whitespaces))
          {
            cookie["expires"] = dates.iso.string(from: date)
          }
        }
      }
      return cookie
    }
  }

  private static func entry(_ flow: CaptureFlow, dates: Dates) -> [String: Any] {
    let rawDuration = ((flow.endedAt ?? flow.startedAt) - flow.startedAt) * 1000
    let duration = rawDuration.isFinite ? max(0, rawDuration) : 0
    let timestamp =
      flow.startedAt.isFinite && abs(flow.startedAt) < 253_402_300_800 ? flow.startedAt : 0
    let query =
      URLComponents(string: flow.url)?.queryItems?.map {
        ["name": $0.name, "value": $0.value ?? ""]
      } ?? []
    var request: [String: Any] = [
      "method": flow.method, "url": flow.url, "httpVersion": flow.httpVersion,
      "cookies": requestCookies(flow.requestHeaders), "headers": headers(flow.requestHeaders),
      "queryString": query, "headersSize": -1,
      "bodySize": flow.requestBody?.wireByteCount.map { max(0, $0) } ?? -1,
    ]
    if let body = flow.requestBody { request["postData"] = postData(body) }
    let response: [String: Any] = [
      "status": flow.statusCode ?? 0, "statusText": flow.reason ?? "",
      "httpVersion": flow.httpVersion, "cookies": responseCookies(flow.responseHeaders, dates: dates),
      "headers": headers(flow.responseHeaders), "content": content(flow.responseBody),
      "redirectURL": flow.responseHeaders.first { $0.name.lowercased() == "location" }?.value ?? "",
      "headersSize": -1, "bodySize": flow.responseBody?.wireByteCount.map { max(0, $0) } ?? -1,
    ]
    var result: [String: Any] = [
      "startedDateTime": dates.iso.string(
        from: Date(timeIntervalSince1970: timestamp)),
      "time": duration, "request": request, "response": response, "cache": [:] as [String: Any],
      "timings": ["send": 0, "wait": duration, "receive": 0],
    ]
    if flow.endedAt == nil { result["_starRaftIncomplete"] = true }
    if let error = flow.error { result["_starRaftError"] = error }
    if let mappedURL = flow.mappedURL { result["_starRaftMappedURL"] = mappedURL }
    if let socket = flow.webSocket, let data = try? JSONEncoder().encode(socket),
      let object = try? JSONSerialization.jsonObject(with: data) { result["_starRaftWebSocket"] = object }
    if let messages = flow.socketMessages, let data = try? JSONEncoder().encode(messages),
      let object = try? JSONSerialization.jsonObject(with: data) { result["_starRaftSocketMessages"] = object }
    if let dropped = flow.socketDroppedMessages { result["_starRaftSocketDroppedMessages"] = dropped }
    return result
  }
}

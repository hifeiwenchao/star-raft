import Foundation

public enum FlowActions {
  public static func bodyData(_ body: CapturedBody) -> Data? {
    if let encoded = body.base64 { return Data(base64Encoded: encoded) }
    return body.text.map { Data($0.utf8) }
  }

  public static func curlCommand(for flow: CaptureFlow, useMappedURL: Bool = false) -> String {
    let url = useMappedURL ? flow.effectiveURL : flow.url
    var arguments = ["curl", "--globoff", "--compressed", "--request", quoted(flow.method)]
    for header in flow.requestHeaders where !["content-length", "transfer-encoding", "accept-encoding"].contains(header.name.lowercased()) {
      // A mapped replay must retain a preserved virtual Host header as captured.
      if header.name.lowercased() == "host", !(useMappedURL && flow.mappedURL != nil) { continue }
      // Captured payloads normally contain decoded bytes rather than gzip/br wire bytes.
      let rawEncoding = ["incompleteEncoding", "invalidEncoding"].contains(flow.requestBody?.truncationReason ?? "")
      let supportedEncoding = ["gzip", "deflate", "br", "zstd"].contains(header.value.lowercased().trimmingCharacters(in: .whitespacesAndNewlines))
      if header.name.lowercased() == "content-encoding", flow.requestBody != nil, supportedEncoding, !rawEncoding { continue }
      var value = header.value
      if header.name.lowercased() == "content-type", flow.requestBody?.text != nil {
        value = value.replacingOccurrences(of: #"(?i)(charset\s*=\s*)("[^"]*"|'[^']*'|[^;\s]+)"#, with: "$1utf-8", options: .regularExpression)
      }
      arguments += ["--header", quoted("\(header.name): \(value)")]
    }
    var prefix = ""
    if let body = flow.requestBody {
      guard !body.truncated, let bytes = bodyData(body) else {
        return "# 请求正文不完整或已释放，无法生成可准确重放的命令。"
      }
      if body.byteCount == 0, bytes.isEmpty {
        return (arguments + ["--url", quoted(url)]).joined(separator: " ")
      }
      if body.base64 != nil || body.text?.contains("\0") == true || body.text?.hasPrefix("@") == true || bytes.count >= 65_536 {
        prefix = "printf '%s' \(quoted(bytes.base64EncodedString())) | /usr/bin/base64 -D | "
        arguments += ["--data-binary", "@-"]
      } else if let text = body.text {
        arguments += ["--data-binary", quoted(text)]
      }
    }
    return prefix + (arguments + ["--url", quoted(url)]).joined(separator: " ")
  }

  public static func filter(_ flows: [CaptureFlow], query: String, method: String, status: String, host: String,
    protocolFilter: String = "", annotation: CaptureAnnotationFilter = .all) -> [CaptureFlow] {
    let predicate = CaptureQuery.predicate(query)
    let matchesStatus = statusPredicate(status)
    let protocolName = protocolFilter.lowercased()
    let host = host.lowercased()
    return flows.filter { flow in
      // Reject rows using the picker values before inspecting bodies or message history.
      guard matchesStatus(flow), method.isEmpty || flow.method.caseInsensitiveCompare(method) == .orderedSame,
        annotation == .all || annotation.includes(flow.annotation) else { return false }
      switch protocolName {
      case "http" where flow.webSocket != nil, "websocket" where flow.webSocket == nil: return false
      case "mqtt":
        guard let name = flow.webSocket?.subprotocol?.lowercased(),
          ["mqtt", "mqttv3.1", "mqttv3.1.1"].contains(name) else { return false }
      default: break
      }
      guard host.isEmpty || flow.host.lowercased().contains(host)
        || URLComponents(string: flow.effectiveURL)?.host?.lowercased().contains(host) == true else { return false }
      return query.isEmpty || predicate(flow)
    }
  }

  private static func statusPredicate(_ status: String) -> (CaptureFlow) -> Bool {
    switch status.lowercased() {
    case "": return { _ in true }
    case "失败": return { RequestVisualState(flow: $0) == .failed }
    case "网络错误": return { $0.error != nil }
    case "进行中": return { RequestVisualState(flow: $0) == .receiving }
    case "2xx", "3xx", "4xx", "5xx":
      let group = Int(status.prefix(1))
      return { flow in flow.statusCode.map { $0 / 100 == group } ?? false }
    default:
      guard let code = Int(status) else { return { _ in false } }
      return { $0.statusCode == code }
    }
  }

  public static func redacted(_ flow: CaptureFlow) -> CaptureFlow {
    var result = flow
    result.url = redactedURL(flow.url)
    result.mappedURL = flow.mappedURL.map(redactedURL)
    if let url = URLComponents(string: result.url) {
      result.path = url.percentEncodedPath + (url.percentEncodedQuery.map { "?" + $0 } ?? "")
    } else {
      result.path = redactedURL(flow.path)
    }
    result.requestHeaders = redactHeaders(flow.requestHeaders)
    result.responseHeaders = redactHeaders(flow.responseHeaders)
    result.requestBody = flow.requestBody.map(redactBody)
    result.responseBody = flow.responseBody.map(redactBody)
    // Socket payloads and MQTT topics can embed arbitrary credentials; omit them
    // rather than promise field-level redaction for every application protocol.
    result.socketMessages = nil
    result.webSocket?.closeReason = flow.webSocket?.closeReason == nil ? nil : "[REDACTED]"
    if flow.error != nil { result.error = "[REDACTED]" }
    if flow.reason != nil { result.reason = "[REDACTED]" }
    return result
  }

  private static func quoted(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
  }

  private static func sensitive(_ name: String) -> Bool {
    let key = name.lowercased().filter { $0.isLetter || $0.isNumber }
    return ["authorization", "cookie", "token", "password", "passwd", "secret", "apikey", "credential", "session", "csrf", "xsrf"].contains { key.contains($0) }
      || ["pwd", "auth", "key", "signature", "sig"].contains(key)
  }

  private static func redactedURL(_ string: String) -> String {
    guard var components = URLComponents(string: string) else { return "[REDACTED]" }
    components.user = nil
    components.password = nil
    components.fragment = nil
    components.queryItems = components.queryItems?.map {
      URLQueryItem(name: $0.name, value: sensitive($0.name) ? "[REDACTED]" : $0.value)
    }
    return components.string ?? "[REDACTED]"
  }

  private static func redactHeaders(_ headers: [Header]) -> [Header] {
    headers.map { header in
      if sensitive(header.name) { return Header(name: header.name, value: "[REDACTED]") }
      if ["location", "referer", "referrer", "content-location"].contains(header.name.lowercased()) {
        return Header(name: header.name, value: redactedURL(header.value))
      }
      return header
    }
  }

  private static func redactJSON(_ value: Any) -> Any {
    if let object = value as? [String: Any] {
      return object.reduce(into: [String: Any]()) { result, item in
        result[item.key] = sensitive(item.key) ? "[REDACTED]" : redactJSON(item.value)
      }
    }
    if let array = value as? [Any] { return array.map(redactJSON) }
    return value
  }

  private static func redactBody(_ body: CapturedBody) -> CapturedBody {
    var result = body
    let mime = body.mimeType.lowercased().split(separator: ";").first.map(String.init) ?? ""
    if body.base64 == nil, !body.truncated, let text = body.text {
      if mime == "application/json" || mime.hasSuffix("+json"),
        let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)),
        let data = try? JSONSerialization.data(withJSONObject: redactJSON(object), options: [.sortedKeys]),
        let redacted = String(data: data, encoding: .utf8) {
        result.text = redacted
        return result
      }
      if mime == "application/x-www-form-urlencoded" {
        result.text = text.split(separator: "&", omittingEmptySubsequences: false).map { pair in
          let fields = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
          let rawKey = String(fields[0])
          let key = rawKey.replacingOccurrences(of: "+", with: " ").removingPercentEncoding
          guard let key else { return "[REDACTED]" }
          return sensitive(key) ? rawKey + "=%5BREDACTED%5D" : String(pair)
        }.joined(separator: "&")
        return result
      }
    }
    result.text = nil
    result.base64 = nil
    result.truncated = true
    result.truncationReason = "redacted-unrecognized-body"
    return result
  }
}

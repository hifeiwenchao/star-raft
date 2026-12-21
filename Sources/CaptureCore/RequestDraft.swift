import Foundation

/// An editable HTTP request. The body always contains the exact bytes to send.
public struct RequestDraft: Codable, Hashable, Sendable {
  public var method: String
  public var url: String
  public var headers: [Header]
  public var bodyBase64: String?

  public init(method: String, url: String, headers: [Header] = [], bodyBase64: String? = nil) {
    self.method = method
    self.url = url
    self.headers = headers
    self.bodyBase64 = bodyBase64
  }

  public init(flow: CaptureFlow, useMappedURL: Bool = false) throws {
    guard flow.webSocket == nil else { throw DraftError("暂不支持重发 WebSocket 升级连接。") }
    guard !flow.incompleteRequestBody else { throw DraftError("请求正文不完整或已省略，无法准确重发。请使用完整记录。") }
    self.init(method: flow.method, url: useMappedURL ? flow.effectiveURL : flow.url, headers: flow.requestHeaders)
    if !useMappedURL { headers.removeAll { $0.name.lowercased() == "host" } }
    if let body = flow.requestBody {
      if body.byteCount == 0, body.text == nil, body.base64 == nil {
        bodyBase64 = ""
      } else {
        guard let data = FlowActions.bodyData(body) else { throw DraftError("请求正文已释放或编码无效。") }
        bodyBase64 = data.base64EncodedString()
      }
      // The engine captures decoded payloads; their wire compression no longer applies.
      headers.removeAll {
        $0.name.lowercased() == "content-encoding"
          && ["gzip", "deflate", "br", "zstd"].contains($0.value.trimmingCharacters(in: .whitespaces).lowercased())
          && !["invalidEncoding", "incompleteEncoding"].contains(body.truncationReason ?? "")
      }
      if body.base64 == nil, body.text != nil {
        for index in headers.indices where headers[index].name.lowercased() == "content-type" {
          headers[index].value = headers[index].value.replacingOccurrences(
            of: #"(?i)(charset\s*=\s*)("[^"]*"|'[^']*'|[^;\s]+)"#,
            with: "$1utf-8", options: .regularExpression)
        }
      }
    }
    try validate()
  }

  public func validate() throws {
    guard method.utf8.count <= 32, url.utf8.count <= 16_384,
      headers.count <= 256,
      headers.reduce(0, { $0 + $1.name.utf8.count + $1.value.utf8.count + 4 }) <= 131_072
    else { throw DraftError("请求超出编辑限制：方法 32 字节、URL 16 KiB、请求头 256 个 / 128 KiB。") }
    guard Self.isToken(method) else { throw DraftError("HTTP 方法必须为非空的 ASCII 标记。") }
    guard method.caseInsensitiveCompare("CONNECT") != .orderedSame,
      !headers.contains(where: { $0.name.lowercased() == "upgrade" })
    else { throw DraftError("暂不支持重发 CONNECT 隧道或协议升级请求。") }
    guard !url.unicodeScalars.contains(where: { $0.value <= 32 || $0.value == 127 }),
      let components = URLComponents(string: url),
      ["http", "https"].contains(components.scheme?.lowercased() ?? ""),
      let host = components.host, !host.isEmpty,
      components.user == nil, components.password == nil, components.fragment == nil,
      components.url != nil else { throw DraftError("请输入完整的 HTTP/HTTPS URL，不含用户名、密码或片段。") }
    if let port = components.port, !(1...65535).contains(port) { throw DraftError("端口必须为 1–65535。") }
    for header in headers {
      guard Self.isToken(header.name), !header.value.unicodeScalars.contains(where: {
        ($0.value < 32 && $0.value != 9) || $0.value == 127
      }) else { throw DraftError("请求头名称或值无效，不允许换行和控制字符。") }
    }
    if let bodyBase64 {
      guard bodyBase64.utf8.count <= 1_398_104 else { throw DraftError("正文不能超过 1 MiB。") }
      guard let data = Data(base64Encoded: bodyBase64) else { throw DraftError("正文不是有效的 Base64。") }
      guard data.count <= 1_048_576 else { throw DraftError("正文不能超过 1 MiB。") }
      guard method.caseInsensitiveCompare("HEAD") != .orderedSame || data.isEmpty else {
        throw DraftError("HEAD 请求不能携带正文，请清空正文后重试。")
      }
    }
  }

  public static func parseHeaders(_ text: String) throws -> [Header] {
    try text.components(separatedBy: "\n").filter { !$0.isEmpty }.map { line in
      guard let colon = line.firstIndex(of: ":") else { throw DraftError("每个请求头需要使用「名称: 值」格式。") }
      let name = String(line[..<colon])
      let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
      guard isToken(name), !line.contains("\r"), !value.unicodeScalars.contains(where: { ($0.value < 32 && $0.value != 9) || $0.value == 127 }) else {
        throw DraftError("请求头格式无效，不支持折行。")
      }
      return Header(name: name, value: value)
    }
  }

  public static func headerText(_ headers: [Header]) -> String {
    headers.map { "\($0.name): \($0.value)" }.joined(separator: "\n")
  }

  private static func isToken(_ value: String) -> Bool {
    !value.isEmpty && value.utf8.allSatisfy {
      (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
        || Array("!#$%&'*+-.^_`|~".utf8).contains($0)
    }
  }

  public struct DraftError: LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
  }
}

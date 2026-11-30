import Foundation

public struct PendingBreakpoint: Identifiable, Sendable {
  public let id: String
  public let stage: String
  public let flow: CaptureFlow
  public init?(event: CaptureEvent) {
    guard event.type == "breakpoint", let id = event.breakpointID, UUID(uuidString: id) != nil,
      let stage = event.breakpointStage, ["request", "response"].contains(stage), let flow = event.flow else { return nil }
    self.id = id; self.stage = stage; self.flow = flow
  }
}

public struct ResponseDraft: Codable, Sendable {
  public var statusCode: Int
  public var headers: [Header]
  public var bodyBase64: String?
  public init(statusCode: Int, headers: [Header], bodyBase64: String?) {
    self.statusCode = statusCode; self.headers = headers; self.bodyBase64 = bodyBase64
  }
  public func validate() throws {
    guard (200...599).contains(statusCode) else { throw validationError("响应状态码需为 200–599。") }
    // Reuse HTTP header/body validation without inventing a second parser.
    try RequestDraft(method: "GET", url: "http://localhost/", headers: headers, bodyBase64: bodyBase64).validate()
  }
}

public struct BreakpointCommand: Encodable, Sendable {
  public let action: String
  public let request: RequestDraft?
  public let response: ResponseDraft?
  public init(action: String, request: RequestDraft? = nil, response: ResponseDraft? = nil) {
    self.action = action; self.request = request; self.response = response
  }
  public func validate() throws {
    guard ["continue", "abort"].contains(action), !(request != nil && response != nil),
      action != "abort" || (request == nil && response == nil) else { throw validationError("无效的断点操作。") }
    try request?.validate(); try response?.validate()
    if let request, !request.url.unicodeScalars.allSatisfy(\.isASCII) {
      throw validationError("断点 URL 请使用 Punycode 域名和百分号编码路径、参数。")
    }
    for header in (request?.headers ?? response?.headers ?? []) {
      guard header.value.unicodeScalars.allSatisfy({ $0.value <= 255 }) else {
        throw validationError("断点请求头仅支持 Latin-1 字符；其他字符请先编码。")
      }
    }
  }
  public func data() throws -> Data {
    try validate()
    return try JSONEncoder().encode(self)
  }
}

private func validationError(_ message: String) -> NSError {
  NSError(domain: "StarRaft.Breakpoint", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
}

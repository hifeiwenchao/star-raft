import CoreFoundation
import Foundation

public struct ResponseMockTemplate: Sendable {
  public let title: String
  public let filenameStem: String
  public let statusCode: Int
  public let contentType: String
  public let data: Data

  public static func captured(from flow: CaptureFlow) -> Self? {
    guard flow.webSocket == nil, flow.error == nil, flow.endedAt != nil,
      let status = flow.statusCode, (200...599).contains(status) else { return nil }

    let header = flow.responseHeaders.first { $0.name.caseInsensitiveCompare("Content-Type") == .orderedSame }
    var mime = flow.responseBody?.mimeType ?? ""
    if mime.isEmpty { mime = header?.value ?? "" }
    let data: Data
    if flow.method.uppercased() == "HEAD" || [204, 205, 304].contains(status) {
      data = Data()
    } else if let body = flow.responseBody, !body.truncated {
      if let text = body.text {
        data = encode(text, contentType: &mime)
      } else if let bytes = FlowActions.bodyData(body) {
        data = bytes
      } else if body.byteCount == 0, body.base64 == nil {
        data = Data()
      } else { return nil }
    } else if flow.responseBody == nil, flow.responseHeaders.contains(where: {
      $0.name.caseInsensitiveCompare("Content-Length") == .orderedSame &&
        $0.value.trimmingCharacters(in: .whitespaces) == "0"
    }) {
      data = Data()
    } else { return nil }

    return Self(title: "捕获的响应（\(status)）", filenameStem: "response", statusCode: status,
      contentType: mime.isEmpty ? "application/octet-stream" : mime, data: data)
  }

  public static let scenarios: [Self] = [
    json("成功", "success", 200, #"{"success":true}"#),
    json("空数据", "empty", 200, "[]"),
    json("服务器错误", "error", 500, #"{"error":"Internal Server Error"}"#),
  ]

  private static func json(_ title: String, _ stem: String, _ status: Int, _ body: String) -> Self {
    Self(title: "\(title)（\(status) JSON）", filenameStem: "response-" + stem,
      statusCode: status, contentType: "application/json; charset=utf-8", data: Data(body.utf8))
  }

  // The engine retains decoded text. Encode it back with the declared charset when possible.
  private static func encode(_ text: String, contentType: inout String) -> Data {
    if contentType.isEmpty { contentType = "text/plain; charset=utf-8" }
    let pattern = #/(?i)(?:^|;)\s*charset\s*=\s*(?:"([^"]*)"|'([^']*)'|([^;\s]+))/#
    guard let match = contentType.firstMatch(of: pattern),
      let name = match.1 ?? match.2 ?? match.3 else { return Data(text.utf8) }
    let encoding = CFStringConvertIANACharSetNameToEncoding(String(name) as CFString)
    if encoding != kCFStringEncodingInvalidId {
      let native = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(encoding))
      if let bytes = text.data(using: native, allowLossyConversion: false) { return bytes }
    }
    contentType.replaceSubrange(name.startIndex..<name.endIndex, with: "utf-8")
    return Data(text.utf8)
  }
}

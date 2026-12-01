import Foundation

/// Formatting does not change the captured bytes or the user's selected format.
public struct SocketPayloadPresentation: Sendable {
  public enum Format: Int, Hashable, Sendable { case text, json, hex }
  public let text: String
  public let notice: String?
  public let syntaxJSON: Bool

  public static func defaultFormat(text: String?) -> Format { text == nil ? .hex : .text }

  public static func prepare(text: String?, data: Data, format: Format) -> SocketPayloadPresentation {
    guard !Task.isCancelled else { return .init(text: "", notice: nil, syntaxJSON: false) }
    switch format {
    case .hex:
      let rendered = stride(from: 0, to: data.count, by: 16).map { offset in
        let bytes = data.dropFirst(offset).prefix(16)
        return String(format: "%08X  ", offset) + bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
      }.joined(separator: "\n")
      return .init(text: rendered, notice: nil, syntaxJSON: false)
    case .json:
      guard let text else {
        return .init(text: "", notice: "二进制消息无法解析为 JSON，请查看 Hex 或保存原始内容。", syntaxJSON: false)
      }
      guard let json = JSONInspection.parse(text) else {
        return .init(text: text, notice: "非 JSON，展示原文", syntaxJSON: false)
      }
      return .init(text: json.formatted, notice: nil, syntaxJSON: true)
    case .text:
      return .init(text: text ?? (data.isEmpty ? "此包没有正文。" : "二进制消息，请查看 Hex 或保存原始内容。"), notice: nil, syntaxJSON: false)
    }
  }
}

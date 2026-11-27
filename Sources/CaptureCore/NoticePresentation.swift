import Foundation

/// Only known completed operations are transient; unfamiliar messages remain visible.
public struct NoticePresentation: Equatable, Sendable {
  public enum Severity: Equatable, Sendable { case success, information, warning }
  public let severity: Severity
  public let autoDismissAfter: Double?

  public var symbolName: String {
    switch severity {
    case .success: return "checkmark.circle"
    case .information: return "info.circle"
    case .warning: return "exclamationmark.circle"
    }
  }

  public static func presentation(for message: String) -> NoticePresentation {
    // Proxy and certificate notices often contain a required next step. Do not
    // classify arbitrary “已…” messages as success and hide that instruction.
    let completedPrefixes = ["代理规则已保存，", "已导出 ", "已保存 ", "已保存正文至 ",
      "已保存已捕获的部分正文至 ", "已打开 ", "已复制"]
    if completedPrefixes.contains(where: message.hasPrefix) {
      return NoticePresentation(severity: .success, autoDismissAfter: 4)
    }
    if message.hasPrefix("正在导出 ") {
      return NoticePresentation(severity: .information, autoDismissAfter: nil)
    }
    return NoticePresentation(severity: .warning, autoDismissAfter: nil)
  }
}

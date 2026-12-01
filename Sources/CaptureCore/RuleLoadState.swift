import Foundation

public enum RuleLoadState: Equatable, Sendable {
  case stopped
  case pending
  case loaded
  case failed(String)

  public var title: String {
    switch self {
    case .stopped: return "待启动"
    case .pending: return "等待加载"
    case .loaded: return "已生效"
    case .failed: return "加载失败"
    }
  }
  public var symbol: String {
    switch self {
    case .stopped: return "pause.circle"
    case .pending: return "clock"
    case .loaded: return "checkmark.circle"
    case .failed: return "exclamationmark.triangle"
    }
  }
}

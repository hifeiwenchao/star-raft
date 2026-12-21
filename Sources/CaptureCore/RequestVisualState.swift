import Foundation

/// Lightweight presentation state. It never retains request headers or bodies.
public enum RequestVisualState: Equatable, Sendable {
  case receiving
  case complete
  case failed
  case interrupted

  public init(flow: CaptureFlow) {
    if flow.error != nil || (flow.statusCode ?? 0) >= 400 {
      self = .failed
    } else if let reason = flow.captureEndReason,
      reason != .paused || (flow.statusCode == nil && flow.webSocket == nil) {
      self = .interrupted
    } else if flow.awaitingEnd {
      self = .receiving
    } else {
      self = .complete
    }
  }

  public var description: String {
    switch self {
    case .receiving: return "接收中"
    case .complete: return "已完成"
    case .failed: return "请求失败"
    case .interrupted: return "记录中断"
    }
  }
}

public extension CaptureFlow {
  var durationText: String {
    if captureEndReason == .snapshot { return "离线快照" }
    if let reason = captureEndReason, reason != .paused { return "记录中断" }
    guard let end = observedEnd else { return awaitingEnd ? "接收中" : "耗时未知" }
    let value = max(0, end - startedAt) * 1000
    return value.isFinite ? String(format: "%.1f ms", value) : "耗时未知"
  }

  /// A partial zero-byte sample is not evidence of an empty response.
  var observedResponseBytes: Int? {
    guard let body = responseBody else { return nil }
    if body.byteCount == 0 && (body.truncated || endedAt == nil) { return nil }
    return body.byteCount
  }
}

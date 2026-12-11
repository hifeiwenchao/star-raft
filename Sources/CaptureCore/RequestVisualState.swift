import Foundation

/// Lightweight presentation state. It never retains request headers or bodies.
public enum RequestVisualState: Equatable, Sendable {
  case receiving
  case complete
  case failed

  public init(flow: CaptureFlow) {
    if flow.error != nil || (flow.statusCode ?? 0) >= 400 {
      self = .failed
    } else if flow.webSocket.map({ $0.state == "open" }) ?? (flow.endedAt == nil) {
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
    }
  }
}

public extension CaptureFlow {
  /// A partial zero-byte sample is not evidence of an empty response.
  var observedResponseBytes: Int? {
    guard let body = responseBody else { return nil }
    if body.byteCount == 0 && (body.truncated || endedAt == nil) { return nil }
    return body.byteCount
  }
}

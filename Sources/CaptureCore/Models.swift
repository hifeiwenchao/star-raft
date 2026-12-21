import Foundation

public struct Header: Codable, Hashable, Sendable {
  public var name: String
  public var value: String

  public init(name: String, value: String) {
    self.name = name
    self.value = value
  }
}

public struct CapturedBody: Codable, Hashable, Sendable {
  public var text: String?
  public var base64: String?
  public var byteCount: Int
  public var truncated: Bool
  public var mimeType: String
  public var truncationReason: String?
  public var wireByteCount: Int?

  public init(
    text: String?, base64: String?, byteCount: Int, truncated: Bool, mimeType: String,
    truncationReason: String? = nil, wireByteCount: Int? = nil
  ) {
    self.text = text
    self.base64 = base64
    self.byteCount = byteCount
    self.truncated = truncated
    self.mimeType = mimeType
    self.truncationReason = truncationReason
    self.wireByteCount = wireByteCount
  }

  public var retainedBytes: Int {
    // Count the retained representations, including base64 expansion, not wire size.
    (text?.utf8.count ?? 0) + (base64?.utf8.count ?? 0)
  }

  mutating func discardPayload(reason: String = "retained-body-budget") {
    text = nil
    base64 = nil
    truncated = true
    truncationReason = reason
  }
}

public enum CaptureEndReason: String, Codable, Sendable {
  case paused, stopped, failed, snapshot

  public var description: String {
    switch self {
    case .paused: return "暂停录制期间结束"
    case .stopped: return "抓包已停止"
    case .failed: return "抓包引擎已退出"
    case .snapshot: return "离线快照"
    }
  }
}

public struct CaptureFlow: Codable, Identifiable, Hashable, Sendable {
  public var id: String
  public var url: String
  public var method: String
  public var scheme: String
  public var host: String
  public var path: String
  public var port: Int
  public var httpVersion: String
  public var startedAt: Double
  public var endedAt: Double?
  public var captureEndReason: CaptureEndReason?
  public var statusCode: Int?
  public var reason: String?
  public var requestHeaders: [Header]
  public var responseHeaders: [Header]
  public var requestBody: CapturedBody?
  public var responseBody: CapturedBody?
  public var error: String?
  public var ruleHits: [String]?
  public var mappedURL: String?
  public var socketDiagnostics: SocketDiagnostics?
  public var webSocket: WebSocketInfo?
  public var socketMessages: [SocketMessage]?
  public var socketDroppedMessages: Int?
  public var annotation: CaptureAnnotation?

  /// The destination actually used by the proxy, retaining the original URL separately.
  public var effectiveURL: String { mappedURL ?? url }

  /// Protocol completion is distinct from stopping the recorder or opening a snapshot.
  public var observedEnd: Double? {
    if let reason = captureEndReason, reason != .paused { return nil }
    if let socket = webSocket {
      return socket.state == "open" ? nil : socket.endedAt ?? endedAt
    }
    return endedAt
  }

  var awaitingEnd: Bool {
    if let socket = webSocket { return socket.state == "open" }
    return endedAt == nil && error == nil && captureEndReason == nil
  }

  mutating func endCapture(_ reason: CaptureEndReason) {
    captureEndReason = reason
    if webSocket?.state == "open" { webSocket?.state = "closed" }
    if requestBody?.truncationReason == "streamInProgress" {
      requestBody?.truncationReason = "interruptedBody"
      requestBody?.truncated = true
    }
    if responseBody?.truncationReason == "streamInProgress" {
      responseBody?.truncationReason = "interruptedBody"
      responseBody?.truncated = true
    }
  }

  /// Older metadata-only files removed the body object entirely. Framing headers
  /// still tell us when replaying that record as an empty request would be unsafe.
  public var incompleteRequestBody: Bool {
    if let body = requestBody {
      return body.truncated || (body.byteCount > 0 && body.retainedBytes == 0)
    }
    return requestHeaders.contains { header in
      switch header.name.lowercased() {
      case "transfer-encoding": return true
      case "content-length": return Int(header.value.trimmingCharacters(in: .whitespaces)) != 0
      default: return false
      }
    }
  }

  public init(
    id: String, url: String, method: String, scheme: String, host: String, path: String, port: Int,
    httpVersion: String, startedAt: Double, endedAt: Double?, statusCode: Int?, reason: String?,
    requestHeaders: [Header], responseHeaders: [Header], requestBody: CapturedBody?,
    responseBody: CapturedBody?, error: String?, mappedURL: String? = nil,
    webSocket: WebSocketInfo? = nil, socketMessages: [SocketMessage]? = nil, socketDroppedMessages: Int? = nil
  ) {
    self.id = id
    self.url = url
    self.method = method
    self.scheme = scheme
    self.host = host
    self.path = path
    self.port = port
    self.httpVersion = httpVersion
    self.startedAt = startedAt
    self.endedAt = endedAt
    self.statusCode = statusCode
    self.reason = reason
    self.requestHeaders = requestHeaders
    self.responseHeaders = responseHeaders
    self.requestBody = requestBody
    self.responseBody = responseBody
    self.error = error
    self.mappedURL = mappedURL
    self.webSocket = webSocket
    self.socketMessages = socketMessages
    self.socketDroppedMessages = socketDroppedMessages
  }
}

public struct CaptureEvent: Codable, Sendable {
  public var type: String
  public var flow: CaptureFlow?
  public var message: String?
  public var droppedEvents: Int?
  public var flowID: String?
  public var socketMessage: SocketMessage?
  public var settingsLoaded: Bool?
  public var settingsDigest: String?
  public var breakpointID: String?
  public var breakpointStage: String?

  public init(type: String, flow: CaptureFlow? = nil, message: String? = nil, droppedEvents: Int? = nil,
    flowID: String? = nil, socketMessage: SocketMessage? = nil,
    settingsLoaded: Bool? = nil, settingsDigest: String? = nil,
    breakpointID: String? = nil, breakpointStage: String? = nil) {
    self.type = type
    self.flow = flow
    self.message = message
    self.droppedEvents = droppedEvents
    self.flowID = flowID
    self.socketMessage = socketMessage
    self.settingsLoaded = settingsLoaded
    self.settingsDigest = settingsDigest
    self.breakpointID = breakpointID
    self.breakpointStage = breakpointStage
  }
}

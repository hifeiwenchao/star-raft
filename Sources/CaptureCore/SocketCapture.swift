import Foundation

public extension CaptureFlow {
  /// Native MQTT reuses the socket storage model without a WebSocket handshake.
  var isNativeMQTT: Bool { scheme.lowercased() == "mqtt" || scheme.lowercased() == "mqtts" }
  var isWebSocket: Bool { webSocket != nil && !isNativeMQTT }
  var socketProtocolName: String { isNativeMQTT ? scheme.uppercased() : "WebSocket" }
  var isMQTT: Bool {
    if isNativeMQTT { return true }
    if let name = webSocket?.subprotocol?.lowercased(), ["mqtt", "mqttv3.1", "mqttv3.1.1"].contains(name) {
      return true
    }
    return socketMessages?.contains { $0.mqtt?.isEmpty == false } == true
  }

  func matchesProtocol(_ name: String) -> Bool {
    switch name {
    case "http": return webSocket == nil && !isNativeMQTT
    case "ws", "websocket": return isWebSocket
    case "mqtt": return isMQTT
    default: return false
    }
  }
}

public struct WebSocketInfo: Codable, Hashable, Sendable {
  public var state: String
  public var subprotocol: String?
  public var closeCode: Int?
  public var closeReason: String?
  public var endedAt: Double?
  public init(state: String, subprotocol: String? = nil, closeCode: Int? = nil,
    closeReason: String? = nil, endedAt: Double? = nil) {
    self.state = state; self.subprotocol = subprotocol; self.closeCode = closeCode
    self.closeReason = closeReason; self.endedAt = endedAt
  }
}

public struct MQTTPacket: Codable, Hashable, Sendable {
  public var packetType: String
  public var topic: String?
  public var qos: Int?
  public var packetID: Int?
  public var topics: [String]?
  public var payloadText: String?
  public var payloadBase64: String?
  public var error: String?
  public init(packetType: String, topic: String? = nil, qos: Int? = nil, packetID: Int? = nil,
    topics: [String]? = nil, payloadText: String? = nil, payloadBase64: String? = nil, error: String? = nil) {
    self.packetType = packetType; self.topic = topic; self.qos = qos; self.packetID = packetID
    self.topics = topics; self.payloadText = payloadText; self.payloadBase64 = payloadBase64; self.error = error
  }
  var retainedBytes: Int {
    [packetType, topic, payloadText, payloadBase64, error].compactMap { $0 }.reduce(32) { $0 + $1.utf8.count }
      + (topics ?? []).reduce(0) { $0 + $1.utf8.count }
  }

  public func matchesTopic(_ filter: String) -> Bool {
    if let topic, !topic.isEmpty, CaptureQuery.matchesTopic(topic, filter: filter) { return true }
    return topics?.contains { !$0.isEmpty && CaptureQuery.matchesTopic($0, filter: filter) } == true
  }
}

public struct SocketMessage: Codable, Hashable, Sendable, Identifiable {
  public static let maximumBytes = 128 * 1024
  public static let maximumBase64Bytes = ((maximumBytes + 2) / 3) * 4
  public var id: String
  public var timestamp: Double
  public var fromClient: Bool
  public var kind: String
  public var text: String?
  public var base64: String?
  public var byteCount: Int
  public var truncated: Bool
  public var mqtt: [MQTTPacket]?
  public var annotation: CaptureAnnotation?
  public init(id: String, timestamp: Double, fromClient: Bool, kind: String, text: String? = nil,
    base64: String? = nil, byteCount: Int, truncated: Bool, mqtt: [MQTTPacket]? = nil) {
    self.id = id; self.timestamp = timestamp; self.fromClient = fromClient; self.kind = kind
    self.text = text; self.base64 = base64; self.byteCount = byteCount; self.truncated = truncated; self.mqtt = mqtt
  }
  public var retainedBytes: Int {
    var bytes = 64 + id.utf8.count + kind.utf8.count
    bytes += annotation?.note.utf8.count ?? 0
    bytes += text?.utf8.count ?? 0
    bytes += base64?.utf8.count ?? 0
    for packet in mqtt ?? [] { bytes += packet.retainedBytes }
    return bytes
  }
}

import Foundation

/// A paused inspector owns only a bounded message snapshot, never a flow/body snapshot.
public struct SocketMessagesReading {
  private var snapshot: [SocketMessage]?
  public init() {}
  public var isPaused: Bool { snapshot != nil }
  public mutating func pause(messages: [SocketMessage], count: Int = 500, mib: Int = 4) {
    var bytes = 0
    var retained: [SocketMessage] = []
    for message in messages.suffix(max(0, count)).reversed() {
      guard bytes + message.retainedBytes <= mib * 1_024 * 1_024 else { break }
      retained.append(message)
      bytes += message.retainedBytes
    }
    snapshot = retained.reversed()
  }
  public mutating func resume() { snapshot = nil }
  public func messages(live: [SocketMessage]) -> [SocketMessage] { snapshot ?? live }
  public static func searchText(_ message: SocketMessage) -> String {
    (message.mqtt ?? []).map {
      [$0.packetType, $0.topic ?? "", ($0.topics ?? []).joined(separator: " "), $0.payloadText ?? "", $0.error ?? ""].joined(separator: " ")
    }.joined(separator: " ")
  }
  public static func filtered(_ messages: [SocketMessage], query: String, direction: Int) -> [SocketMessage] {
    messages.filter { message in
      guard !Task.isCancelled, direction == 0 || (direction == 1) == message.fromClient else { return false }
      return query.isEmpty || (message.text ?? "").localizedCaseInsensitiveContains(query)
        || searchText(message).localizedCaseInsensitiveContains(query)
    }
  }
}

public enum SocketMessagesExport {
  public static func encode(flow: CaptureFlow, messages: [SocketMessage], count: Int = 2000, perFlow: Int = 8, total: Int = 32) throws -> Data {
    struct Document: Encodable {
      let format = "StarRaft.SocketMessages"
      let version = 1
      let flowID: String
      let url: String
      let mappedURL: String?
      let connection: WebSocketInfo?
      let droppedMessages: Int
      let captureLimits: [String: Int]
      let messages: [SocketMessage]
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(Document(flowID: flow.id, url: flow.url, mappedURL: flow.mappedURL,
      connection: flow.webSocket, droppedMessages: flow.socketDroppedMessages ?? 0, captureLimits: ["messageBytes": SocketMessage.maximumBytes, "messagesPerConnection": count, "bytesPerConnection": perFlow << 20, "globalMessageBytes": total << 20], messages: messages))
  }
}

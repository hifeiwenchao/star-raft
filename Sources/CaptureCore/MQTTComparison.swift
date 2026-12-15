import Foundation

public struct MQTTComparison: Sendable {
  public let previousMessage: SocketMessage
  public let previousPacketIndex: Int
  public let comparison: CaptureComparison

  /// The input is a snapshot of one connection, in capture order (including coalesced packets).
  public static func compare(messages: [SocketMessage], messageID: String, packetIndex: Int,
    businessIDPath: String = "", ignoring keys: Set<String> = [],
    baseline: SocketMessage? = nil, baselineIndex: Int = 0) async throws -> Self {
    guard let selected = messages.lastIndex(where: { $0.id == messageID }),
      let packets = messages[selected].mqtt, packets.indices.contains(packetIndex),
      let topic = comparableTopic(packets[packetIndex]) else { throw Failure.invalidPublish }
    let current = packets[packetIndex]
    if let baseline {
      guard let options = baseline.mqtt, options.indices.contains(baselineIndex), comparableTopic(options[baselineIndex]) != nil,
        baseline.id != messageID || baselineIndex != packetIndex else { throw Failure.invalidPublish }
      return Self(previousMessage: baseline, previousPacketIndex: baselineIndex,
        comparison: CaptureComparison.comparePayloads(body(options[baselineIndex]), body(current), ignoring: keys))
    }
    let path = businessIDPath.trimmingCharacters(in: .whitespacesAndNewlines)
    let components = path.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
    let id = path.isEmpty ? nil : businessID(current, at: components)
    if !path.isEmpty && id == nil { throw Failure.missingID }

    for index in (0...selected).reversed() {
      let candidates = messages[index].mqtt ?? []
      let end = index == selected ? packetIndex : candidates.count
      for prior in (0..<end).reversed() {
        try Task.checkCancellation()
        let candidate = candidates[prior]
        guard let otherTopic = comparableTopic(candidate), otherTopic.utf8.elementsEqual(topic.utf8),
          id == nil || businessID(candidate, at: components) == id else { continue }
        let comparison = CaptureComparison.comparePayloads(body(candidate), body(current), ignoring: keys)
        try Task.checkCancellation()
        return Self(previousMessage: messages[index], previousPacketIndex: prior, comparison: comparison)
      }
    }
    throw Failure.noPrevious(filtered: !path.isEmpty)
  }

  private static func comparableTopic(_ packet: MQTTPacket) -> String? {
    guard packet.packetType == "PUBLISH", let topic = packet.topic, !topic.isEmpty,
      packet.payloadText != nil || packet.payloadBase64 != nil,
      packet.error == nil || (packet.error?.hasPrefix("MQTT payload preview truncated") == true && topic.utf8.count < 509) else { return nil }
    return topic
  }

  private static func body(_ packet: MQTTPacket) -> CapturedBody {
    CapturedBody(text: packet.payloadText, base64: packet.payloadBase64,
      byteCount: packet.payloadText?.utf8.count ?? Data(base64Encoded: packet.payloadBase64 ?? "")?.count ?? 0,
      truncated: packet.error != nil, mimeType: "application/octet-stream")
  }

  private static func businessID(_ packet: MQTTPacket, at components: [String]) -> Data? {
    guard packet.error == nil, let text = packet.payloadText,
      var value = try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed]) else { return nil }
    for key in components {
      if let field = (value as? [String: Any])?[key] { value = field }
      else if let array = value as? [Any], let index = Int(key), array.indices.contains(index) { value = array[index] }
      else { return nil }
    }
    guard value is String || value is NSNumber else { return nil }
    return try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed])
  }

  private enum Failure: LocalizedError {
    case invalidPublish, missingID, noPrevious(filtered: Bool)
    var errorDescription: String? {
      switch self {
      case .invalidPublish: return "这条消息缺少完整的 Topic 或可对比的 PUBLISH 负载。"
      case .missingID: return "当前负载中找不到指定的业务 ID。请检查 JSON 字段路径，例如 data.matchId。"
      case .noPrevious(let filtered): return filtered
        ? "当前连接保留的消息中，没有更早的同 Topic、同业务 ID 的 PUBLISH。"
        : "当前连接保留的消息中，没有更早的同 Topic 的 PUBLISH。"
      }
    }
  }
}

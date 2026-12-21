import Foundation

public enum CaptureSessionCodec {
  public static let maximumFileBytes = 128 * 1024 * 1024
  private struct Document: Codable {
    let version: Int
    let savedAt: Double
    let flows: [CaptureFlow]
  }
  private struct SessionError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
  }
  public static func data(for snapshot: [CaptureFlow], omitBodies: Bool = false) throws -> Data {
    let flows = omitBodies ? snapshot.map { original in
      var flow = original
      if let body = flow.requestBody, body.truncated || body.byteCount > 0 || body.retainedBytes > 0 {
        flow.requestBody?.discardPayload(reason: "omitted")
      }
      flow.responseBody = nil
      flow.socketMessages = nil
      return flow
    } : snapshot
    try validate(flows)
    let encoder = JSONEncoder()
    // Preserve the portable writer's compact text and Base64 representation on re-save.
    encoder.outputFormatting = .withoutEscapingSlashes
    let data = try encoder.encode(Document(version: 1, savedAt: Date().timeIntervalSince1970, flows: flows))
    guard data.count <= maximumFileBytes else { throw SessionError(message: "会话超过 128 MiB，请减少记录后重试。") }
    return data
  }
  public static func flows(from data: Data) throws -> [CaptureFlow] {
    guard data.count <= maximumFileBytes else { throw SessionError(message: "会话文件超过 128 MiB。") }
    let document: Document
    do { document = try JSONDecoder().decode(Document.self, from: data) }
    catch { throw SessionError(message: "会话文件格式无效或已损坏。") }
    guard document.version == 1 else { throw SessionError(message: "不支持此会话版本。") }
    guard validTime(document.savedAt) else { throw SessionError(message: "会话保存时间无效。") }
    try validate(document.flows)
    return document.flows
  }
  private static func validTime(_ value: Double) -> Bool {
    value.isFinite && abs(value) < 253_402_300_800
  }
  private static func validate(_ flows: [CaptureFlow]) throws {
    guard flows.count <= 20000 else { throw SessionError(message: "会话最多包含 20,000 条记录。") }
    var ids = Set<String>()
    var socketBytes = 0
    for flow in flows {
      guard (flow.annotation?.note.utf8.count ?? 0) <= CaptureAnnotation.maximumNoteBytes else {
        throw SessionError(message: "请求备注超过 4 KiB。")
      }
      guard !flow.id.isEmpty, ids.insert(flow.id).inserted else { throw SessionError(message: "会话含空记录编号或重复记录。") }
      guard (1...65535).contains(flow.port), validTime(flow.startedAt), flow.endedAt.map(validTime) ?? true else {
        throw SessionError(message: "会话包含无效端口或时间。")
      }
      for body in [flow.requestBody, flow.responseBody].compactMap({ $0 }) {
        guard body.byteCount >= 0, body.wireByteCount.map({ $0 >= 0 }) ?? true,
          body.text == nil || body.base64 == nil,
          body.base64.map({ Data(base64Encoded: $0) != nil }) ?? true else {
          throw SessionError(message: "会话包含无效正文或大小。")
        }
      }
      guard (flow.socketDroppedMessages ?? 0) >= 0,
        (flow.socketMessages?.count ?? 0) <= 10000 else { throw SessionError(message: "会话包含无效的 WebSocket 消息数量。") }
      if let socket = flow.webSocket {
        guard ["open", "closed"].contains(socket.state), socket.endedAt.map(validTime) ?? true,
          socket.closeCode.map({ (0...65535).contains($0) }) ?? true,
          (socket.subprotocol?.utf8.count ?? 0) <= 1024,
          (socket.closeReason?.utf8.count ?? 0) <= 4096 else {
          throw SessionError(message: "会话包含无效的 WebSocket 连接信息。")
        }
      }
      var messageIDs = Set<String>()
      var flowSocketBytes = 0
      for message in flow.socketMessages ?? [] {
        guard (message.annotation?.note.utf8.count ?? 0) <= CaptureAnnotation.maximumNoteBytes, !message.id.isEmpty, message.id.utf8.count <= 1024, messageIDs.insert(message.id).inserted,
          validTime(message.timestamp), ["text", "binary"].contains(message.kind), message.byteCount >= 0,
          message.text == nil || message.base64 == nil,
          message.base64.map({ $0.utf8.count <= SocketMessage.maximumBase64Bytes && (Data(base64Encoded: $0)?.count ?? Int.max) <= SocketMessage.maximumBytes }) ?? true,
          (message.text?.utf8.count ?? 0) <= SocketMessage.maximumBytes,
          (message.mqtt?.count ?? 0) <= 128 else {
          throw SessionError(message: "会话包含无效的 WebSocket 消息。")
        }
        for packet in message.mqtt ?? [] {
          guard !packet.packetType.isEmpty, packet.packetType.utf8.count <= 64,
            packet.qos.map({ (0...2).contains($0) }) ?? true,
            packet.packetID.map({ (1...65535).contains($0) }) ?? true,
            packet.payloadText == nil || packet.payloadBase64 == nil,
            packet.payloadBase64.map({ Data(base64Encoded: $0) != nil }) ?? true,
            (packet.topics?.count ?? 0) <= 128, packet.retainedBytes <= 131_072 else {
            throw SessionError(message: "会话包含无效的 MQTT 报文。")
          }
        }
        flowSocketBytes += message.retainedBytes
      }
      socketBytes += flowSocketBytes
      // Live capture has a separate, configurable budget. Imported sessions can
      // span more connections and are bounded by the document limit instead.
      guard flowSocketBytes <= 16 * 1024 * 1024 else {
        throw SessionError(message: "会话中单个连接的消息超过 16 MiB。")
      }
      guard socketBytes <= maximumFileBytes else {
        throw SessionError(message: "会话消息总量超过 128 MiB。")
      }
    }
  }
}

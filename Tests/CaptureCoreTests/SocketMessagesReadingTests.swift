import XCTest
@testable import CaptureCore

final class SocketMessagesReadingTests: XCTestCase {
  private func message(_ id: String, text: String = "hello", client: Bool = true) -> SocketMessage {
    SocketMessage(id: id, timestamp: 1, fromClient: client, kind: "text", text: text,
      byteCount: text.utf8.count, truncated: false)
  }
  func testPausedSnapshotSurvivesEvictionAndResumeUsesCurrentMessages() {
    var reading = SocketMessagesReading()
    reading.pause(messages: [message("old")])
    XCTAssertEqual(reading.messages(live: [message("new")]).map(\.id), ["old"])
    reading.resume()
    XCTAssertEqual(reading.messages(live: [message("new")]).map(\.id), ["new"])
    XCTAssertFalse(reading.isPaused)
  }
  func testSnapshotIsBoundedAndFilterSearchesMQTT() {
    var reading = SocketMessagesReading()
    reading.pause(messages: (0..<600).map { message(String($0)) })
    XCTAssertEqual(reading.messages(live: []).count, 500)
    var mqtt = message("mqtt", client: false)
    mqtt.mqtt = [MQTTPacket(packetType: "PUBLISH", topic: "sensor/room")]
    XCTAssertEqual(SocketMessagesReading.filtered([mqtt], query: "ROOM", direction: 2).map(\.id), ["mqtt"])
    XCTAssertTrue(SocketMessagesReading.filtered([mqtt], query: "ROOM", direction: 1).isEmpty)
  }
  func testPausedSnapshotAlsoEnforcesByteBudgetAndResumeReleasesSnapshot() {
    var reading = SocketMessagesReading()
    let large = String(repeating: "x", count: 1_024 * 1_024)
    reading.pause(messages: (0..<8).map { message(String($0), text: large) })
    let frozen = reading.messages(live: [])
    XCTAssertLessThanOrEqual(frozen.reduce(0) { $0 + $1.retainedBytes }, 4 * 1_024 * 1_024)
    XCTAssertEqual(frozen.last?.id, "7")
    reading.resume()
    XCTAssertTrue(reading.messages(live: []).isEmpty)
  }
  func testJSONExportPreservesCapturedBytesMQTTAndOmissionMetadata() throws {

    var flow = CaptureFlow.fixture(id: "ws")
    flow.socketDroppedMessages = 2
    flow.webSocket = WebSocketInfo(state: "closed", subprotocol: "mqtt", closeCode: 1000)
    var binary = message("b")
    binary.text = nil; binary.base64 = "AQI="; binary.truncated = true
    binary.mqtt = [MQTTPacket(packetType: "PUBLISH", topic: "room", payloadBase64: "AQI=")]
    let object = try XCTUnwrap(JSONSerialization.jsonObject(with: SocketMessagesExport.encode(flow: flow, messages: [binary])) as? [String: Any])
    XCTAssertEqual(object["droppedMessages"] as? Int, 2)
    let messages = try XCTUnwrap(object["messages"] as? [[String: Any]])
    XCTAssertEqual(messages.first?["base64"] as? String, "AQI=")
    XCTAssertEqual(messages.first?["truncated"] as? Bool, true)
    XCTAssertNotNil(object["captureLimits"])
    XCTAssertNil(object["requestHeaders"])
  }
}

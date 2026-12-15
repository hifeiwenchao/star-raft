import XCTest
@testable import CaptureCore

final class MQTTComparisonTests: XCTestCase {
  private func publish(_ text: String, topic: String = "match") -> MQTTPacket {
    MQTTPacket(packetType: "PUBLISH", topic: topic, payloadText: text)
  }

  private func frame(_ id: String, _ packets: MQTTPacket...) -> SocketMessage {
    SocketMessage(id: id, timestamp: 1, fromClient: false, kind: "binary", byteCount: 0,
      truncated: false, mqtt: packets)
  }

  func testPairsNestedBusinessIDAcrossFramesAndIgnoresNestedTimestamps() async throws {
    let messages = [
      frame("first", publish(#"{"data":{"id":7,"timestamp":1,"score":0,"old":null}}"#)),
      frame("second", publish(#"{"data":{"id":"7","score":9}}"#),
        publish(#"{"data":{"id":7}}"#, topic: "other"),
        publish(#"{"data":{"id":7,"timestamp":3,"score":1,"added":false}}"#))
    ]
    let result = try await MQTTComparison.compare(messages: messages, messageID: "second", packetIndex: 2,
      businessIDPath: "data.id", ignoring: ["timestamp"])
    XCTAssertEqual(result.previousMessage.id, "first")
    let rows = result.comparison.differences
    XCTAssertEqual(rows.map(\.field), ["负载/data/added", "负载/data/old", "负载/data/score"])
    XCTAssertEqual(rows.map(\.before), [nil, "null", "0"])
    XCTAssertEqual(rows.map(\.after), ["false", nil, "1"])
    let unfiltered = try await MQTTComparison.compare(messages: messages, messageID: "second", packetIndex: 2)
    XCTAssertEqual(unfiltered.previousMessage.id, "second")
    XCTAssertEqual(unfiltered.previousPacketIndex, 0)
  }

  func testNoPreviousNeverPairsWithSelfFutureOrControlPacket() async {
    let messages = [frame("one", MQTTPacket(packetType: "SUBSCRIBE", topic: "match"), publish("first"), publish("later"))]
    do {
      _ = try await MQTTComparison.compare(messages: messages, messageID: "one", packetIndex: 1)
      XCTFail("First publish must not have a baseline")
    } catch { XCTAssertTrue(error.localizedDescription.contains("更早")) }
    do {
      _ = try await MQTTComparison.compare(messages: messages, messageID: "one", packetIndex: 2, businessIDPath: "id")
      XCTFail("Invalid or absent ID must not fall back to unfiltered comparison")
    } catch { XCTAssertTrue(error.localizedDescription.contains("找不到")) }
  }

  func testAmbiguousTopicInOlderTruncatedPreviewCannotBecomeBaseline() async {
    let topic = String(repeating: "a", count: 509)
    var older = publish("old", topic: topic)
    older.error = "MQTT payload preview truncated to 4096 bytes"
    do {
      _ = try await MQTTComparison.compare(messages: [frame("both", older, publish("new", topic: topic))],
        messageID: "both", packetIndex: 1)
      XCTFail("A truncated topic prefix could match unrelated publications")
    } catch { XCTAssertTrue(error.localizedDescription.contains("更早")) }
  }

  func testBinaryPreviewNeverClaimsCompleteComparisonAfterTruncation() async throws {
    let packet = MQTTPacket(packetType: "PUBLISH", topic: "bytes", payloadBase64: "/w==",
      error: "MQTT payload preview truncated to 4096 bytes")
    let messages = [frame("one", packet, packet)]
    let result = try await MQTTComparison.compare(messages: messages, messageID: "one", packetIndex: 1)
    XCTAssertTrue(result.comparison.incompleteBody)
    XCTAssertTrue(result.comparison.differences.isEmpty)
  }
}

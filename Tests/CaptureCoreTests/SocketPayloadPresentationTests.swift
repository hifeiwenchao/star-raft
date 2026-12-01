import XCTest
@testable import CaptureCore

final class SocketPayloadPresentationTests: XCTestCase {
  func testBinaryDefaultsToHexAndTextDefaultsToText() {
    XCTAssertEqual(SocketPayloadPresentation.defaultFormat(text: nil), .hex)
    XCTAssertEqual(SocketPayloadPresentation.defaultFormat(text: "hello"), .text)
  }

  func testInvalidJSONKeepsOriginalAndExplainsFallback() {
    let value = SocketPayloadPresentation.prepare(text: "not-json", data: Data("not-json".utf8), format: .json)
    XCTAssertEqual(value.text, "not-json")
    XCTAssertEqual(value.notice, "非 JSON，展示原文")
    XCTAssertFalse(value.syntaxJSON)
  }

  func testValidJSONAndHexCurrentDisplayDifferFromOriginal() {
    let text = #"{"z":1,"a":true}"#
    let value = SocketPayloadPresentation.prepare(text: text, data: Data(text.utf8), format: .json)
    XCTAssertNotEqual(value.text, text)
    XCTAssertTrue(value.syntaxJSON)
    XCTAssertNil(value.notice)
    let hex = SocketPayloadPresentation.prepare(text: nil, data: Data([0, 255, 65]), format: .hex)
    XCTAssertEqual(hex.text, "00000000  00 FF 41")
    XCTAssertFalse(hex.syntaxJSON)
  }

  func testBinaryJSONDoesNotPretendToBeTextOrJSON() {
    let value = SocketPayloadPresentation.prepare(text: nil, data: Data([255]), format: .json)
    XCTAssertEqual(value.notice, "二进制消息无法解析为 JSON，请查看 Hex 或保存原始内容。")
    XCTAssertFalse(value.syntaxJSON)
  }
}

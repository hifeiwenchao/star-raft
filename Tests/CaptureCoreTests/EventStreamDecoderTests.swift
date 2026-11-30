import Foundation
import XCTest
@testable import CaptureCore

final class EventStreamDecoderTests: XCTestCase {
  func testSplitUTF8AndMultipleEventsPreserveOrder() throws {
    var decoder = EventStreamDecoder()
    let input = Data("{\"type\":\"请求\"}\n{\"type\":\"ready\"}\n".utf8)
    var events: [String] = []
    for byte in input {
      for record in try decoder.append(Data([byte])) {
        if case .event(let event) = record { events.append(event.type) }
      }
    }
    XCTAssertEqual(events, ["请求", "ready"])
  }

  func testInvalidLineDoesNotHideNextEvent() throws {
    var decoder = EventStreamDecoder()
    let records = try decoder.append(Data("not-json\n\n{\"type\":\"ready\"}\n".utf8))
    XCTAssertEqual(records.count, 2)
    guard case .diagnostic(let data) = records[0] else { return XCTFail("missing diagnostic") }
    XCTAssertEqual(String(decoding: data, as: UTF8.self), "not-json")
    guard case .event(let event) = records[1] else { return XCTFail("missing next event") }
    XCTAssertEqual(event.type, "ready")
  }

  func testLineLimitAppliesAcrossChunksAndWithNewline() throws {
    var decoder = EventStreamDecoder(maximumLine: 4)
    XCTAssertTrue(try decoder.append(Data("1234".utf8)).isEmpty)
    XCTAssertThrowsError(try decoder.append(Data("5".utf8)))
    var terminated = EventStreamDecoder(maximumLine: 4)
    XCTAssertThrowsError(try terminated.append(Data("12345\n".utf8)))
  }

  func testBatchedLinesLeaveOnlyIncompleteTailForNextAppend() throws {
    var decoder = EventStreamDecoder(maximumLine: 32)
    let records = try decoder.append(Data((String(repeating: "\n{\"type\":\"ready\"}\n", count: 2000) + "{\"type\":\"").utf8))
    XCTAssertEqual(records.count, 2000)
    for record in records {
      guard case .event(let event) = record else { return XCTFail("missing event") }
      XCTAssertEqual(event.type, "ready")
    }
    let tail = try decoder.append(Data("请求\"}\n".utf8))
    XCTAssertEqual(tail.count, 1)
    guard case .event(let event) = tail.first else { return XCTFail("missing tail") }
    XCTAssertEqual(event.type, "请求")
  }
}

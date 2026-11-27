import Foundation
import XCTest
@testable import CaptureCore

final class MappedFlowTests: XCTestCase {
  func testMappingTargetSurvivesEventsAndHARButRedactionCoversBothURLs() throws {
    var flow = CaptureFlow.fixture(url: "https://origin.test/api?token=private-origin", statusCode: 200)
    flow.mappedURL = "http://127.0.0.1:8000/v1/api?token=private-target"
    let decoded = try JSONDecoder().decode(CaptureFlow.self, from: JSONEncoder().encode(flow))
    XCTAssertEqual(decoded.url, flow.url)
    XCTAssertEqual(decoded.mappedURL, flow.mappedURL)
    let raw = String(decoding: try HARExporter.data(for: [flow]), as: UTF8.self)
    XCTAssertTrue(raw.contains("_starRaftMappedURL"))
    XCTAssertTrue(raw.contains("private-target"))
    let redacted = String(decoding: try HARExporter.data(for: [flow], redactSensitive: true), as: UTF8.self)
    XCTAssertFalse(redacted.contains("private-origin"))
    XCTAssertFalse(redacted.contains("private-target"))
    XCTAssertTrue(redacted.contains("127.0.0.1"))
  }
  func testOlderFlowSchemaHasNoMappingTarget() throws {
    let data = try JSONEncoder().encode(CaptureFlow.fixture())
    let flow = try JSONDecoder().decode(CaptureFlow.self, from: data)
    XCTAssertNil(flow.mappedURL)
  }
}

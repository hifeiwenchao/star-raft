import XCTest
@testable import CaptureCore

final class SessionEnvelopeTests: XCTestCase {
  func testPasswordAndIntegrity() throws {
    let content = try CaptureSessionCodec.data(for: [.fixture(id: "protected")])
    XCTAssertFalse(SessionEnvelope.encrypted(content))
    let password = "fixture-测试-🛶"
    var data = try SessionEnvelope.seal(content, password: password)
    XCTAssertTrue(SessionEnvelope.encrypted(data))
    XCTAssertNotEqual(data, try SessionEnvelope.seal(content, password: password))
    XCTAssertEqual(try SessionEnvelope.open(data, password: password), content)
    XCTAssertThrowsError(try SessionEnvelope.open(data, password: "wrong"))
    data[data.count - 1] ^= 1
    XCTAssertThrowsError(try SessionEnvelope.open(data, password: password))
    XCTAssertThrowsError(try SessionEnvelope.open(data.prefix(22), password: password))
  }
}

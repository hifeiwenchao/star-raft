import XCTest
@testable import CaptureCore

final class TextPreviewTests: XCTestCase {
  func testOrdinaryTextIsUnchanged() {
    let result = TextPreview.make("hello\n世界")
    XCTAssertEqual(result.text, "hello\n世界")
    XCTAssertFalse(result.truncated)
  }
  func testLargeSingleLineCannotReachTextLayoutWhole() {
    let result = TextPreview.make(String(repeating: "x", count: 1_048_576))
    XCTAssertLessThanOrEqual(result.text.utf8.count, 520)
    XCTAssertTrue(result.truncated)
  }
  func testUnicodeAndManyLinesStayBounded() {
    let source = String(repeating: String(repeating: "😀", count: 500) + "\n", count: 2000)
    let result = TextPreview.make(source)
    XCTAssertLessThanOrEqual(result.text.utf8.count, 9000)
    XCTAssertLessThanOrEqual(result.text.split(separator: "\n").count, 80)
    XCTAssertTrue(result.truncated)
    XCTAssertFalse(result.text.contains("�"))
  }
}

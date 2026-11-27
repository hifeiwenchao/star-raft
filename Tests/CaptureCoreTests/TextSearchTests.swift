import XCTest
@testable import CaptureCore

final class TextSearchTests: XCTestCase {
  func testFindsBeyondInitialPreviewAndBuildsBoundedHighlightedWindow() {
    let text = String(repeating: "a", count: 50_000) + "NEEDLE" + String(repeating: "b", count: 50_000)
    let result = TextSearch.find("needle", in: text)
    XCTAssertEqual(result.ranges, [NSRange(location: 50_000, length: 6)])
    let page = TextSearch.window(in: text, match: result.ranges[0])
    XCTAssertLessThanOrEqual(page.text.utf8.count, 8192)
    XCTAssertEqual((page.text as NSString).substring(with: page.highlight!), "NEEDLE")
  }

  func testUnicodeWindowDoesNotSplitSurrogatePairs() {
    let text = String(repeating: "😀", count: 3000) + "中文😀" + String(repeating: "😀", count: 3000)
    let result = TextSearch.find("中文😀", in: text)
    XCTAssertEqual(result.ranges.count, 1)
    let page = TextSearch.window(in: text, match: result.ranges[0])
    XCTAssertFalse(page.text.contains("�"))
    XCTAssertEqual((page.text as NSString).substring(with: page.highlight!), "中文😀")
    XCTAssertLessThanOrEqual(page.text.utf8.count, 8192)
  }

  func testEmptyQueryAndBoundedMatches() {
    XCTAssertTrue(TextSearch.find("", in: "abc").ranges.isEmpty)
    let result = TextSearch.find("a", in: "aaaa", maxMatches: 2)
    XCTAssertEqual(result.ranges.count, 2)
    XCTAssertTrue(result.limited)
  }
}

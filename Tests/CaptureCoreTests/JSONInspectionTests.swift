import XCTest
@testable import CaptureCore

final class JSONInspectionTests: XCTestCase {
  func testCopyValueUsesFullSourceAndRFC6901Pointers() throws {
    let long = String(repeating: "x", count: 2000)
    let source = "{\"a/b\":{\"~key\":[\"\(long)\",false,null]}}"
    XCTAssertEqual(JSONInspection.copyValue(pointer: "/a~1b/~0key/0", from: source), long)
    XCTAssertEqual(JSONInspection.copyValue(pointer: "/a~1b/~0key/1", from: source), "false")
    XCTAssertEqual(JSONInspection.copyValue(pointer: "/a~1b/~0key/2", from: source), "null")
    XCTAssertTrue(try XCTUnwrap(JSONInspection.copyValue(pointer: "/a~1b", from: source)).contains(long))
    XCTAssertNil(JSONInspection.copyValue(pointer: "/missing", from: source))
    XCTAssertNil(JSONInspection.copyValue(pointer: "/a~1b/~0key/99", from: source))
    XCTAssertEqual(JSONInspection.copyValue(pointer: "", from: "42"), "42")
  }
  func testObjectsAreSortedAndScalarTypesAreDistinct() throws {
    let result = try XCTUnwrap(JSONInspection.parse(#"{"z":null,"integer":1,"double":1.5,"boolean":true,"a":"hello"}"#))
    XCTAssertEqual(result.nodes.map(\.name), ["a", "boolean", "double", "integer", "z"])
    XCTAssertEqual(result.nodes.map(\.type), ["string", "bool", "double", "int", "null"])
    XCTAssertEqual(result.nodes.map(\.value), ["hello", "true", "1.5", "1", "null"])
    XCTAssertFalse(result.limited)
    XCTAssertTrue(result.formatted.contains("\n"))
  }

  func testArraysFragmentsAndEscapedPointerIdentity() throws {
    let array = try XCTUnwrap(JSONInspection.parse(#"[{"a/b":1,"a":{"b":2},"~":3},false]"#))
    XCTAssertEqual(array.nodes.map(\.name), ["0", "1"])
    let object = try XCTUnwrap(array.nodes[0].children)
    let slash = try XCTUnwrap(object.first { $0.name == "a/b" })
    let nested = try XCTUnwrap(object.first { $0.name == "a" }?.children?.first)
    XCTAssertNotEqual(slash.id, nested.id)
    XCTAssertTrue(slash.id.contains("~1"))
    let primitive = try XCTUnwrap(JSONInspection.parse("42"))
    XCTAssertEqual(primitive.nodes[0].name, "$")
    XCTAssertEqual(primitive.nodes[0].type, "int")
    XCTAssertEqual(JSONInspection.parse("null")?.nodes[0].type, "null")
    XCTAssertNil(JSONInspection.parse("invalid"))
  }

  func testNodeDepthAndDisplayedStringsAreBoundedButFormattedRetainsContent() throws {
    let long = String(repeating: "😀", count: 1000)
    let wide = "[" + (0..<3000).map { "\($0)" }.joined(separator: ",") + "]"
    let result = try XCTUnwrap(JSONInspection.parse(wide))
    XCTAssertLessThanOrEqual(result.nodes.count, 2000)
    XCTAssertTrue(result.limited)
    XCTAssertTrue(result.formatted.contains("2999"))
    let stringResult = try XCTUnwrap(JSONInspection.parse("{\"\(long)\":\"\(long)\"}"))
    XCTAssertLessThanOrEqual(stringResult.nodes[0].name.utf8.count, 512)
    XCTAssertLessThanOrEqual(stringResult.nodes[0].value.utf8.count, 512)
    XCTAssertTrue(stringResult.formatted.contains(long))
    let deep = String(repeating: "[", count: 60) + "0" + String(repeating: "]", count: 60)
    var nodes = try XCTUnwrap(JSONInspection.parse(deep)).nodes
    var depth = 0
    while !nodes.isEmpty {
      depth += 1
      XCTAssertLessThanOrEqual(depth, 32)
      nodes = nodes[0].children ?? []
    }
    XCTAssertTrue(JSONInspection.parse(deep)!.limited)
  }

  func testDeepWideInputCannotAmplifyFormattingMemory() throws {
    let source = String(repeating: "[", count: 200)
      + (0..<20_000).map { _ in "0" }.joined(separator: ",")
      + String(repeating: "]", count: 200)
    XCTAssertLessThan(source.utf8.count, 100_000)
    let result = try XCTUnwrap(JSONInspection.parse(source))
    XCTAssertTrue(result.formatted == source)
    XCTAssertLessThanOrEqual(result.formatted.utf8.count, source.utf8.count + 1024)
    XCTAssertTrue(result.limited)
  }
}

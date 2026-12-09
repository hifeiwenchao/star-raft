import Foundation
import XCTest
@testable import CaptureCore

final class RuleEnvironmentTests: XCTestCase {
  func testLegacyUpgradeAndAtomicEnvironmentSwitch() throws {
    let legacy = Data(#"{"includes":[{"id":"r","enabled":true,"location":"example.com"}]}"#.utf8)
    var settings = try JSONDecoder().decode(ProxySettings.self, from: legacy)
    XCTAssertEqual(settings.environmentNames, ["默认"])
    let original = settings.includes
    try settings.createEnvironment("开发", copyingCurrent: true)
    settings.includes = []
    settings.rewrites.append(RewriteRule(location: "local.test", key: "X-Test", value: "dev"))
    try settings.createEnvironment("测试", copyingCurrent: false)
    XCTAssertTrue(settings.rewrites.isEmpty)
    settings.selectEnvironment("开发")
    let encoded = try JSONEncoder().encode(settings)
    let root = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    XCTAssertEqual((root["rewrites"] as? [[String: Any]])?.first?["value"] as? String, "dev")
    XCTAssertEqual((root["includes"] as? [Any])?.count, 0)
    var loaded = try JSONDecoder().decode(ProxySettings.self, from: encoded)
    XCTAssertEqual(settings, loaded)
    XCTAssertThrowsError(try loaded.renameEnvironment("默认"))
    try loaded.renameEnvironment("联调")
    loaded.selectEnvironment("默认")
    XCTAssertEqual(loaded.includes, original)
    XCTAssertTrue(loaded.rewrites.isEmpty)
    loaded.selectEnvironment("联调")
    loaded.deleteCurrentEnvironment()
    XCTAssertFalse(loaded.environmentNames.contains("联调"))
    try loaded.validate()
  }

  func testRejectsConflictingHeaderResponseQueryAndInvalidJSON() {
    let invalid = [
      RewriteRule(location: "local.test", key: "Content-Length", value: "2"),
      RewriteRule(location: "local.test", key: "X-Test", value: "ok\r\nX-Bad: unsafe"),
      RewriteRule(location: "local.test", stage: .response, target: .query, key: "name"),
      RewriteRule(location: "local.test", target: .json, key: "/a~2b", value: "0"),
      RewriteRule(location: "local.test", target: .json, key: "/a", value: "unquoted")
    ]
    for rule in invalid { XCTAssertThrowsError(try ProxySettings(rewrites: [rule]).validate()) }
  }
}

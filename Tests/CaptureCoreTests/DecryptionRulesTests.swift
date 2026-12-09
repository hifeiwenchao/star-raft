import CaptureCore
import Foundation
import XCTest

final class DecryptionRulesTests: XCTestCase {
  func testMatchUsesOriginAndEncodedDirectoryBoundary() throws {
    let rule = try DecryptionLocation("https://API.example.com/private/*")
    for url in ["https://api.example.com/private/hello?x=1", "https://api.example.com:443/private/a%2Fb"] {
      XCTAssertTrue(rule.matches(try XCTUnwrap(URLComponents(string: url))))
    }
    for url in ["http://api.example.com/private/x", "https://api.example.com:9443/private/x",
                "https://api.example.com.evil.test/private/x", "https://api.example.com@elsewhere.test/private/x",
                "https://api.example.com/private2/x", "https://api.example.com/private%2Fx"] {
      XCTAssertFalse(rule.matches(try XCTUnwrap(URLComponents(string: url))))
    }
    let site = try DecryptionLocation("api.example.com")
    XCTAssertTrue(site.matches(try XCTUnwrap(URLComponents(string: "http://api.example.com:9999/all"))))
    XCTAssertFalse(site.matches(try XCTUnwrap(URLComponents(string: "https://new.api.example.com/all"))))
    let ipv6 = try DecryptionLocation("http://[::1]:8888/")
    XCTAssertTrue(ipv6.matches(try XCTUnwrap(URLComponents(string: "http://[::1]:8888/?asset=42"))))
    XCTAssertEqual(DecryptionRule.suggestedLocation(for: "https://user:secret@example.com/a%2Fb?q=2#secret"),
                   "https://example.com/a%2Fb")
    for invalid in ["https://*.test/*", "https://test/path*foo", "https://user@test/path", "test/path?k=1", "test:", "ftp://test/"] {
      XCTAssertThrowsError(try DecryptionLocation(invalid), invalid)
    }
  }

  func testPrivateAtomicFileKeepsOrderAndLastValidRules() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = DecryptionRuleFile(directory: directory)
    XCTAssertTrue(try file.read().isEmpty)
    let top = DecryptionRule(location: "https://example.test/v1/*", language: "javascript", script: "function decrypt() { return 123 }")
    let fallback = DecryptionRule(location: "https://example.test", script: "def decrypt(body, context): return body")
    var rules = [top, fallback]
    try file.save(rules)
    XCTAssertEqual(try file.read(), rules)
    let url = directory.appendingPathComponent("response-decryption.json")
    let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
    XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    rules[0].enabled = false
    rules.swapAt(0, 1)
    try file.save(rules)
    XCTAssertEqual(try file.read(), rules)
    XCTAssertThrowsError(try file.save([top, top]))
    XCTAssertThrowsError(try file.save([DecryptionRule(location: "example.test", language: "invalid")]))
    XCTAssertEqual(try file.read(), rules)
  }
}

import Foundation
import XCTest
@testable import CaptureCore

final class ProxySettingsTests: XCTestCase {
  func testMappingShadowingRequiresFullCoverageAndEnabledEarlierRule() {
    func rule(_ source: String, enabled: Bool = true) -> URLMappingRule {
      URLMappingRule(enabled: enabled, fromURL: source, toURL: "http://localhost/")
    }
    let broad = rule("https://*.example.com/api/*")
    let narrow = rule("https://api.example.com:443/api/items?x=1")
    var settings = ProxySettings(mappingEnabled: true, mappings: [broad, narrow])
    XCTAssertEqual(settings.shadowingMappingID(for: narrow), broad.id)
    settings.mappings[0].enabled = false
    XCTAssertNil(settings.shadowingMappingID(for: narrow))
    for source in ["http://*.example.com/api/*", "https://*.example.com:444/api/*", "https://example.com/api/*", "https://*.example.com/api/items?x=2", "https://*.example.com/api/items/extra*"] {
      settings.mappings = [rule(source), narrow]
      XCTAssertNil(settings.shadowingMappingID(for: narrow), source)
    }
  }

  func testMappingShadowingDoesNotConfuseOverlapWithCoverage() {
    let a = URLMappingRule(fromURL: "https://api.example.com/a?x=1", toURL: "http://localhost/")
    let b = URLMappingRule(fromURL: "https://*.example.com/a*", toURL: "http://localhost/")
    var settings = ProxySettings(mappingEnabled: true, mappings: [a, b])
    XCTAssertNil(settings.shadowingMappingID(for: b))
    settings.mappings = [b, a]
    XCTAssertEqual(settings.shadowingMappingID(for: a), b.id)
    settings.mappingEnabled = false
    XCTAssertNil(settings.shadowingMappingID(for: a))
  }

  func testMappingShadowingNormalizesRootDefaultPortAndHostOnly() {
    func check(_ earlier: String, _ later: String, _ expected: Bool) {
      let a = URLMappingRule(fromURL: earlier, toURL: "http://localhost/")
      let b = URLMappingRule(fromURL: later, toURL: "http://localhost/")
      let settings = ProxySettings(mappingEnabled: true, mappings: [a, b])
      XCTAssertEqual(settings.shadowingMappingID(for: b) != nil, expected, "\(earlier) → \(later)")
    }
    check("https://EXAMPLE.com.", "https://example.com:443/?x=1", true)
    check("https://example.com", "https://example.com/api", false)
    check("https://*.example.com/*", "https://*.api.example.com/a*", true)
    check("https://*.api.example.com/*", "https://*.example.com/a*", false)
    check("https://example.com/a?x=1", "https://example.com/a", false)
    check("https://example.com/a", "https://example.com/a*", false)
    check("https://example.com/%61*", "https://example.com/a", false)
  }
  func testDefaultsAndCodableRoundTrip() throws {
    let empty = ProxySettings()
    XCTAssertFalse(empty.mappingEnabled)
    XCTAssertTrue(empty.mappings.isEmpty)
    let value = ProxySettings(mappingEnabled: true, mappings: [URLMappingRule(fromURL: "https://*.example.com/api/*", toURL: "http://localhost:8081/new", preserveHost: true)], includes: [CaptureLocationRule(location: "https://*.example.com:*/api*")], excludes: [CaptureLocationRule(location: "127.0.0.1")])
    XCTAssertEqual(try JSONDecoder().decode(ProxySettings.self, from: JSONEncoder().encode(value)), value)
    XCTAssertNoThrow(try value.validate())
  }

  func testMappingAcceptsExactQueryAndValidIPPorts() {
    for source in ["http://example.com/a?x=1", "https://example.com:65535/", "http://[::1]:8080/api/*"] {
      XCTAssertNoThrow(try ProxySettings(mappings: [URLMappingRule(fromURL: source, toURL: "https://127.0.0.1/path?y=2")]).validate(), source)
    }
  }

  func testInvalidMappingPatternsAndDisabledRulesStillFail() {
    for source in ["", "example.com", "ftp://example.com", "https://user:pass@example.com/", "https://example.com/#secret", "https://*/", "https://foo.*.com/", "https://example.com/a*b", "https://example.com:0/", "https://example.com:65536/", "https://example.com:abc/", "https://example.com/?x=*"] {
      XCTAssertThrowsError(try ProxySettings(mappings: [URLMappingRule(enabled: false, fromURL: source, toURL: "https://example.com/")]).validate(), source)
    }
    XCTAssertThrowsError(try ProxySettings(mappings: [URLMappingRule(fromURL: "https://example.com/*", toURL: "https://example.com/*")]).validate())
  }

  func testRecordingLocationsValidateSupportedGrammar() {
    for location in ["example.com", "*.example.com", "127.0.0.1", "[::1]", "example.com:8080/api*", "https://example.com", "http://*.example.com:*/api/*", "https://[::1]:443/"] {
      XCTAssertNoThrow(try ProxySettings(includes: [CaptureLocationRule(location: location)]).validate(), location)
    }
    for location in ["", "*", "http://*", "ftp://example.com", "http://user@example.com", "example.com/#frag", "example.com:0", "example.com:65536", "example.com:abc", "foo.*.com", "example.com/a*b", "example.com?q=x", "http://example.com/?x=1", "example.com/**"] {
      XCTAssertThrowsError(try ProxySettings(excludes: [CaptureLocationRule(enabled: false, location: location)]).validate(), location)
    }
  }

  func testErrorsAreUserReadableChinese() {
    do {
      try ProxySettings(includes: [CaptureLocationRule(location: "*")]).validate()
      XCTFail("Expected invalid global wildcard")
    } catch {
      XCTAssertTrue(error.localizedDescription.contains("位置"))
    }
  }

  func testUnicodeLocationsRequireEncodedURLsBeforeEngineReceivesThem() {
    XCTAssertThrowsError(try ProxySettings(mappings: [URLMappingRule(fromURL: "https://example.com/*", toURL: "http://127.0.0.1/测试")]).validate())
    XCTAssertThrowsError(try ProxySettings(includes: [CaptureLocationRule(location: "例子.测试")]).validate())
    XCTAssertNoThrow(try ProxySettings(mappings: [URLMappingRule(fromURL: "https://xn--fsqu00a.xn--0zwm56d/*", toURL: "http://127.0.0.1/%E6%B5%8B%E8%AF%95")]).validate())
  }
}

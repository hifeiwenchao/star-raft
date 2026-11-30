import Foundation
import XCTest
@testable import CaptureCore

final class DebugSettingsTests: XCTestCase {
  func testDebugSettingsRoundTripAndLocalResponseDefaults() throws {
    let settings = ProxySettings(
      localMappings: [LocalMappingRule(fromURL: "https://*.example.com/api/*", filePath: "/tmp/响应.json")],
      breakpoints: [BreakpointRule(location: "https://*.example.com:*/api/*", onRequest: true, onResponse: true)],
      throttle: ThrottleSettings(enabled: true, latencyMilliseconds: 300, uploadBytesPerSecond: 64 * 1024, downloadBytesPerSecond: 192 * 1024))
    XCTAssertNoThrow(try settings.validate())
    XCTAssertEqual(try JSONDecoder().decode(ProxySettings.self, from: JSONEncoder().encode(settings)), settings)
    let local = try JSONDecoder().decode(LocalMappingRule.self, from: Data(#"{"id":"1","enabled":true,"fromURL":"https://example.com/*","filePath":"/tmp/file"}"#.utf8))
    XCTAssertEqual(local.statusCode, 200)
    XCTAssertEqual(local.contentType, "")
  }

  func testThrottleRejectsNegativeRatesAndExcessiveBounds() {
    for throttle in [
      ThrottleSettings(uploadBytesPerSecond: -1),
      ThrottleSettings(downloadBytesPerSecond: -1),
      ThrottleSettings(latencyMilliseconds: 60_001),
      ThrottleSettings(uploadBytesPerSecond: 1_073_741_825),
      ThrottleSettings(downloadBytesPerSecond: 1_073_741_825)
    ] {
      XCTAssertThrowsError(try ProxySettings(throttle: throttle).validate())
    }
    XCTAssertNoThrow(try ProxySettings(throttle: ThrottleSettings(enabled: true, latencyMilliseconds: 60_000, uploadBytesPerSecond: 1_073_741_824)).validate())
  }

  func testOldConfigurationsDefaultToInactiveDebugFeatures() throws {
    let data = Data(#"{"mappingEnabled":false,"mappings":[],"includes":[],"excludes":[]}"#.utf8)
    let settings = try JSONDecoder().decode(ProxySettings.self, from: data)
    let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any])
    XCTAssertEqual((encoded["localMappings"] as? [Any])?.count, 0)
    XCTAssertEqual((encoded["breakpoints"] as? [Any])?.count, 0)
    XCTAssertEqual((encoded["throttle"] as? [String: Any])?["enabled"] as? Bool, false)
  }

  func testRejectsInvalidDebugRules() throws {
    for fragment in [
      #""localMappings":[{"id":"1","enabled":true,"fromURL":"example.com","filePath":"/tmp/mock","statusCode":200,"contentType":""}]"#,
      #""localMappings":[{"id":"1","enabled":true,"fromURL":"https://example.com/*","filePath":"relative","statusCode":200,"contentType":""}]"#,
      #""localMappings":[{"id":"1","enabled":true,"fromURL":"https://example.com/*","filePath":"/tmp/mock","statusCode":99,"contentType":""}]"#,
      #""localMappings":[{"id":"1","enabled":true,"fromURL":"https://example.com/*","filePath":"/tmp/mock","statusCode":200,"contentType":"text/plain\r\nX-Foo: bad"}]"#,
      #""breakpoints":[{"id":"1","enabled":true,"location":"*","onRequest":true,"onResponse":false}]"#,
      #""breakpoints":[{"id":"1","enabled":true,"location":"example.com","onRequest":false,"onResponse":false}]"#,
      #""throttle":{"enabled":true,"latencyMilliseconds":-1,"uploadBytesPerSecond":0,"downloadBytesPerSecond":0}"#
    ] {
      let json = "{\"mappingEnabled\":false,\"mappings\":[],\"includes\":[],\"excludes\":[]," + fragment + "}"
      let settings = try JSONDecoder().decode(ProxySettings.self, from: Data(json.utf8))
      XCTAssertThrowsError(try settings.validate(), fragment)
    }
  }
}

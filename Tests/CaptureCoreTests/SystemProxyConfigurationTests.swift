import Foundation
import XCTest
@testable import CaptureCore

final class SystemProxyConfigurationTests: XCTestCase {
  func testInstallsBothProxiesAndPreservesOriginalFields() throws {
    let original: [String: Any] = ["HTTPEnable": 0, "HTTPProxy": "old.proxy", "HTTPPort": 3128, "ProxyAutoConfigEnable": 1, "ProxyAutoConfigURLString": "https://example.com/proxy.pac", "ProxyAutoDiscoveryEnable": 1, "SOCKSEnable": 1, "ExceptionsList": ["localhost", "*.internal"], "ExcludeSimpleHostnames": 1]
    let data = try PropertyListSerialization.data(fromPropertyList: original, format: .binary, options: 0)
    let installed = try SystemProxyConfiguration.installing(over: data, port: 8888)
    let result = try XCTUnwrap(PropertyListSerialization.propertyList(from: installed, format: nil) as? [String: Any])
    for prefix in ["HTTP", "HTTPS"] {
      XCTAssertEqual(result[prefix + "Enable"] as? Int, 1)
      XCTAssertEqual(result[prefix + "Proxy"] as? String, "127.0.0.1")
      XCTAssertEqual(result[prefix + "Port"] as? Int, 8888)
    }
    XCTAssertEqual(result["ExceptionsList"] as? [String], ["localhost", "*.internal"])
    XCTAssertEqual(result["ProxyAutoConfigURLString"] as? String, "https://example.com/proxy.pac")
    for key in ["ProxyAutoConfigEnable", "ProxyAutoDiscoveryEnable", "SOCKSEnable"] { XCTAssertEqual(result[key] as? Int, 0) }
    XCTAssertEqual(try PropertyListSerialization.propertyList(from: data, format: nil) as? NSDictionary, original as NSDictionary)
  }
  func testRestoreOwnershipUsesDictionaryValuesAndDetectsExternalChanges() throws {
    let installed = try SystemProxyConfiguration.installing(over: nil, port: 8080)
    var dict = try XCTUnwrap(PropertyListSerialization.propertyList(from: installed, format: nil) as? [String: Any])
    let xml = try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
    XCTAssertTrue(SystemProxyConfiguration.matches(current: xml, installed: installed))
    dict["HTTPPort"] = 7890
    let external = try PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0)
    XCTAssertFalse(SystemProxyConfiguration.matches(current: external, installed: installed))
    XCTAssertFalse(SystemProxyConfiguration.matches(current: nil, installed: installed))
  }
  func testRejectsInvalidPortsAndMalformedBackups() {
    XCTAssertThrowsError(try SystemProxyConfiguration.installing(over: nil, port: 0))
    XCTAssertThrowsError(try SystemProxyConfiguration.installing(over: nil, port: 65536))
    XCTAssertThrowsError(try SystemProxyConfiguration.installing(over: Data("bad".utf8), port: 8080))
    XCTAssertFalse(SystemProxyConfiguration.matches(current: Data(), installed: Data()))
  }
}

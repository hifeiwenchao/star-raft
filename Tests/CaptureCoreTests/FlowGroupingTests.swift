import XCTest
@testable import CaptureCore

final class FlowGroupingTests: XCTestCase {
  private func flow(_ id: String, host: String, url: String = "https://example.com/repeated") -> CaptureFlow {
    CaptureFlow(id: id, url: url, method: "GET", scheme: "https", host: host, path: "/repeated", port: 443, httpVersion: "HTTP/2", startedAt: 1, endedAt: nil, statusCode: nil, reason: nil, requestHeaders: [], responseHeaders: [], requestBody: nil, responseBody: nil, error: nil)
  }

  func testGroupsPreserveFirstDomainAndInputOrderWithoutMergingRequests() {
    let values = [flow("1", host: "API.Example.com"), flow("2", host: "other.com"), flow("3", host: "api.example.COM"), flow("4", host: "other.com")]
    let groups = FlowGrouping.groups(for: values)
    XCTAssertEqual(groups.map(\.id), ["api.example.com", "other.com"])
    XCTAssertEqual(groups.map(\.host), ["api.example.com", "other.com"])
    XCTAssertEqual(groups[0].flows.map(\.id), ["1", "3"])
    XCTAssertEqual(groups[1].flows.map(\.id), ["2", "4"])
    XCTAssertEqual(groups[0].flows.map(\.url), [values[0].url, values[2].url])
  }

  func testEmptyInputAndDistinctSubdomains() {
    XCTAssertTrue(FlowGrouping.groups(for: []).isEmpty)
    let groups = FlowGrouping.groups(for: [flow("a", host: "example.com"), flow("b", host: "api.example.com")])
    XCTAssertEqual(groups.count, 2)
  }
}

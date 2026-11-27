import XCTest
@testable import CaptureCore

final class FlowURLTreeTests: XCTestCase {
  func testDirectoryMappingUsesEncodedDisplayedPathAndDescendants() throws {
    let tree = FlowURLTree.nodes(for: [flow("a", "http://example.com:8000/a%2Fb/item?q=1")])
    XCTAssertEqual(tree[0].directoryMappingURL, "http://example.com:8000/*")
    let directory = try XCTUnwrap(tree[0].children?.first)
    XCTAssertEqual(directory.directoryMappingURL, "http://example.com:8000/a%2Fb/*")
    XCTAssertNil(directory.children?.first?.directoryMappingURL)
  }
  private func flow(_ id: String, _ url: String) -> CaptureFlow {
    CaptureFlow(id: id, url: url, method: "GET", scheme: "https", host: "example.com", path: "/", port: 443, httpVersion: "HTTP/2", startedAt: 1, endedAt: nil, statusCode: nil, reason: nil, requestHeaders: [], responseHeaders: [], requestBody: nil, responseBody: nil, error: nil)
  }

  func testOriginsDirectoriesAndIndependentRepeatedLeaves() {
    let input = [flow("a", "https://EXAMPLE.com/api/v1/items?q=one"), flow("b", "http://example.com/api"), flow("c", "https://example.com:8443/api"), flow("d", "https://example.com/api/v1/items?q=one")]
    let tree = FlowURLTree.nodes(for: input)
    XCTAssertEqual(tree.map(\.title), ["https://example.com", "http://example.com", "https://example.com:8443"])
    XCTAssertEqual(tree[0].requestCount, 2)
    let api = tree[0].children![0]
    XCTAssertEqual(api.title, "api")
    XCTAssertNil(api.flow)
    let leaves = api.children![0].children!
    XCTAssertEqual(leaves.map(\.title), ["items?q=one", "items?q=one"])
    XCTAssertEqual(leaves.map(\.id), ["flow:a", "flow:d"])
    XCTAssertNil(leaves[0].children)
    XCTAssertEqual(leaves[0].flow?.id, "a")
  }

  func testEncodedSlashesRootTrailingSlashAndStableDirectoryIDs() {
    let tree = FlowURLTree.nodes(for: [flow("a", "https://example.com/"), flow("b", "https://example.com/a%2Fb/item"), flow("c", "https://example.com/a%2Fb/?x=1")])
    XCTAssertEqual(tree[0].children![0].title, "/")
    let directory = tree[0].children![1]
    XCTAssertEqual(directory.title, "a%2Fb")
    XCTAssertEqual(directory.children!.map(\.title), ["item", "/?x=1"])
    let fresh = FlowURLTree.nodes(for: [flow("z", "https://example.com/a%2Fb/other")])
    XCTAssertEqual(directory.id, fresh[0].children![0].id)
  }

  func testDepthIsBoundedWithoutDroppingRequest() {
    let path = (0..<2000).map { "d\($0)" }.joined(separator: "/")
    var node = FlowURLTree.nodes(for: [flow("deep", "https://example.com/" + path)])[0]
    var directories = 0
    while let children = node.children {
      XCTAssertEqual(children.count, 1)
      directories += 1
      XCTAssertLessThanOrEqual(directories, 32)
      node = children[0]
    }
    XCTAssertEqual(node.flow?.id, "deep")
    XCTAssertTrue(node.title.hasSuffix("d1999"))
    XCTAssertEqual(node.requestCount, 1)
  }

  func testMappedRequestsUseDestinationTreeAndKeepOriginalIdentity() throws {
    var mapped = flow("mapped", "https://source.test/old/item?before=1")
    mapped.mappedURL = "http://172.16.249.196:8000/v1/app/group/catalog?after=2"
    let direct = flow("direct", "http://172.16.249.196:8000/v1/app/group/direct")
    let tree = FlowURLTree.nodes(for: [mapped, direct])
    XCTAssertEqual(tree.map(\.title), ["http://172.16.249.196:8000"])
    XCTAssertEqual(tree[0].requestCount, 2)
    let v1 = try XCTUnwrap(tree.first?.children?.first)
    let app = try XCTUnwrap(v1.children?.first)
    let group = try XCTUnwrap(app.children?.first)
    XCTAssertEqual(group.title, "group")
    XCTAssertEqual(group.children!.map(\.title), ["catalog?after=2", "direct"])
    let leaf = group.children![0]
    XCTAssertEqual(leaf.id, "flow:mapped")
    XCTAssertEqual(leaf.flow?.url, "https://source.test/old/item?before=1")
  }

  func testMappedRequestCanBeFoundByVisibleDestinationOrOriginalAddress() {
    var mapped = flow("mapped", "https://source.test/old/item")
    mapped.mappedURL = "http://172.16.249.196:8000/v1/app/group/catalog"
    for query in ["172.16.249.196", "/v1/app/group", "source.test"] {
      XCTAssertEqual(FlowActions.filter([mapped], query: query, method: "", status: "", host: "").map(\.id), ["mapped"])
    }
    XCTAssertEqual(FlowActions.filter([mapped], query: "", method: "", status: "", host: "172.16.249").map(\.id), ["mapped"])
  }

  func testArrivalOrderSurvivesResponsesAndFiltering() throws {
    let store = FlowStore()
    let first = flow("first", "https://example.com/group/first")
    let second = flow("second", "https://example.com/group/second")
    store.apply(CaptureEvent(type: "request", flow: first))
    store.apply(CaptureEvent(type: "request", flow: second))
    var completed = first
    completed.endedAt = 5
    completed.statusCode = 200
    store.apply(CaptureEvent(type: "response", flow: completed))
    let filtered = FlowActions.filter(store.flows, query: "group", method: "", status: "", host: "")
    let root = try XCTUnwrap(FlowURLTree.nodes(for: filtered).first)
    let directory = try XCTUnwrap(root.children?.first)
    XCTAssertEqual(directory.children?.map(\.id), ["flow:first", "flow:second"])
  }

  func testCachedNavigationDoesNotRetainCapturedPayloads() throws {
    var captured = flow("body", "https://example.com/item")
    captured.responseBody = CapturedBody(text: "payload", base64: nil, byteCount: 7, truncated: false, mimeType: "text/plain")
    captured.requestHeaders = [Header(name: "Authorization", value: "private")]
    let leaf = try XCTUnwrap(FlowURLTree.nodes(for: [captured]).first?.children?.first?.flow)
    XCTAssertEqual(leaf.id, captured.id)
    XCTAssertNil(leaf.responseBody)
    XCTAssertTrue(leaf.requestHeaders.isEmpty)
    XCTAssertEqual(captured.responseBody?.text, "payload")
  }
}

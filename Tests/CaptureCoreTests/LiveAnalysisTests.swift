import XCTest
@testable import CaptureCore

final class LiveAnalysisTests: XCTestCase {
  private func flow(_ id: String) -> CaptureFlow {
    CaptureFlow(id: id, url: "https://example.test/data", method: "GET", scheme: "https", host: "example.test",
      path: "/data", port: 443, httpVersion: "HTTP/2", startedAt: 1, endedAt: nil, statusCode: nil, reason: nil,
      requestHeaders: [], responseHeaders: [], requestBody: nil, responseBody: nil, error: nil)
  }
  private func record(_ id: Int) -> SocketJournal.Record {
    .init(flowID: "f", message: SocketMessage(id: String(id), timestamp: 1, fromClient: false, kind: "binary",
      byteCount: 10, truncated: false, mqtt: [.init(packetType: "PUBLISH", topic: "a/b", payloadText: "x\ny")]))
  }
  func testJournalPagingAndTornTail() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let journal = SocketJournal(directory: dir)
    XCTAssertTrue(record(1).matches("a/+"))
    XCTAssertFalse(record(1).matches("b/#"))
    for i in 0..<105 { try journal.append(record(i)) }
    try journal.close()
    let file = try XCTUnwrap(SocketJournal.files(in: dir).first)
    let writer = try FileHandle(forWritingTo: file)
    try writer.seekToEnd()
    try writer.write(contentsOf: Data("{\"flowID\":".utf8))
    try writer.close()
    let first = try SocketJournal.page(file, offset: 0)
    let second = try SocketJournal.page(file, offset: XCTUnwrap(first.next))
    XCTAssertNil(second.next)
    XCTAssertEqual((first.records + second.records).map(\.message.id), (0..<105).map(String.init))
    try journal.append(record(106))
    try journal.close()
    XCTAssertEqual(try SocketJournal.files(in: dir).count, 2)
  }
  func testJournalRotationAndExpiry() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let length = try JSONEncoder().encode(record(1)).count + 1
    let journal = SocketJournal(directory: dir, segmentLimit: length, quota: length * 2)
    let start = Date()
    for i in 0..<4 { try journal.append(record(i), now: start.addingTimeInterval(Double(i))) }
    let files = try SocketJournal.files(in: dir)
    XCTAssertEqual(try files.map { try SocketJournal.page($0, offset: 0).records.first?.message.id }, ["3", "2"])
    try journal.append(record(4), now: start.addingTimeInterval(8*86400))
    XCTAssertEqual(try SocketJournal.files(in: dir).count, 1)
    try journal.close()
  }
  func testHourlyRotation() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let journal = SocketJournal(directory: dir)
    try journal.append(record(0))
    try journal.append(record(1), now: Date().addingTimeInterval(3601))
    try journal.close()
    XCTAssertEqual(try SocketJournal.files(in: dir).count, 2)
  }
  func testGroupingAndPin() throws {
    var pin = flow("pin"), ws = flow("ws"), post = flow("post")
    pin.annotation = CaptureAnnotation(); pin.annotation?.isPinned = true
    ws.webSocket = WebSocketInfo(state: "open")
    post.method = "POST"
    let group = RequestGroups([pin, flow("1"), ws, post, flow("2")])
    XCTAssertEqual(group.rows.map(\.id), ["pin", "ws", "post", "2"])
    XCTAssertEqual(group.counts, ["2": 2])
    let store = FlowStore(maxCount: 2)
    for row in [pin, flow("1"), flow("2")] { store.apply(.init(type: "request", flow: row)) }
    XCTAssertEqual(store.flows.map(\.id), ["pin", "2"])
    XCTAssertEqual(try JSONDecoder().decode(CaptureFlow.self, from: JSONEncoder().encode(pin)).annotation?.isPinned, true)
  }
  func testStatsIdleAndRolling() {
    var rate = SocketTraffic()
    rate.add(bytes: 10, second: 5); rate.add(bytes: 8, second: 5)
    XCTAssertEqual(rate.series(ending: 5).last?.bytes, 18)
    rate.add(bytes: 1, second: 65)
    XCTAssertEqual(rate.peak, 2); XCTAssertEqual(rate.peakBytes, 18)
    XCTAssertEqual(rate.count, 3); XCTAssertEqual(rate.bytes, 19)
    XCTAssertEqual(rate.series(ending: 65).reduce(0) { $0 + $1.count }, 1)
    XCTAssertEqual(rate.series(ending: 125).last?.count, 0)
  }
  func testGrid() throws {
    let grid = try XCTUnwrap(JSONGrid(#"{"items":[{"id":10,"value":"=cmd"},{"id":2,"note":"a,b"}]}"#, path: "items"))
    XCTAssertEqual(grid.columns, ["id", "note", "value"])
    XCTAssertEqual(grid.indices(query: "", column: "id", ascending: true), [1, 0])
    XCTAssertEqual(grid.indices(query: "CMD", column: nil, ascending: false), [0])
    XCTAssertTrue(grid.csv([0, 1]).contains("\"'=cmd\""))
    XCTAssertNil(JSONGrid("[1,2]"))
  }
}

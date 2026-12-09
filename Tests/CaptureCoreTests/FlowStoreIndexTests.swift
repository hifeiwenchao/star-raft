import XCTest
@testable import CaptureCore

final class FlowStoreIndexTests: XCTestCase {
  func testUpdatesReachCorrectRowsAcrossPinnedMiddleAndEndEvictions() {
    let store = FlowStore(maxCount: 5)
    var retained = [CaptureFlow]()
    for n in 0..<100 {
      var flow = CaptureFlow.fixture(id: String(n))
      if n.isMultiple(of: 3) { flow.webSocket = .init(state: "open") }
      retained.append(flow)
      store.apply(.init(type: "request", flow: flow))
      if retained.count > 5 {
        let evicted = retained.remove(at: retained.firstIndex { $0.webSocket?.state != "open" } ?? 0)
        store.apply(.init(type: "response", flow: evicted))
      }
      for index in retained.indices {
        retained[index].statusCode = n * 10 + index
        store.apply(.init(type: "update", flow: retained[index]))
      }
      XCTAssertEqual(store.flows, retained)
    }
  }

  func testLaterSnapshotWithoutTransportMetadataPreservesObservedHandshake() {
    var handshake = CaptureFlow.fixture(id: "ws")
    handshake.socketDiagnostics = SocketDiagnostics(clientConnected: 1, clientTLS: 2,
      serverConnected: 3, serverTLS: 4, responseAt: 5)
    let store = FlowStore()
    store.apply(.init(type: "request", flow: handshake))
    store.apply(.init(type: "update", flow: .fixture(id: "ws")))
    XCTAssertEqual(store.flows.first?.socketDiagnostics, handshake.socketDiagnostics)
  }
}

import CaptureCore
import Foundation
import XCTest

final class SessionRecoveryTests: XCTestCase {
  func testAnnotationSurvivesLiveMergeAndLegacyCompatibleSession() throws {
    let store = FlowStore()
    var flow = CaptureFlow.fixture(id: "annotated")
    store.apply(.init(type: "request", flow: flow))
    var mark = CaptureAnnotation()
    mark.isFavorite = true
    mark.color = .blue
    mark.note = "重试时复现"
    XCTAssertTrue(store.annotate(flow.id, with: mark))
    flow.statusCode = 429
    store.apply(.init(type: "response", flow: flow))
    let restored = try CaptureSessionCodec.flows(from: CaptureSessionCodec.data(for: store.flows))
    XCTAssertEqual(restored.first?.annotation, mark)
    XCTAssertEqual(restored.first?.statusCode, 429)
    XCTAssertTrue(CaptureAnnotationFilter.marked(.blue).includes(restored.first?.annotation))
    XCTAssertTrue(CaptureAnnotationFilter.notes.includes(restored.first?.annotation))
    XCTAssertTrue(CaptureAnnotationFilter.favorites.includes(restored.first?.annotation))
    XCTAssertFalse(CaptureAnnotationFilter.marked(.red).includes(restored.first?.annotation))
    let unmarked = try CaptureSessionCodec.data(for: [flow])
    XCTAssertFalse(String(decoding: unmarked, as: UTF8.self).contains("\"annotation\""))
    XCTAssertNil(try CaptureSessionCodec.flows(from: unmarked).first?.annotation)
  }

  func testRecoveryExpiryPermissionsAndLateWritesAfterClear() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = SessionRecoveryFile(directory: directory)
    let first = CaptureFlow.fixture(id: "a")
    let second = CaptureFlow.fixture(id: "b")
    try await file.save([first], generation: 1)
    try await file.save([second], generation: 1)
    let snapshot = try await file.load()
    XCTAssertEqual(snapshot?.map(\.id), ["b"])
    let url = directory.appendingPathComponent("latest.starraft")
    let permissions = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
    XCTAssertEqual(permissions?.intValue, 0o600)
    try await file.discard(generation: 2)
    try await file.save([first], generation: 1)
    let afterClear = try await file.load()
    XCTAssertNil(afterClear)
    try await file.save([first], generation: 3)
    let expired = try await file.load(now: Date().addingTimeInterval(SessionRecoveryFile.retention + 10))
    XCTAssertNil(expired)
    XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
  }
}

extension SessionRecoveryTests {
  func testArchiveRotationAndGeneration() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = SessionRecoveryFile(directory: directory)
    for n in 1...7 {
      try await file.save([.fixture(id: "\(n)")], generation: 1)
      try await file.archive(generation: 1)
    }
    let before = try FileManager.default.contentsOfDirectory(atPath: directory.path)
    XCTAssertEqual(before.filter { $0.hasPrefix("archive-") }.count, 5)
    let expired = try await file.load(now: Date().addingTimeInterval(86401), retention: 86400)
    XCTAssertNil(expired)
    try await file.discard(generation: 2)
    try await file.clearArchives()
    try await file.save([.fixture(id: "late")], generation: 1)
    try await file.archive(generation: 1)
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
  }
}

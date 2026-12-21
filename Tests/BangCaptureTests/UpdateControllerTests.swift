import Foundation
import XCTest
@testable import BangCapture
@testable import CaptureCore

final class UpdateControllerTests: XCTestCase {
  @MainActor
  private func waitUntil(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(3)
    while !condition() {
      if ContinuousClock.now >= deadline { throw URLError(.timedOut) }
      try await Task.sleep(for: .milliseconds(1))
    }
  }

  @MainActor
  func testLateUpdateProcessLeavesRunningInstancesProxyJournalAlone() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let journal = root.appendingPathComponent("system-proxy-backup.plist")
    let original = Data("belongs to the previous process".utf8)
    try original.write(to: journal)
    let suite = "StarRaft-Handoff-\(UUID().uuidString)"
    let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let late = AppStore(preferences: preferences, certificateDirectory: root, waitForUpdateHandoff: true)
    defer { late.shutdown() }
    let allowed = await late.prepareToQuit()
    XCTAssertTrue(allowed)
    XCTAssertFalse(late.localProxyRestoreNeeded)
    XCTAssertEqual(try Data(contentsOf: journal), original)

    // A confirmed successor must still recover the proxy before starting capture.
    let accepted = AppStore(preferences: preferences, certificateDirectory: root, waitForUpdateHandoff: true)
    defer { accepted.shutdown() }
    accepted.startCaptureOnLaunch()
    try await waitUntil { !accepted.localCaptureBusy }
    XCTAssertTrue(accepted.localProxyRestoreNeeded)
    XCTAssertEqual(accepted.state, .stopped)
  }

  @MainActor
  func testQuitBlocksInstallOnProxyRecoveryErrorAndCanRetryAfterFailedInstall() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let journal = root.appendingPathComponent("system-proxy-backup.plist")
    try Data("invalid".utf8).write(to: journal)
    let suite = "StarRaft-Quit-\(UUID().uuidString)"
    let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let store = AppStore(preferences: preferences, certificateDirectory: root)
    defer { store.shutdown() }
    let blocked = await store.prepareToQuit {
      XCTFail("Unrestored proxy must block installation")
      return true
    }
    XCTAssertFalse(blocked)
    XCTAssertTrue(store.localProxyRestoreNeeded)
    try FileManager.default.removeItem(at: journal)
    var attempts = 0
    let failed = await store.prepareToQuit {
      XCTAssertFalse(store.localProxyRestoreNeeded)
      attempts += 1
      return false
    }
    XCTAssertFalse(failed)
    XCTAssertEqual(attempts, 1)
    let accepted = await store.prepareToQuit { true }
    XCTAssertTrue(accepted)
  }

  @MainActor
  private func controller(prepare: @escaping UpdateController.Prepare, quit: @escaping @MainActor () -> Void)
    async throws -> UpdateController {
    let suite = "StarRaft-UpdateTests-\(UUID().uuidString)"
    let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
    addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
    preferences.set(false, forKey: "updates.auto")
    let release = ReleaseUpdate(version: "1.0.2", releaseDate: "2026-12-20", releaseNotes: [], size: 3,
      file: "test.dmg", url: URL(fileURLWithPath: "/nonexistent"), sha256: "")
    let controller = UpdateController(defaults: preferences, lookup: { _, _ in release },
                                      prepare: prepare, requestQuit: quit)
    controller.check(manual: false)
    try await waitUntil {
      if case .available = controller.state { return true }
      return false
    }
    return controller
  }

  private func staged() throws -> (URL, PreparedAppUpdate) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let original = root.appendingPathComponent("Test.app")
    try FileManager.default.createDirectory(at: original, withIntermediateDirectories: true)
    addTeardownBlock { try FileManager.default.removeItem(at: root) }
    let workspace = try UpdateWorkspace(installed: original)
    try FileManager.default.createDirectory(at: workspace.staged, withIntermediateDirectories: false)
    try Data("updated".utf8).write(to: workspace.staged.appendingPathComponent("new"))
    let update = try PreparedAppUpdate(workspace: workspace) { url in
      _ = try Data(contentsOf: url.appendingPathComponent("new"))
    }
    return (original, update)
  }

  @MainActor
  func testUpdateRequestsQuitOnceAndOnlyReplacesWhenQuitApproved() async throws {
    let (original, update) = try staged()
    var requests = 0
    let controller = try await controller(prepare: { _, progress in
      progress(0.5)
      return update
    }, quit: { requests += 1 })
    controller.install()
    controller.install()
    try await waitUntil { requests > 0 }
    XCTAssertEqual(requests, 1)
    XCTAssertFalse(FileManager.default.fileExists(atPath: original.appendingPathComponent("new").path))
    controller.beginQuit()
    var opened: URL?
    let approved = await controller.installPending { url in opened = url }
    XCTAssertTrue(approved)
    XCTAssertEqual(opened?.path, original.path)
    XCTAssertEqual(try Data(contentsOf: original.appendingPathComponent("new")), Data("updated".utf8))
  }

  @MainActor
  func testCancelSavingDoesNotInstallDuringNextOrdinaryQuit() async throws {
    let (original, update) = try staged()
    var requested = false
    let controller = try await controller(prepare: { _, _ in update }, quit: { requested = true })
    controller.install()
    try await waitUntil { requested }
    controller.beginQuit()
    controller.quitCancelled()
    guard case .available = controller.state else { return XCTFail("Retry should be available") }
    controller.beginQuit()
    let approved = await controller.installPending { _ in XCTFail("Cancelled installation relaunched") }
    XCTAssertTrue(approved)
    XCTAssertFalse(FileManager.default.fileExists(atPath: original.appendingPathComponent("new").path))
  }

  @MainActor
  func testLaunchFailureAbortsQuitAndKeepsExistingApp() async throws {
    let (original, update) = try staged()
    var requested = false
    let controller = try await controller(prepare: { _, _ in update }, quit: { requested = true })
    controller.install()
    try await waitUntil { requested }
    controller.beginQuit()
    let approved = await controller.installPending { _ in throw CocoaError(.executableLoad) }
    XCTAssertFalse(approved)
    controller.quitCancelled()
    guard case .failed = controller.state else { return XCTFail("Installer error was hidden") }
    XCTAssertFalse(FileManager.default.fileExists(atPath: original.appendingPathComponent("new").path))
  }

  @MainActor
  func testCancelBeforeDownloadCompletesNeverRequestsQuit() async throws {
    let (_, update) = try staged()
    let controller = try await controller(prepare: { _, _ in update },
      quit: { XCTFail("Cancellation should suppress late results") })
    controller.install()
    controller.cancel()
    controller.beginQuit()
    _ = await controller.installPending { _ in XCTFail("Cancelled installation relaunched") }
    guard case .available = controller.state else { return XCTFail("Expected update details") }
  }

  @MainActor
  func testFailedVerificationDoesNotRequestQuit() async throws {
    let controller = try await controller(prepare: { _, progress in
      progress(1)
      throw AppUpdateError.signature
    }, quit: { XCTFail("Verification failure must leave the running app alone") })
    controller.install()
    try await waitUntil {
      if case .failed = controller.state { return true }
      return false
    }
    controller.beginQuit()
    let approved = await controller.installPending { _ in XCTFail("Invalid package reached installation") }
    XCTAssertTrue(approved)
  }

  @MainActor
  func testOrdinaryQuitWaitsForCancelledExtractionToCleanUp() async throws {
    let (app, update) = try staged()
    let marker = app.appendingPathComponent("extracting")
    let controller = try await controller(prepare: { _, _ in
      try Data().write(to: marker)
      defer { try? FileManager.default.removeItem(at: marker) }
      do { try await Task.sleep(for: .seconds(3)) } catch is CancellationError {}
      // The disk image tool finishes detaching even after its owning task was cancelled.
      await Task.detached { try? await Task.sleep(for: .milliseconds(20)) }.value
      return update
    }, quit: { XCTFail("Cancelled update must not cause another quit") })
    controller.install()
    try await waitUntil { FileManager.default.fileExists(atPath: marker.path) }
    controller.cancel()
    controller.beginQuit()
    let approved = await controller.installPending { _ in XCTFail("Cancelled installer ran") }
    XCTAssertTrue(approved)
    XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
  }
}

import Foundation
import XCTest
@testable import CaptureCore

final class AppUpdateTests: XCTestCase {
  private let files = FileManager.default
  private var root: URL!
  private var installed: URL { root.appendingPathComponent("重命名的 星舟.app", isDirectory: true) }

  override func setUpWithError() throws {
    root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try Self.makeApp(installed, version: "1.0.1")
  }

  override func tearDownWithError() throws { try files.removeItem(at: root) }

  private static func makeApp(_ url: URL, version: String) throws {
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    try Data(version.utf8).write(to: url.appendingPathComponent("version"))
  }

  private static func version(_ url: URL) throws -> String {
    try String(contentsOf: url.appendingPathComponent("version"), encoding: .utf8)
  }

  private func prepare() throws -> PreparedAppUpdate {
    let workspace = try UpdateWorkspace(installed: installed)
    try Self.makeApp(workspace.staged, version: "1.0.2")
    return try PreparedAppUpdate(workspace: workspace) { url in
      guard try Self.version(url) == "1.0.2" else { throw CocoaError(.fileReadCorruptFile) }
    }
  }

  func testSwapsInPlaceAndRelaunchesFromOriginalPath() async throws {
    let update = try prepare()
    let original = installed
    let staged = await update.workspace.staged
    let image = staged.deletingLastPathComponent().appendingPathComponent("test.dmg")
    try Data("download".utf8).write(to: image)
    XCTAssertEqual(try Self.version(original), "1.0.1")
    try await update.install { url in
      XCTAssertEqual(url, original)
      XCTAssertEqual(try Self.version(url), "1.0.2")
      XCTAssertEqual(try Self.version(staged), "1.0.1")
    }
    XCTAssertEqual(try Self.version(installed), "1.0.2")
    XCTAssertFalse(files.fileExists(atPath: staged.deletingLastPathComponent().path))
    do {
      try await update.install { _ in XCTFail("Cannot install twice") }
      XCTFail("Updated path was exchanged again")
    } catch {}
    XCTAssertEqual(try Self.version(installed), "1.0.2")
  }

  func testLaunchFailureRestoresOriginalBundle() async throws {
    let update = try prepare()
    do {
      try await update.install { url in
        XCTAssertEqual(try Self.version(url), "1.0.2")
        throw CocoaError(.executableLoad)
      }
      XCTFail("Expected launch failure")
    } catch { XCTAssertEqual(error as? AppUpdateError, .launch) }
    XCTAssertEqual(try Self.version(installed), "1.0.1")
  }

  func testDecliningQuitRemovesOnlyTheStagedCopy() async throws {
    var update: PreparedAppUpdate? = try prepare()
    let folder = await update?.workspace.directory
    let directory = try XCTUnwrap(folder)
    update = nil
    XCTAssertFalse(files.fileExists(atPath: directory.path))
    XCTAssertEqual(try Self.version(installed), "1.0.1")
  }

  func testTranslocatedAndNonBundlePathsCannotBeUpdated() throws {
    let translocated = root.appendingPathComponent("AppTranslocation/isolated/星舟.app")
    try Self.makeApp(translocated, version: "1.0.1")
    for location in [translocated, try XCTUnwrap(root)] {
      XCTAssertThrowsError(try UpdateWorkspace(installed: location)) {
        XCTAssertEqual($0 as? AppUpdateError, .location)
      }
    }
  }

  func testRechecksStagedContentsAfterWaitingForQuit() async throws {
    let update = try prepare()
    let staged = await update.workspace.staged
    try Data("tampered".utf8).write(to: staged.appendingPathComponent("version"))
    do {
      try await update.install { _ in XCTFail("Changed update must not run") }
      XCTFail("Expected revalidation failure")
    } catch {}
    XCTAssertEqual(try Self.version(installed), "1.0.1")
  }

  func testDoesNotOverwriteAnotherInstallationOrFollowLinks() async throws {
    let update = try prepare()
    let moved = root.appendingPathComponent("moved.app")
    try files.moveItem(at: installed, to: moved)
    try Self.makeApp(installed, version: "2.0.0")
    do {
      try await update.install { _ in XCTFail("A different app is now installed") }
      XCTFail("Replacement of unrelated app")
    } catch { XCTAssertEqual(error as? AppUpdateError, .changed) }
    XCTAssertEqual(try Self.version(installed), "2.0.0")
    let link = root.appendingPathComponent("link.app")
    try files.createSymbolicLink(at: link, withDestinationURL: installed)
    XCTAssertThrowsError(try UpdateWorkspace(installed: link))
    let workspace = try UpdateWorkspace(installed: installed)
    try files.createSymbolicLink(at: workspace.staged, withDestinationURL: moved)
    XCTAssertThrowsError(try PreparedAppUpdate(workspace: workspace) { _ in })
  }

  func testRollbackDoesNotOverwriteThirdPartyReplacement() async throws {
    let update = try prepare()
    let other = root.appendingPathComponent("other.app")
    let staged = await update.workspace.staged
    defer { try? files.removeItem(at: staged.deletingLastPathComponent()) }
    do {
      try await update.install { url in
        try FileManager.default.moveItem(at: url, to: other)
        try Self.makeApp(url, version: "2.0.0")
        throw CocoaError(.executableLoad)
      }
      XCTFail("Expected recovery failure")
    } catch { XCTAssertEqual(error as? AppUpdateError, .recovery(staged.path)) }
    XCTAssertEqual(try Self.version(installed), "2.0.0")
    XCTAssertEqual(try Self.version(staged), "1.0.1")
  }
}

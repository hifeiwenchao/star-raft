import Foundation
import XCTest
@testable import CaptureCore

final class UpdatePackageTests: XCTestCase {
  private let files = FileManager.default
  private var folder: URL!
  private var app: URL { folder.appendingPathComponent("星舟.app", isDirectory: true) }
  private var info: URL { app.appendingPathComponent("Contents/Info.plist") }
  private let team = "AB12CD34EF"

  override func setUpWithError() throws {
    folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let directory = app.appendingPathComponent("Contents/MacOS")
    try files.createDirectory(at: directory, withIntermediateDirectories: true)
    try files.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: directory.appendingPathComponent("StarRaft"))
    try writeInfo()
  }

  override func tearDownWithError() throws { try files.removeItem(at: folder) }

  private func writeInfo(_ changes: [String: String] = [:]) throws {
    var values = ["CFBundleIdentifier": "com.feiwenchao.star-raft", "CFBundleShortVersionString": "1.0.2",
                  "CFBundleVersion": "1.0.2", "CFBundleExecutable": "StarRaft", "LSMinimumSystemVersion": "14.0"]
    values.merge(changes) { _, new in new }
    try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0).write(to: info)
  }

  func testOnlyNewerStableVersionsAndRealTeamIdentifiersAreAllowed() throws {
    for version in ["1.0.1", "1.0.0", "1.0.2-beta", "1.0.2/../"] {
      XCTAssertThrowsError(try UpdatePackage(current: "1.0.1", version: version, team: team))
    }
    for invalid in ["", "adhoc", "ab12cd34ef", "AB12CD34EF\" or true"] {
      XCTAssertThrowsError(try UpdatePackage(current: "1.0.1", version: "1.0.2", team: invalid))
    }
    XCTAssertNoThrow(try UpdatePackage(current: "1.9.9", version: "1.10.0", team: team))
  }

  func testBundleMetadataAndOSMustMatchBeforeCheckingSignature() throws {
    let package = try UpdatePackage(current: "1.0.1", version: "1.0.2", team: team)
    for changes in [["CFBundleIdentifier": "other.application"], ["CFBundleVersion": "2.0.0"],
                    ["CFBundleShortVersionString": "1.0.1"], ["CFBundleExecutable": "Other"],
                    ["LSMinimumSystemVersion": "999.0"], ["LSMinimumSystemVersion": "14.a"]] {
      try writeInfo(changes)
      XCTAssertThrowsError(try package.verify(app)) {
        XCTAssertEqual($0 as? AppUpdateError, .incompatible, "\(changes)")
      }
    }
  }

  func testMatchingMetadataCannotSubstituteForSigningAndNotarization() throws {
    let package = try UpdatePackage(current: "1.0.1", version: "1.0.2", team: team)
    XCTAssertThrowsError(try package.verify(app)) {
      XCTAssertEqual($0 as? AppUpdateError, .signature)
    }
    let binary = app.appendingPathComponent("Contents/MacOS/StarRaft")
    try Data("not an executable".utf8).write(to: binary, options: .atomic)
    XCTAssertThrowsError(try package.verify(app)) {
      XCTAssertEqual($0 as? AppUpdateError, .incompatible)
    }
  }

  func testMetadataAndExecutableMustBeRegularFilesInsideTheBundle() throws {
    let package = try UpdatePackage(current: "1.0.1", version: "1.0.2", team: team)
    for file in [info, app.appendingPathComponent("Contents/MacOS/StarRaft")] {
      let outside = folder.appendingPathComponent(file.lastPathComponent)
      try files.moveItem(at: file, to: outside)
      try files.createSymbolicLink(at: file, withDestinationURL: outside)
      XCTAssertThrowsError(try package.verify(app)) {
        XCTAssertEqual($0 as? AppUpdateError, .incompatible)
      }
      try files.removeItem(at: file)
      try files.moveItem(at: outside, to: file)
    }
  }

  func testInstalledBundleChangedInPlaceDuringDownload() throws {
    let package = try UpdatePackage(current: "1.0.1", version: "1.0.2", team: team)
    try writeInfo(["CFBundleShortVersionString": "1.0.1", "CFBundleVersion": "1.0.1"])
    XCTAssertNoThrow(try package.checkInstalledVersion(at: app))
    try writeInfo(["CFBundleShortVersionString": "1.0.3", "CFBundleVersion": "1.0.3"])
    XCTAssertThrowsError(try package.checkInstalledVersion(at: app)) {
      XCTAssertEqual($0 as? AppUpdateError, .changed)
    }
  }

  func testDiskImageCopiesOnlyTheExpectedBundleAndRejectsLinkedApps() throws {
    let source = folder.appendingPathComponent("volume")
    try files.createDirectory(at: source, withIntermediateDirectories: false)
    let bundle = source.appendingPathComponent("星舟.app")
    let destination = folder.appendingPathComponent("new.app")
    try files.createSymbolicLink(at: bundle, withDestinationURL: app)
    XCTAssertThrowsError(try UpdateDiskImage.copyApplication(from: source, to: destination))
    XCTAssertFalse(files.fileExists(atPath: destination.path))
    try files.removeItem(at: bundle)
    try files.copyItem(at: app, to: bundle)
    try files.createSymbolicLink(at: source.appendingPathComponent("Applications"),
      withDestinationURL: URL(fileURLWithPath: "/Applications"))
    try UpdateDiskImage.copyApplication(from: source, to: destination)
    XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("Contents/Info.plist")), try Data(contentsOf: info))
    XCTAssertFalse(files.fileExists(atPath: destination.appendingPathComponent("Applications").path))
  }
}

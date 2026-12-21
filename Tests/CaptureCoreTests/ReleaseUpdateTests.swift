import Foundation
import XCTest
@testable import CaptureCore

private let fixtureHash = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
private let fixture = """
{"version":"1.10.0","releaseDate":"2026-12-15","releaseNotes":["性能优化"],"platforms":{
"macos-x64":{"file":"StarRaft-1.10.0-macos-x64.dmg","size":3,"sha256":"\(fixtureHash)"},
"macos-arm64":{"file":"StarRaft-1.10.0-macos-arm64.dmg","size":3,"sha256":"\(fixtureHash)"}}}
"""

private final class UpdateStub: URLProtocol {
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    let url = request.url!
    let body = Data((url.pathExtension == "json" ? fixture : "abc").utf8)
    let status = url.path.contains("missing") ? 404 : 200
    let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
      headerFields: ["Content-Length": String(body.count)])!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: body)
    client?.urlProtocolDidFinishLoading(self)
  }
  override func stopLoading() {}
}

final class ReleaseUpdateTests: XCTestCase {
  private let source = "https://updates.example.org/app/latest.json"

  func testDownloadRemainsOnVersionOfferedEvenIfLatestChanges() throws {
    let update = try XCTUnwrap(ReleaseUpdate.parse(Data(fixture.utf8), source: ReleaseUpdate.defaultSource,
      currentVersion: "1.9.9", platform: "macos-arm64"))
    XCTAssertEqual(update.url.absoluteString,
      "https://github.com/hifeiwenchao/star-raft/releases/download/v1.10.0/StarRaft-1.10.0-macos-arm64.dmg")
  }

  func testVersionAndArchitecture() throws {
    for platform in ["macos-x64", "macos-arm64"] {
      let update = try XCTUnwrap(ReleaseUpdate.parse(Data(fixture.utf8), source: source,
        currentVersion: "1.9.9", platform: platform))
      XCTAssertEqual(update.url.absoluteString, "https://updates.example.org/app/StarRaft-1.10.0-\(platform).dmg")
      XCTAssertEqual(update.releaseNotes, ["性能优化"])
      for version in ["1.10.0", "2.0.0"] {
        XCTAssertNil(try ReleaseUpdate.parse(Data(fixture.utf8), source: source, currentVersion: version, platform: platform))
      }
    }
  }

  func testRejectsInvalidManifestAndSources() {
    for invalid in ["http://example.org/file", "file:///tmp/a", "https://user:secret@example.org/file", "https://"] {
      XCTAssertFalse(ReleaseUpdate.validSource(invalid))
    }
    for (original, replacement) in [("1.10.0", "01.10.0"), ("1.10.0", "1.11.0-beta"), ("StarRaft-", "../"),
      (fixtureHash, "wrong"), ("\"size\":3", "\"size\":0")] {
      let data = Data(fixture.replacingOccurrences(of: original, with: replacement).utf8)
      XCTAssertThrowsError(try ReleaseUpdate.parse(data, source: source, currentVersion: "1.0.0", platform: "macos-x64"))
    }
  }

  func testCheckAndDownloadPreservesExistingPackage() async throws {
    let config = ReleaseUpdate.sessionConfiguration()
    config.protocolClasses = [UpdateStub.self]
    let result = try await ReleaseUpdate.checkManifest(source: source, currentVersion: "1.9.9", configuration: config)
    let update = try XCTUnwrap(result)
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let old = directory.appendingPathComponent(update.file)
    try Data("existing".utf8).write(to: old)
    let downloaded = try await update.download(to: directory, configuration: config) { _ in }
    XCTAssertEqual(try Data(contentsOf: old), Data("existing".utf8))
    XCTAssertEqual(try Data(contentsOf: downloaded), Data("abc".utf8))
    XCTAssertEqual(downloaded.pathExtension, "dmg")
  }

  func testDevelopmentHostCannotStageAnUntrustedApp() async throws {
    let update = try XCTUnwrap(ReleaseUpdate.parse(Data(fixture.utf8), source: source,
      currentVersion: "1.0.0", platform: ReleaseUpdate.platform))
    do {
      _ = try await update.prepareInstallation { _ in XCTFail("Development host must not download") }
      XCTFail("Expected missing release identity")
    } catch { XCTAssertEqual(error as? AppUpdateError, .unsignedHost) }
  }

  func testMissingReleaseIsNotReportedAsUpToDate() async {
    let config = ReleaseUpdate.sessionConfiguration()
    config.protocolClasses = [UpdateStub.self]
    do {
      _ = try await ReleaseUpdate.checkManifest(source: "https://example.org/missing.json",
        currentVersion: "1.0.0", configuration: config)
      XCTFail("Expected a missing release error")
    } catch { XCTAssertTrue(error.localizedDescription.contains("尚未发布")) }
  }

  func testHashOrSizeMismatchDoesNotPublishFile() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("temporary")
    let update = try XCTUnwrap(ReleaseUpdate.parse(Data(fixture.utf8), source: source,
      currentVersion: "0.1.0", platform: "macos-x64"))
    for payload in ["ab", "abc1", "bad"] {
      try Data(payload.utf8).write(to: file)
      XCTAssertThrowsError(try update.verifyAndSave(file, to: directory))
      XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(update.file).path))
    }
  }
}

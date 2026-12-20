import CryptoKit
import Foundation
import XCTest
@testable import CaptureCore

final class LocalCaptureCATests: XCTestCase {
  private typealias Failure = LocalCaptureCA.Failure
  private var folder: URL!
  private var cer: URL { folder.appendingPathComponent("mitmproxy-ca-cert.cer") }
  private var pem: URL { folder.appendingPathComponent("mitmproxy-ca-cert.pem") }
  private var login: URL { folder.appendingPathComponent("mock login.keychain-db") }
  private var loginOutput: String { "    \"\(login.path)\"\n" }

  override func setUpWithError() throws {
    folder = FileManager.default.temporaryDirectory.appendingPathComponent("CA test \(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
      attributes: [.posixPermissions: 0o700])
    try Data().write(to: login)
  }

  override func tearDownWithError() throws {
    try FileManager.default.removeItem(at: folder)
  }

  // Generate a fresh, untrusted certificate. Discard the key and never write to a real keychain.
  private func generate(ca: Bool = true, name: String = "mitmproxy") throws {
    let config = folder.appendingPathComponent("test.conf")
    try """
      [req]
      distinguished_name = subject
      prompt = no
      x509_extensions = extensions
      [subject]
      CN = \(name)
      O = mitmproxy
      [extensions]
      basicConstraints = critical,CA:\(ca ? "TRUE" : "FALSE")
      extendedKeyUsage = serverAuth
      keyUsage = critical,keyCertSign,cRLSign

      """.write(to: config, atomically: true, encoding: .utf8)
    let openssl = Process()
    openssl.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
    openssl.arguments = ["req", "-new", "-x509", "-newkey", "rsa:2048", "-nodes", "-config", config.path,
                         "-days", "2", "-keyout", "/dev/null", "-out", pem.path]
    openssl.standardError = FileHandle.nullDevice
    try openssl.run()
    openssl.waitUntilExit()
    XCTAssertEqual(openssl.terminationStatus, 0)
    let lines = try String(contentsOf: pem, encoding: .utf8).split(whereSeparator: \.isNewline)
    let data = try XCTUnwrap(Data(base64Encoded: lines.dropFirst().dropLast().joined()))
    try data.write(to: cer)
    for url in [pem, cer] {
      try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
  }

  func testDERAndPEMShareFingerprintAndOnlyUserSSLIsRequested() throws {
    try generate()
    let ca = try LocalCaptureCA.read(from: folder)
    let data = try Data(contentsOf: cer)
    XCTAssertEqual(ca.fingerprint, SHA256.hash(data: data).map { String(format: "%02X", $0) }.joined(separator: ":"))
    XCTAssertFalse(try ca.isTrustedForHTTPS())
    try Data(contentsOf: pem).write(to: cer)
    var checked = false, installed = false
    var snapshot: URL?
    try ca.install(from: folder, trusted: { installed }, checkPolicy: { checked = true }) { args in
      if args == ["login-keychain"] { return self.loginOutput }
      XCTAssertTrue(checked)
      XCTAssertFalse(installed)
      XCTAssertEqual(Array(args.dropLast()), ["add-trusted-cert", "-r", "trustRoot", "-p", "ssl", "-k", self.login.path])
      let path = URL(fileURLWithPath: try XCTUnwrap(args.last))
      XCTAssertNotEqual(path, self.cer)
      XCTAssertEqual(try Data(contentsOf: path), data)
      snapshot = path
      installed = true
      return ""
    }
    XCTAssertTrue(installed)
    XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(snapshot).path))
    XCTAssertFalse(try ca.isTrustedForHTTPS())
  }

  func testTrustedCertificateDoesNotPromptAgain() throws {
    try generate()
    try LocalCaptureCA.read(from: folder).install(from: folder, trusted: { true },
      checkPolicy: { XCTFail("Unexpected policy write") }, security: { _ in XCTFail("Unexpected command"); return "" })
  }

  func testChangedCertificateCannotBeInstalledAfterConfirmation() throws {
    try generate()
    let approved = try LocalCaptureCA.read(from: folder)
    try generate()
    XCTAssertThrowsError(try approved.install(from: folder, trusted: { false }, checkPolicy: {},
      security: { _ in XCTFail("Certificate changed"); return "" })) {
      XCTAssertEqual($0 as? Failure, .changed)
    }
  }

  func testRecheckAfterPreparingInstallationAndAfterAuthorization() throws {
    for changeDuringAuthorization in [false, true] {
      try generate()
      let approved = try LocalCaptureCA.read(from: folder)
      var attempts = 0
      XCTAssertThrowsError(try approved.install(from: folder, trusted: { attempts > 0 }, checkPolicy: {
        if !changeDuringAuthorization { try self.generate() }
      }, security: { args in
        if args == ["login-keychain"] { return self.loginOutput }
        attempts += 1
        try self.generate()
        return ""
      })) { XCTAssertEqual($0 as? Failure, .changed) }
      XCTAssertEqual(attempts, changeDuringAuthorization ? 1 : 0)
    }
  }

  func testSecondWindowCannotStartAnotherInstallation() throws {
    try generate()
    let ca = try LocalCaptureCA.read(from: folder)
    var installed = false
    try ca.install(from: folder, trusted: { installed }, checkPolicy: {}, security: { args in
      if args == ["login-keychain"] { return self.loginOutput }
      XCTAssertThrowsError(try ca.install(from: self.folder, trusted: { false }, checkPolicy: {},
        security: { _ in XCTFail("Second prompt"); return "" })) { XCTAssertEqual($0 as? Failure, .busy) }
      installed = true
      return ""
    })
    XCTAssertTrue(installed)
  }

  func testMissingMalformedOversizedAndLinkedFilesAreRejected() throws {
    XCTAssertThrowsError(try LocalCaptureCA.read(from: folder)) { XCTAssertEqual($0 as? Failure, .missing) }
    try generate()
    let data = try Data(contentsOf: pem)
    let der = try Data(contentsOf: cer)
    for input in [Data(), Data("not a cert".utf8), data + data, der + der, data + Data("PRIVATE KEY".utf8),
                  Data(repeating: 1, count: 65_537)] {
      try input.write(to: cer)
      XCTAssertThrowsError(try LocalCaptureCA.read(from: folder)) { XCTAssertEqual($0 as? Failure, .invalid) }
    }
    try FileManager.default.removeItem(at: cer)
    try FileManager.default.createSymbolicLink(at: cer, withDestinationURL: pem)
    XCTAssertThrowsError(try LocalCaptureCA.read(from: folder)) { XCTAssertEqual($0 as? Failure, .invalid) }
  }

  func testSingleDERObjectRequiredEvenWhenBothFilesContainTheSameExtraData() throws {
    try generate()
    let der = try Data(contentsOf: cer)
    for bytes in [der + der, der + Data([0]), Data(der.dropLast()), Data([0x30, 0x80, 0, 0])] {
      try bytes.write(to: cer)
      let text = "-----BEGIN CERTIFICATE-----\n" + bytes.base64EncodedString() + "\n-----END CERTIFICATE-----\n"
      try Data(text.utf8).write(to: pem)
      XCTAssertThrowsError(try LocalCaptureCA.read(from: folder)) { XCTAssertEqual($0 as? Failure, .invalid) }
      try der.write(to: cer)
      XCTAssertThrowsError(try LocalCaptureCA.read(from: folder)) { XCTAssertEqual($0 as? Failure, .invalid) }
    }
  }

  func testInsecureDirectoryOrPublicFilesCannotBeUsedForTrust() throws {
    try generate()
    let linkedFolder = folder.appendingPathComponent("link")
    let files = FileManager.default
    try files.createSymbolicLink(at: linkedFolder, withDestinationURL: folder)
    XCTAssertThrowsError(try LocalCaptureCA.read(from: linkedFolder)) { XCTAssertEqual($0 as? Failure, .invalid) }
    for url in [folder!, cer, pem] {
      try files.setAttributes([.posixPermissions: 0o777], ofItemAtPath: url.path)
      XCTAssertThrowsError(try LocalCaptureCA.read(from: folder)) { XCTAssertEqual($0 as? Failure, .invalid) }
      try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }
    try files.removeItem(at: pem)
    XCTAssertThrowsError(try LocalCaptureCA.read(from: folder)) { XCTAssertEqual($0 as? Failure, .missing) }
  }

  func testMismatchedPublicCopiesAndWrongIdentityAreRejected() throws {
    try generate()
    let original = try Data(contentsOf: cer)
    try generate()
    try original.write(to: cer)
    XCTAssertThrowsError(try LocalCaptureCA.read(from: folder)) { XCTAssertEqual($0 as? Failure, .changed) }
    try generate(name: "other")
    XCTAssertThrowsError(try LocalCaptureCA.read(from: folder)) { XCTAssertEqual($0 as? Failure, .invalid) }
  }

  func testRejectLeafOrCorruptSelfSignatureBeforeTrust() throws {
    for isCA in [false, true] {
      try generate(ca: isCA)
      if isCA {
        var data = try Data(contentsOf: cer)
        data[data.endIndex - 1] ^= 1
        try data.write(to: cer)
        try data.write(to: pem)
      }
      XCTAssertThrowsError(try LocalCaptureCA.read(from: folder).install(from: folder, trusted: { false },
        checkPolicy: {}, security: { args in
          XCTAssertEqual(args, ["login-keychain"])
          return self.loginOutput
        })) { XCTAssertEqual($0 as? Failure, .invalid) }
    }
  }

  func testNoFallbackToAnotherKeychainOrExistingPolicy() throws {
    try generate()
    let ca = try LocalCaptureCA.read(from: folder)
    for result in ["", "invalid", "\"/missing/login.keychain-db\"", loginOutput + loginOutput] {
      XCTAssertThrowsError(try ca.install(from: folder, trusted: { false }, checkPolicy: {}, security: { args in
        XCTAssertEqual(args, ["login-keychain"])
        return result
      })) { XCTAssertEqual($0 as? Failure, .noLoginKeychain) }
    }
    XCTAssertThrowsError(try ca.install(from: folder, trusted: { false }, checkPolicy: { throw Failure.existingPolicy },
      security: { args in
        XCTAssertEqual(args, ["login-keychain"])
        return self.loginOutput
      })) { XCTAssertEqual($0 as? Failure, .existingPolicy) }
  }

  func testCancellationTimeoutAndFailedTrustRecheckNeverReportSuccessOrRetry() throws {
    try generate()
    let ca = try LocalCaptureCA.read(from: folder)
    for expected in [Failure.authorization, .timeout, .untrusted] {
      var attempts = 0
      var temporary: String?
      XCTAssertThrowsError(try ca.install(from: folder, trusted: { false }, checkPolicy: {}, security: { args in
        if args == ["login-keychain"] { return self.loginOutput }
        attempts += 1
        temporary = args.last
        if expected != .untrusted { throw expected }
        return ""
      })) { XCTAssertEqual($0 as? Failure, expected) }
      XCTAssertEqual(attempts, 1)
      XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(temporary)))
    }
  }
}
